import 'dart:async';
import 'dart:convert';

import 'package:cryptography/dart.dart' show DartSha256;
import 'package:flutter/foundation.dart';

import '../audio_models.dart';
import '../audio_service.dart';
import '../discovery/acoustic_discovery_service.dart';
import '../ggwave/ggwave_service.dart';
import '../modem/packet_framing.dart';
import 'chirp_crypto.dart';
import 'offline_pairing_service.dart';

/// Handshake wire frame types for the automatic offline acoustic X25519 exchange
/// and Batch 2 authenticated reconnection.
enum AcousticHandshakeMessageType {
  offer('O'),
  response('R'),
  confirm('C'),
  reject('X'),
  reconnectOffer('Q'),
  reconnectAck('A');

  const AcousticHandshakeMessageType(this.wireCode);

  final String wireCode;

  static AcousticHandshakeMessageType? tryParse(String code) {
    final normalized = code.trim().toUpperCase();
    for (final value in values) {
      if (value.wireCode == normalized) return value;
    }
    return null;
  }
}

/// Role played by this device in an automatic pairing handshake.
enum AutomaticPairingRole { initiator, responder }

/// Operational phases of [AutomaticPairingCoordinator].
enum AutomaticPairingPhase {
  idle,
  initiating,
  reconnecting,
  awaitingTrustConfirmation,
  connected,
  timedOut,
  cancelled,
  failed,
}

/// First-time trust prompt details exposed to UI without leaking raw crypto codes.
@immutable
class PendingTrustConfirmation {
  const PendingTrustConfirmation({
    required this.sessionId,
    required this.peer,
    required this.peerName,
    required this.peerPlatform,
    required this.peerEphemeralId,
    required this.sasCode,
    required this.cipherSuite,
    required this.role,
    this.peerConfirmed = false,
  });

  final String sessionId;
  final PairedPeerRecord peer;
  final String peerName;
  final String peerPlatform;
  final String peerEphemeralId;
  final String sasCode;
  final ChirpCipherSuite cipherSuite;
  final AutomaticPairingRole role;
  final bool peerConfirmed;

  PendingTrustConfirmation copyWith({bool? peerConfirmed}) {
    return PendingTrustConfirmation(
      sessionId: sessionId,
      peer: peer,
      peerName: peerName,
      peerPlatform: peerPlatform,
      peerEphemeralId: peerEphemeralId,
      sasCode: sasCode,
      cipherSuite: cipherSuite,
      role: role,
      peerConfirmed: peerConfirmed ?? this.peerConfirmed,
    );
  }
}

/// Parsed and CRC-32 verified `CDH1` handshake message carried over GGWave audio.
@immutable
class AcousticHandshakeMessage {
  const AcousticHandshakeMessage({
    required this.type,
    required this.sessionId,
    required this.senderEphemeralId,
    required this.targetEphemeralId,
    required this.cipherSuite,
    required this.platformCode,
    this.pairId,
    this.publicKey,
    this.nonce,
    this.transcriptMac,
    this.deviceName = '',
    this.reasonCode = '',
  });

  final AcousticHandshakeMessageType type;
  final String sessionId;
  final String senderEphemeralId;
  final String targetEphemeralId;
  final ChirpCipherSuite cipherSuite;
  final String platformCode;
  final int? pairId;
  final Uint8List? publicKey;
  final Uint8List? nonce;
  final Uint8List? transcriptMac;
  final String deviceName;
  final String reasonCode;

  String get platformLabel => switch (platformCode.toUpperCase()) {
    'W' => 'Windows',
    'A' => 'Android',
    'M' => 'macOS',
    'I' => 'iOS',
    _ => 'Device',
  };
}

/// Encodes, CRC-32 protects, and strictly validates `CDH1` handshake messages
/// within GGWave's 140-byte UTF-8 frame limit.
abstract final class AcousticHandshakeCodec {
  static const String prefix = 'CDH1';
  static const String anyTargetId = '00000000';
  static const int responseMacBytes = 8;
  static const int confirmMacBytes = 16;
  static const int reconnectMacBytes = 16;

  static final RegExp _hex8 = RegExp(r'^[0-9A-F]{8}$');

  static String formatUint32Hex(int value) =>
      (value & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0').toUpperCase();

  /// Derives canonical 32-byte reconnect key rotation salt from both peers'
  /// fresh CSPRNG challenges, session ID, and pair ID.
  static Uint8List computeReconnectRotationSalt({
    required String sessionId,
    required int pairId,
    required Uint8List initiatorSalt,
    required Uint8List responderSalt,
  }) {
    final msg = <int>[
      ...ascii.encode('CDH1-RECONN-SALT-v1|$sessionId|${formatUint32Hex(pairId)}|'),
      ...initiatorSalt,
      ...responderSalt,
    ];
    return Uint8List.fromList(const DartSha256().hashSync(msg).bytes);
  }

  /// Derives 128-bit HMAC-SHA256 tag authenticating a trusted peer during
  /// automatic reconnection using its persisted `rootKey`, `keyEpoch`, and BOTH
  /// devices' static X25519 identity public keys.
  static Uint8List computeReconnectAuthMac({
    required Uint8List rootKey,
    required String sessionId,
    required int pairId,
    required int keyEpoch,
    required String initiatorId,
    required String responderId,
    required Uint8List initiatorPublicKey,
    required Uint8List responderPublicKey,
    required ChirpCipherSuite cipherSuite,
    required Uint8List initiatorSalt,
    Uint8List? responderSalt,
    required String phaseTag,
  }) {
    final msg = <int>[
      ...ascii.encode(
        'CDH1-RECONN-v1|$phaseTag|$sessionId|${formatUint32Hex(pairId)}|'
        '$keyEpoch|$initiatorId|$responderId|${cipherSuite.wireId}|',
      ),
      ...initiatorPublicKey,
      ...responderPublicKey,
      ...initiatorSalt,
      ...?responderSalt,
    ];
    final full = ChirpKeyDerivation.computeHmacSha256Sync(
      key: rootKey,
      message: msg,
    );
    try {
      return Uint8List.fromList(full.sublist(0, reconnectMacBytes));
    } finally {
      ChirpCryptoUtils.zeroBytes(full);
    }
  }

  static String generateSessionId() {
    final bytes = ChirpCryptoUtils.randomBytes(4);
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0').toUpperCase());
    }
    return sb.toString();
  }

  /// Derives canonical HMAC-SHA256 transcript tag binding both peers' ephemeral
  /// IDs, X25519 keys, pairing nonces, session ID, and negotiated cipher suite.
  static Uint8List computeTranscriptMac({
    required Uint8List rootKey,
    required String sessionId,
    required String initiatorId,
    required String responderId,
    required Uint8List initiatorPublicKey,
    required Uint8List initiatorNonce,
    required Uint8List responderPublicKey,
    required Uint8List responderNonce,
    required ChirpCipherSuite cipherSuite,
    required String phaseTag,
    int truncateLength = 16,
  }) {
    final orderedPub = ChirpKeyDerivation.canonicalOrder(
      initiatorPublicKey,
      responderPublicKey,
    );
    final orderedNonce = ChirpKeyDerivation.canonicalOrder(
      initiatorNonce,
      responderNonce,
    );
    final message = <int>[
      ...ascii.encode(
        'CDH1-TRANSCRIPT-v1|$sessionId|$initiatorId|$responderId|'
        '${cipherSuite.wireId}|$phaseTag|',
      ),
      ...orderedPub.low,
      ...orderedPub.high,
      ...orderedNonce.low,
      ...orderedNonce.high,
    ];
    final full = ChirpKeyDerivation.computeHmacSha256Sync(
      key: rootKey,
      message: message,
    );
    try {
      return Uint8List.fromList(full.sublist(0, truncateLength));
    } finally {
      ChirpCryptoUtils.zeroBytes(full);
    }
  }

  static String encode(AcousticHandshakeMessage msg) {
    final sid = _requireHex8(msg.sessionId, 'sessionId');
    final src = _requireHex8(msg.senderEphemeralId, 'senderEphemeralId');
    final dst = _requireHex8(msg.targetEphemeralId, 'targetEphemeralId');
    final plat = _normalizePlatformCode(msg.platformCode);
    final meta = '${msg.cipherSuite.wireId}$plat';

    switch (msg.type) {
      case AcousticHandshakeMessageType.offer:
        final pub = _requireBytes(
          msg.publicKey,
          ChirpKeyDerivation.x25519KeyLength,
          'publicKey',
        );
        final nonce = _requireBytes(
          msg.nonce,
          PairingBundle.nonceLengthBytes,
          'nonce',
        );
        final pubB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(pub);
        final nonceB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(nonce);
        final bodyWithoutName =
            '$prefix|O|$sid|$src|$dst|$meta|$pubB64|$nonceB64';
        // Overhead adds `|<crc6>|<name>`: 7 bytes + name <= 140 bytes.
        final safeName = _truncateDeviceName(
          msg.deviceName,
          maxBytes: GgwaveConfig.maxTextBytes - utf8.encode(bodyWithoutName).length - 8,
        );
        final crc = _crcTag('$bodyWithoutName|$safeName');
        return '$bodyWithoutName|$crc|$safeName';

      case AcousticHandshakeMessageType.response:
        final pub = _requireBytes(
          msg.publicKey,
          ChirpKeyDerivation.x25519KeyLength,
          'publicKey',
        );
        final nonce = _requireBytes(
          msg.nonce,
          PairingBundle.nonceLengthBytes,
          'nonce',
        );
        final mac = _requireBytes(
          msg.transcriptMac,
          responseMacBytes,
          'transcriptMac',
        );
        final pubB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(pub);
        final nonceB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(nonce);
        final macB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(mac);
        final bodyWithoutName =
            '$prefix|R|$sid|$src|$dst|$meta|$pubB64|$nonceB64|$macB64';
        final safeName = _truncateDeviceName(
          msg.deviceName,
          maxBytes: GgwaveConfig.maxTextBytes - utf8.encode(bodyWithoutName).length - 8,
        );
        final crc = _crcTag('$bodyWithoutName|$safeName');
        return '$bodyWithoutName|$crc|$safeName';

      case AcousticHandshakeMessageType.confirm:
        final mac = _requireBytes(
          msg.transcriptMac,
          confirmMacBytes,
          'transcriptMac',
        );
        final macB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(mac);
        final body = '$prefix|C|$sid|$src|$dst|$meta|$macB64';
        final crc = _crcTag(body);
        return '$body|$crc';

      case AcousticHandshakeMessageType.reject:
        final reason = msg.reasonCode
            .replaceAll('|', '_')
            .replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '')
            .trim();
        final safeReason = reason.isEmpty
            ? 'cancel'
            : (reason.length > 24 ? reason.substring(0, 24) : reason);
        final body = '$prefix|X|$sid|$src|$dst|$meta|$safeReason';
        final crc = _crcTag(body);
        return '$body|$crc';

      case AcousticHandshakeMessageType.reconnectOffer:
      case AcousticHandshakeMessageType.reconnectAck:
        final pid = msg.pairId;
        if (pid == null) {
          throw const PairingVerificationException(
            'Reconnect message requires pairId.',
          );
        }
        final pidHex = formatUint32Hex(pid);
        final salt = _requireBytes(
          msg.nonce,
          PairingBundle.nonceLengthBytes,
          'reconnect salt',
        );
        final mac = _requireBytes(
          msg.transcriptMac,
          reconnectMacBytes,
          'reconnect MAC',
        );
        final saltB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(salt);
        final macB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(mac);
        final body =
            '$prefix|${msg.type.wireCode}|$sid|$src|$dst|$meta|$pidHex|$saltB64|$macB64';
        final crc = _crcTag(body);
        return '$body|$crc';
    }
  }

  /// Parses and validates [raw] strictly. Returns `null` if [raw] is not a
  /// `CDH1` handshake message, or throws [PairingVerificationException] when
  /// a malformed/corrupted `CDH1` frame fails structural, CRC, or key checks.
  static AcousticHandshakeMessage? tryParseOrThrow(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('$prefix|')) {
      return null;
    }
    if (utf8.encode(trimmed).length > GgwaveConfig.maxTextBytes) {
      throw const PairingVerificationException(
        'Handshake packet exceeds 140-byte acoustic transport limit.',
      );
    }

    final parts = trimmed.split('|');
    if (parts.length < 7 || parts[0] != prefix) {
      throw const PairingVerificationException('Malformed CDH1 handshake frame.');
    }
    final type = AcousticHandshakeMessageType.tryParse(parts[1]);
    if (type == null) {
      throw PairingVerificationException(
        'Unsupported handshake message type "${parts[1]}".',
      );
    }

    final sid = parts[2].toUpperCase();
    final src = parts[3].toUpperCase();
    final dst = parts[4].toUpperCase();
    if (!_hex8.hasMatch(sid) || !_hex8.hasMatch(src) || !_hex8.hasMatch(dst)) {
      throw const PairingVerificationException(
        'Invalid ephemeral or session identifier in handshake packet.',
      );
    }

    final meta = parts[5];
    if (meta.length != 2) {
      throw const PairingVerificationException(
        'Malformed cipher/platform field in handshake packet.',
      );
    }
    final cipherId = int.tryParse(meta[0]);
    if (cipherId == null) {
      throw const PairingVerificationException('Invalid cipher suite code.');
    }
    final cipher = ChirpCipherSuite.fromWireId(cipherId);
    final plat = meta[1].toUpperCase();
    if (!RegExp(r'^[WAMID]$').hasMatch(plat)) {
      throw const PairingVerificationException('Invalid platform code.');
    }

    switch (type) {
      case AcousticHandshakeMessageType.offer:
        if (parts.length < 10) {
          throw const PairingVerificationException('Truncated handshake offer.');
        }
        final name = parts.sublist(9).join('|').trim();
        if (name.isEmpty) {
          throw const PairingVerificationException(
            'Handshake offer missing device name.',
          );
        }
        final body = '${parts.sublist(0, 8).join('|')}|$name';
        _verifyCrcTag(body, parts[8]);
        final pub = _decodeAndValidatePublicKey(parts[6]);
        final nonce = _decodeStrictBytes(
          parts[7],
          PairingBundle.nonceLengthBytes,
          'offer nonce',
        );
        return AcousticHandshakeMessage(
          type: type,
          sessionId: sid,
          senderEphemeralId: src,
          targetEphemeralId: dst,
          cipherSuite: cipher,
          platformCode: plat,
          publicKey: pub,
          nonce: nonce,
          deviceName: name,
        );

      case AcousticHandshakeMessageType.response:
        if (parts.length < 11) {
          throw const PairingVerificationException(
            'Truncated handshake response.',
          );
        }
        final name = parts.sublist(10).join('|').trim();
        if (name.isEmpty) {
          throw const PairingVerificationException(
            'Handshake response missing device name.',
          );
        }
        final body = '${parts.sublist(0, 9).join('|')}|$name';
        _verifyCrcTag(body, parts[9]);
        final pub = _decodeAndValidatePublicKey(parts[6]);
        final nonce = _decodeStrictBytes(
          parts[7],
          PairingBundle.nonceLengthBytes,
          'response nonce',
        );
        final mac = _decodeStrictBytes(
          parts[8],
          responseMacBytes,
          'transcript MAC',
        );
        return AcousticHandshakeMessage(
          type: type,
          sessionId: sid,
          senderEphemeralId: src,
          targetEphemeralId: dst,
          cipherSuite: cipher,
          platformCode: plat,
          publicKey: pub,
          nonce: nonce,
          transcriptMac: mac,
          deviceName: name,
        );

      case AcousticHandshakeMessageType.confirm:
        if (parts.length != 8) {
          throw const PairingVerificationException(
            'Malformed handshake confirmation.',
          );
        }
        final body = parts.sublist(0, 7).join('|');
        _verifyCrcTag(body, parts[7]);
        final mac = _decodeStrictBytes(
          parts[6],
          confirmMacBytes,
          'confirmation MAC',
        );
        return AcousticHandshakeMessage(
          type: type,
          sessionId: sid,
          senderEphemeralId: src,
          targetEphemeralId: dst,
          cipherSuite: cipher,
          platformCode: plat,
          transcriptMac: mac,
        );

      case AcousticHandshakeMessageType.reject:
        if (parts.length != 8) {
          throw const PairingVerificationException(
            'Malformed handshake rejection.',
          );
        }
        final body = parts.sublist(0, 7).join('|');
        _verifyCrcTag(body, parts[7]);
        return AcousticHandshakeMessage(
          type: type,
          sessionId: sid,
          senderEphemeralId: src,
          targetEphemeralId: dst,
          cipherSuite: cipher,
          platformCode: plat,
          reasonCode: parts[6],
        );

      case AcousticHandshakeMessageType.reconnectOffer:
      case AcousticHandshakeMessageType.reconnectAck:
        if (parts.length != 10) {
          throw const PairingVerificationException(
            'Malformed reconnect handshake frame.',
          );
        }
        final body = parts.sublist(0, 9).join('|');
        _verifyCrcTag(body, parts[9]);
        final pidHex = parts[6].toUpperCase();
        if (!_hex8.hasMatch(pidHex)) {
          throw const PairingVerificationException(
            'Invalid pairId in reconnect handshake frame.',
          );
        }
        final pid = int.parse(pidHex, radix: 16);
        final salt = _decodeStrictBytes(
          parts[7],
          PairingBundle.nonceLengthBytes,
          'reconnect salt',
        );
        final mac = _decodeStrictBytes(
          parts[8],
          reconnectMacBytes,
          'reconnect MAC',
        );
        return AcousticHandshakeMessage(
          type: type,
          sessionId: sid,
          senderEphemeralId: src,
          targetEphemeralId: dst,
          cipherSuite: cipher,
          platformCode: plat,
          pairId: pid,
          nonce: salt,
          transcriptMac: mac,
        );
    }
  }

  static String _requireHex8(String value, String field) {
    final normalized = value.trim().toUpperCase();
    if (!_hex8.hasMatch(normalized)) {
      throw PairingVerificationException(
        'Invalid $field "$value" (expected 8 uppercase hex chars).',
      );
    }
    return normalized;
  }

  static String _normalizePlatformCode(String raw) {
    final c = raw.trim().toUpperCase();
    return RegExp(r'^[WAMID]$').hasMatch(c) ? c : 'D';
  }

  static Uint8List _requireBytes(
    Uint8List? bytes,
    int expectedLen,
    String field,
  ) {
    if (bytes == null || bytes.length != expectedLen) {
      throw PairingVerificationException(
        'Expected $expectedLen-byte $field, got ${bytes?.length}.',
      );
    }
    return bytes;
  }

  static Uint8List _decodeStrictBytes(
    String b64,
    int expectedLen,
    String field,
  ) {
    final Uint8List raw;
    try {
      raw = ChirpCryptoUtils.decodeBase64UrlNoPad(b64);
    } catch (e) {
      throw PairingVerificationException('Invalid Base64 in $field.', e);
    }
    if (raw.length != expectedLen) {
      throw PairingVerificationException(
        'Expected $expectedLen bytes for $field, got ${raw.length}.',
      );
    }
    return raw;
  }

  static Uint8List _decodeAndValidatePublicKey(String b64) {
    final key = _decodeStrictBytes(
      b64,
      ChirpKeyDerivation.x25519KeyLength,
      'X25519 public key',
    );
    bool allZero = true;
    for (final b in key) {
      if (b != 0) {
        allZero = false;
        break;
      }
    }
    if (allZero) {
      throw const PairingVerificationException(
        'Rejected invalid all-zero X25519 public key.',
      );
    }
    return key;
  }

  static String _crcTag(String payload) {
    final crc = computeCrc32(utf8.encode(payload));
    final bytes = Uint8List(4);
    ByteData.sublistView(bytes).setUint32(0, crc, Endian.big);
    return ChirpCryptoUtils.encodeBase64UrlNoPad(bytes);
  }

  static void _verifyCrcTag(String body, String rawTag) {
    final received = _decodeStrictBytes(rawTag, 4, 'CRC-32 tag');
    final expectedCrc = computeCrc32(utf8.encode(body));
    final expectedBytes = Uint8List(4);
    ByteData.sublistView(expectedBytes).setUint32(0, expectedCrc, Endian.big);
    if (!ChirpCryptoUtils.constantTimeEquals(received, expectedBytes)) {
      throw const PairingVerificationException(
        'Handshake frame CRC-32 mismatch (corrupted acoustic frame).',
      );
    }
  }

  static String _truncateDeviceName(String raw, {required int maxBytes}) {
    final sanitized = raw
        .replaceAll('|', ' ')
        .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
        .trim();
    var out = sanitized.isEmpty ? 'ChirpDrop' : sanitized;
    while (utf8.encode(out).length > maxBytes && out.isNotEmpty) {
      out = out.substring(0, out.length - 1);
    }
    if (out.isEmpty) return 'Peer';
    return out;
  }
}

/// Orchestrates automatic X25519 key exchange, HKDF session key derivation,
/// transcript authentication, and SAS-gated trust confirmation over acoustic
/// GGWave audio without manual code copy/paste.
class AutomaticPairingCoordinator extends ChangeNotifier {
  AutomaticPairingCoordinator({
    required this.pairingManager,
    GgwaveCodec? codec,
    AudioIoService Function()? audioServiceFactory,
    String Function()? localEphemeralIdProvider,
    String? localPlatformCode,
    this.isExternalMicBusy,
    this.isExternalTxBusy,
    this.inputDeviceId,
    this.outputDeviceId,
    this.handshakeTimeout = const Duration(seconds: 45),
    this.offerRetryInterval = const Duration(seconds: 13),
    this.responderDelay = const Duration(milliseconds: 450),
    this.protocolId = GgwaveConfig.defaultProtocolId,
    this.volume = GgwaveConfig.defaultVolume,
    this.preSilenceSeconds = 0.25,
    this.postSilenceSeconds = 0.25,
    this.captureChunkFrames = 2048,
  }) : _codec = codec ?? NativeGgwaveCodec(),
       _audioServiceFactory =
           audioServiceFactory ??
           (() => createPlatformAudioService(format: AudioFormat.ofdmDefault)),
       _localEphemeralIdProvider =
           localEphemeralIdProvider ?? AcousticBeaconPayload.generateEphemeralId,
       _localPlatformCode =
           localPlatformCode ?? AcousticBeaconPayload.currentPlatformCode();

  final OfflinePairingManager pairingManager;
  final GgwaveCodec _codec;
  final AudioIoService Function() _audioServiceFactory;
  final String Function() _localEphemeralIdProvider;
  final String _localPlatformCode;
  final bool Function()? isExternalMicBusy;
  final bool Function()? isExternalTxBusy;

  String? inputDeviceId;
  String? outputDeviceId;
  final Duration handshakeTimeout;
  final Duration offerRetryInterval;
  final Duration responderDelay;
  final int protocolId;
  final int volume;
  final double preSilenceSeconds;
  final double postSilenceSeconds;
  final int captureChunkFrames;

  AutomaticPairingPhase _phase = AutomaticPairingPhase.idle;
  String _statusMessage = 'Ready to connect securely';
  String? _lastErrorMessage;
  PendingTrustConfirmation? _pendingConfirmation;
  PeerSecuritySession? _activeSession;

  String? _activeSessionId;
  String? _activePeerEphemeralId;
  PairingBundle? _activeLocalOffer;
  PairingBundle? _activeRemoteOffer;
  PairingBundle? _activeRemoteResponse;
  String? _cachedResponseWire;
  PairedPeerRecord? _previousRecordToRestore;
  Completer<PeerSecuritySession?>? _connectCompleter;
  Timer? _timeoutTimer;
  Timer? _retryTimer;
  bool _txInFlight = false;
  bool _disposed = false;
  int _generation = 0;

  AudioIoService? _rxAudio;
  AudioCaptureSession? _rxCapture;
  StreamSubscription<Float32List>? _rxSub;
  GgwaveReceiverSession? _rxCodec;
  bool _ownsTemporaryListener = false;
  Future<void>? _stopListenerFuture;

  // Batch 2 trusted-peer connection tracking, reconnect loop prevention, and
  // idempotent cache for rotated reconnect responses.
  final Map<int, PeerSecuritySession> _connectedSessions =
      <int, PeerSecuritySession>{};
  final Set<String> _autoAttemptedBeaconIds = <String>{};
  int? _activeReconnectPairId;
  Uint8List? _activeReconnectSalt;
  ChirpCipherSuite? _activeReconnectCipher;
  bool _activeReconnectWasAuto = false;
  String? _lastReconnectSessionId;
  int? _lastReconnectPairId;
  String? _cachedReconnectAckWire;

  AutomaticPairingPhase get phase => _phase;
  String get statusMessage => _statusMessage;
  String? get lastErrorMessage => _lastErrorMessage;
  PendingTrustConfirmation? get pendingConfirmation => _pendingConfirmation;
  PeerSecuritySession? get activeSession => _activeSession;
  String? get lastSessionId => _activeSessionId;
  Set<int> get connectedPairIds => Set<int>.unmodifiable(_connectedSessions.keys);
  bool isPeerConnected(int pairId) => _connectedSessions.containsKey(pairId);
  PeerSecuritySession? connectedSessionFor(int pairId) =>
      _connectedSessions[pairId];
  bool get isListening => _rxCapture != null && !(_rxCapture?.isClosed ?? true);
  bool get isBusy =>
      _phase == AutomaticPairingPhase.initiating ||
      _phase == AutomaticPairingPhase.reconnecting ||
      _phase == AutomaticPairingPhase.awaitingTrustConfirmation;

  /// Clears per-scan auto-reconnect attempt history so the next passive scan can
  /// attempt authenticated reconnection against newly observed beacons.
  void clearAutoAttemptedBeacons() {
    _autoAttemptedBeaconIds.clear();
  }

  /// Marks an active peer [pairId] disconnected in RAM while preserving both its
  /// persistent cryptographic trust record and local chat history.
  void disconnectPeer(int pairId) {
    final removed = _connectedSessions.remove(pairId);
    if (_activeSession?.pairId == pairId) {
      _activeSession = null;
    }
    if (removed != null) {
      _statusMessage = 'Disconnected ${removed.peerName}';
      _notifySafely();
    }
  }

  /// Removes live session tracking after explicit trust revocation/unpair.
  void clearRevokedPeer(int pairId) {
    _connectedSessions.remove(pairId);
    if (_activeSession?.pairId == pairId) {
      _activeSession = null;
    }
    if (_activeReconnectPairId == pairId) {
      unawaited(cancelPairing(reason: 'Trust revoked.', sendRejectPacket: false));
    }
    _notifySafely();
  }

  String get _localId =>
      AcousticBeaconPayload.normalizeHexPrefix(_localEphemeralIdProvider());

  /// Opens passive listening for incoming automatic handshake messages when an
  /// external discovery listener is not already feeding decoded GGWave frames.
  Future<bool> startListening() async {
    if (_disposed) return false;
    if (isListening) return true;
    if (isExternalMicBusy?.call() ?? false) {
      return false;
    }

    final audio = _audioServiceFactory();
    try {
      final hasPerm = await audio.hasMicrophonePermission();
      if (_disposed || !hasPerm) {
        await audio.dispose();
        if (!hasPerm) {
          _lastErrorMessage =
              'Microphone access is required for automatic acoustic pairing.';
          _notifySafely();
        }
        return false;
      }

      final codecRx = _codec.createReceiver();
      final cap = await audio.startCapture(
        inputDeviceId: inputDeviceId,
        chunkFrames: captureChunkFrames,
      );
      if (_disposed) {
        await cap.stop();
        codecRx.close();
        await audio.dispose();
        return false;
      }

      _rxAudio = audio;
      _rxCapture = cap;
      _rxCodec = codecRx;
      _rxSub = cap.stream.listen(
        (samples) {
          if (_disposed || _rxCodec == null || _rxCodec!.isClosed) return;
          final messages = _rxCodec!.feedFloat32(samples);
          for (final msg in messages) {
            unawaited(ingestAcousticMessage(msg));
          }
        },
        onError: (Object err) {
          if (_disposed) return;
          unawaited(_failActiveHandshake('Audio capture failed during pairing: $err'));
        },
      );
      _notifySafely();
      return true;
    } catch (e) {
      await audio.dispose();
      return false;
    }
  }

  /// Ensures an active handshake continues listening if an external discovery
  /// listener stops mid-handshake while no other microphone consumer is active.
  Future<bool> ensureListeningIfExternalStopped() async {
    if (_disposed || !isBusy || isListening) return isListening;
    if (isExternalMicBusy?.call() ?? false) return true;
    final started = await startListening();
    if (started && isBusy) {
      _ownsTemporaryListener = true;
    }
    return started;
  }

  /// Stops internal microphone capture cleanly.
  Future<void> stopListening() async {
    if (_stopListenerFuture != null) {
      await _stopListenerFuture;
      return;
    }
    final done = Completer<void>();
    _stopListenerFuture = done.future;
    try {
      await _rxSub?.cancel();
      _rxSub = null;
      if (_rxCapture != null) {
        try {
          await _rxCapture!.stop();
        } catch (_) {}
        _rxCapture = null;
      }
      _rxCodec?.close();
      _rxCodec = null;
      if (_rxAudio != null) {
        try {
          await _rxAudio!.dispose();
        } catch (_) {}
        _rxAudio = null;
      }
      _ownsTemporaryListener = false;
    } finally {
      _stopListenerFuture = null;
      done.complete();
    }
  }

  /// Initiates an automatic X25519 handshake with [target] when the user taps
  /// CONNECT, deriving SAS + session keys automatically and awaiting explicit
  /// trust confirmation before returning an active [PeerSecuritySession].
  Future<PeerSecuritySession?> connectToDevice(
    DiscoveredDevice target, {
    ChirpCipherSuite? cipherSuite,
    Duration? timeout,
  }) async {
    if (_disposed) return null;
    if (isBusy) {
      throw StateError('An automatic connection handshake is already in progress.');
    }

    final targetId = AcousticBeaconPayload.normalizeHexPrefix(target.deviceId);
    final suite = cipherSuite ?? ChirpCipherSuite.chaCha20Poly1305;
    final effectiveTimeout = timeout ?? handshakeTimeout;
    final gen = ++_generation;

    await pairingManager.initialize();
    if (_disposed || gen != _generation) return null;

    if (!isListening && !(isExternalMicBusy?.call() ?? false)) {
      final started = await startListening();
      if (_disposed || gen != _generation) return null;
      if (!started) {
        _phase = AutomaticPairingPhase.failed;
        _lastErrorMessage ??=
            'Unable to open microphone for automatic handshake.';
        _statusMessage = _lastErrorMessage!;
        _notifySafely();
        return null;
      }
      _ownsTemporaryListener = true;
    }

    final sessionId = AcousticHandshakeCodec.generateSessionId();
    final localOffer = await pairingManager.createPairingOffer(
      cipherSuite: suite,
    );
    if (_disposed || gen != _generation) return null;

    _activeSession = null;
    _activeSessionId = sessionId;
    _activePeerEphemeralId = targetId;
    _activeLocalOffer = localOffer;
    _activeRemoteOffer = null;
    _activeRemoteResponse = null;
    _cachedResponseWire = null;
    _previousRecordToRestore = null;
    _pendingConfirmation = null;
    _lastErrorMessage = null;
    _phase = AutomaticPairingPhase.initiating;
    _statusMessage = 'Connecting securely to ${target.displayName}...';
    final completer = Completer<PeerSecuritySession?>();
    _connectCompleter = completer;
    _notifySafely();

    final offerWire = AcousticHandshakeCodec.encode(
      AcousticHandshakeMessage(
        type: AcousticHandshakeMessageType.offer,
        sessionId: sessionId,
        senderEphemeralId: _localId,
        targetEphemeralId: targetId,
        cipherSuite: suite,
        platformCode: _localPlatformCode,
        publicKey: localOffer.publicKey,
        nonce: localOffer.pairingNonce,
        deviceName: localOffer.deviceName,
      ),
    );

    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(effectiveTimeout, () {
      if (_disposed || gen != _generation) return;
      if (_phase == AutomaticPairingPhase.initiating) {
        unawaited(_handleHandshakeTimeout());
      }
    });

    _retryTimer?.cancel();
    _retryTimer = null;

    final sent = await _transmitWire(offerWire);
    if (!sent && _phase == AutomaticPairingPhase.initiating && gen == _generation) {
      await _failActiveHandshake('Failed to transmit acoustic handshake offer.');
      return completer.future;
    }

    // Schedule retries AFTER initial TX finishes so long GGWave offers
    // (~8.2s) never trigger an overlapping retry during responder TX (~9.0s).
    if (!_disposed &&
        gen == _generation &&
        _phase == AutomaticPairingPhase.initiating) {
      _scheduleNextOfferRetry(
        generation: gen,
        expectedPhase: AutomaticPairingPhase.initiating,
        wireText: offerWire,
        effectiveTimeout: effectiveTimeout,
      );
    }

    return completer.future;
  }

  /// Initiates an authenticated Batch 2 reconnection handshake with an already
  /// trusted [trustedPeer], deriving fresh rotated session keys (incrementing
  /// `keyEpoch`) without repeating first-time SAS confirmation.
  Future<PeerSecuritySession?> reconnectToTrustedPeer(
    PairedPeerRecord trustedPeer, {
    String targetEphemeralId = AcousticHandshakeCodec.anyTargetId,
    ChirpCipherSuite? cipherSuite,
    Duration? timeout,
    bool isAutomatic = false,
  }) async {
    if (_disposed) return null;
    await pairingManager.initialize();
    final currentRecord = pairingManager.findPeer(trustedPeer.pairId);
    if (currentRecord == null || !currentRecord.isVerified) {
      throw PairingVerificationException(
        'Cannot reconnect to unverified or unknown peer "${trustedPeer.peerName}".',
      );
    }

    final existingLive = _connectedSessions[currentRecord.pairId];
    if (existingLive != null && existingLive.isVerified) {
      _activeSession = existingLive;
      return existingLive;
    }

    if (isBusy) {
      if (isAutomatic) return null;
      throw StateError('An automatic connection handshake is already in progress.');
    }

    final targetId = AcousticBeaconPayload.normalizeHexPrefix(targetEphemeralId);
    final suite = cipherSuite ?? currentRecord.cipherSuite;
    final effectiveTimeout = timeout ?? handshakeTimeout;
    final gen = ++_generation;

    if (!isListening && !(isExternalMicBusy?.call() ?? false)) {
      final started = await startListening();
      if (_disposed || gen != _generation) return null;
      if (!started) {
        _phase = AutomaticPairingPhase.failed;
        _lastErrorMessage ??=
            'Unable to open microphone for automatic reconnection.';
        _statusMessage = _lastErrorMessage!;
        _notifySafely();
        return null;
      }
      _ownsTemporaryListener = true;
    }

    final sessionId = AcousticHandshakeCodec.generateSessionId();
    final saltA = ChirpCryptoUtils.randomBytes(PairingBundle.nonceLengthBytes);
    final mac = AcousticHandshakeCodec.computeReconnectAuthMac(
      rootKey: currentRecord.rootKey,
      sessionId: sessionId,
      pairId: currentRecord.pairId,
      keyEpoch: currentRecord.keyEpoch,
      initiatorId: _localId,
      responderId: targetId,
      initiatorPublicKey: currentRecord.localPublicKey,
      responderPublicKey: currentRecord.peerPublicKey,
      cipherSuite: suite,
      initiatorSalt: saltA,
      phaseTag: 'Q',
    );

    _activeSession = null;
    _activeSessionId = sessionId;
    _activePeerEphemeralId = targetId;
    _activeLocalOffer = null;
    _activeRemoteOffer = null;
    _activeRemoteResponse = null;
    _cachedResponseWire = null;
    _previousRecordToRestore = null;
    _pendingConfirmation = null;
    _activeReconnectPairId = currentRecord.pairId;
    _activeReconnectSalt = saltA;
    _activeReconnectCipher = suite;
    _activeReconnectWasAuto = isAutomatic;
    _lastErrorMessage = null;
    _phase = AutomaticPairingPhase.reconnecting;
    _statusMessage = 'Authenticating & reconnecting to ${currentRecord.peerName}...';
    final completer = Completer<PeerSecuritySession?>();
    _connectCompleter = completer;
    _notifySafely();

    final reconnectWire = AcousticHandshakeCodec.encode(
      AcousticHandshakeMessage(
        type: AcousticHandshakeMessageType.reconnectOffer,
        sessionId: sessionId,
        senderEphemeralId: _localId,
        targetEphemeralId: targetId,
        cipherSuite: suite,
        platformCode: _localPlatformCode,
        pairId: currentRecord.pairId,
        nonce: saltA,
        transcriptMac: mac,
      ),
    );

    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(effectiveTimeout, () {
      if (_disposed || gen != _generation) return;
      if (_phase == AutomaticPairingPhase.reconnecting) {
        unawaited(_handleHandshakeTimeout());
      }
    });

    _retryTimer?.cancel();
    _retryTimer = null;

    final sent = await _transmitWire(reconnectWire);
    if (!sent && _phase == AutomaticPairingPhase.reconnecting && gen == _generation) {
      await _failActiveHandshake(
        'Failed to transmit authenticated reconnection request.',
      );
      return completer.future;
    }

    if (!_disposed &&
        gen == _generation &&
        _phase == AutomaticPairingPhase.reconnecting) {
      _scheduleNextOfferRetry(
        generation: gen,
        expectedPhase: AutomaticPairingPhase.reconnecting,
        wireText: reconnectWire,
        effectiveTimeout: effectiveTimeout,
      );
    }

    return completer.future;
  }

  void _scheduleNextOfferRetry({
    required int generation,
    required AutomaticPairingPhase expectedPhase,
    required String wireText,
    required Duration effectiveTimeout,
  }) {
    _retryTimer?.cancel();
    _retryTimer = null;
    if (offerRetryInterval <= Duration.zero ||
        offerRetryInterval >= effectiveTimeout) {
      return;
    }
    _retryTimer = Timer(offerRetryInterval, () async {
      if (_disposed || generation != _generation || _phase != expectedPhase) {
        return;
      }
      if (!_txInFlight) {
        await _transmitWire(wireText);
      }
      if (!_disposed && generation == _generation && _phase == expectedPhase) {
        _scheduleNextOfferRetry(
          generation: generation,
          expectedPhase: expectedPhase,
          wireText: wireText,
          effectiveTimeout: effectiveTimeout,
        );
      }
    });
  }

  /// Evaluates a newly heard unauthenticated acoustic beacon [device] for
  /// candidate trusted peers and initiates an authenticated challenge-response
  /// handshake if a matching offline trusted device exists.
  ///
  /// NEVER trusts a device based solely on its beacon name or ephemeral ID.
  Future<PeerSecuritySession?> handleDiscoveredDeviceForAutoReconnect(
    DiscoveredDevice device, {
    Duration? timeout,
  }) async {
    if (_disposed || isBusy) return null;
    if (_autoAttemptedBeaconIds.contains(device.deviceId)) {
      return null;
    }
    await pairingManager.initialize();
    final trusted = pairingManager.trustedPeers;
    if (trusted.isEmpty) return null;

    PairedPeerRecord? candidate;
    final beaconName = device.displayName.trim().toLowerCase();
    for (final peer in trusted) {
      if (_connectedSessions.containsKey(peer.pairId)) continue;
      if (peer.peerName.trim().toLowerCase() == beaconName &&
          (peer.peerPlatform == 'Device' ||
              peer.peerPlatform == device.platformLabel)) {
        candidate = peer;
        break;
      }
    }
    if (candidate == null) {
      return null;
    }

    _autoAttemptedBeaconIds.add(device.deviceId);
    return reconnectToTrustedPeer(
      candidate,
      targetEphemeralId: device.deviceId,
      timeout: timeout,
      isAutomatic: true,
    );
  }

  /// Feeds a decoded GGWave string (`CDH1|...`) from either internal capture or
  /// an active [AcousticDiscoveryService] scan session.
  Future<void> ingestAcousticMessage(String rawText) async {
    if (_disposed) return;
    final AcousticHandshakeMessage? msg;
    try {
      msg = AcousticHandshakeCodec.tryParseOrThrow(rawText);
    } on PairingVerificationException catch (e) {
      if (isBusy) {
        await _failActiveHandshake(e.message);
      } else {
        _lastErrorMessage = e.message;
        _notifySafely();
      }
      return;
    }
    if (msg == null) return;

    final myId = _localId;
    if (msg.senderEphemeralId == myId) {
      return; // Ignore self-echo captured by local microphone.
    }
    if (msg.targetEphemeralId != AcousticHandshakeCodec.anyTargetId &&
        msg.targetEphemeralId != myId) {
      return; // Addressed to another nearby device.
    }

    switch (msg.type) {
      case AcousticHandshakeMessageType.offer:
        await _handleIncomingOffer(msg);
        return;
      case AcousticHandshakeMessageType.response:
        await _handleIncomingResponse(msg);
        return;
      case AcousticHandshakeMessageType.confirm:
        await _handleIncomingConfirm(msg);
        return;
      case AcousticHandshakeMessageType.reject:
        await _handleIncomingReject(msg);
        return;
      case AcousticHandshakeMessageType.reconnectOffer:
        await _handleIncomingReconnectOffer(msg);
        return;
      case AcousticHandshakeMessageType.reconnectAck:
        await _handleIncomingReconnectAck(msg);
        return;
    }
  }

  Future<void> _handleIncomingOffer(AcousticHandshakeMessage offerMsg) async {
    await pairingManager.initialize();
    if (_disposed) return;

    // Duplicate OFFER for current pending responder session -> idempotently re-send cached RESPONSE.
    if (_activeSessionId == offerMsg.sessionId &&
        _pendingConfirmation?.role == AutomaticPairingRole.responder &&
        _cachedResponseWire != null &&
        offerMsg.senderEphemeralId == _activePeerEphemeralId) {
      unawaited(_transmitWire(_cachedResponseWire!));
      return;
    }

    // Ignore unrelated offers while another handshake or confirmation is active.
    if (isBusy) {
      return;
    }

    final gen = ++_generation;
    late final PairingBundle remoteBundle;
    try {
      remoteBundle = PairingBundle(
        deviceName: offerMsg.deviceName,
        publicKey: offerMsg.publicKey!,
        pairingNonce: offerMsg.nonce!,
        cipherSuite: offerMsg.cipherSuite,
      );
    } catch (e) {
      await _failActiveHandshake('Invalid peer offer: $e');
      return;
    }

    final candidatePairId = ChirpKeyDerivation.derivePairId(
      pairingManager.localPublicKey,
      remoteBundle.publicKey,
    );
    final existingBefore = pairingManager.findPeer(candidatePairId);

    late final ({PairedPeerRecord peer, PairingBundle responseBundle, String sasCode}) accepted;
    try {
      accepted = await pairingManager.acceptPairingOffer(
        remoteBundle,
        peerPlatform: offerMsg.platformLabel,
      );
    } catch (e) {
      await _failActiveHandshake('Rejected peer public key: $e');
      return;
    }

    if (_disposed || gen != _generation) {
      await _restoreOrCleanupPending(accepted.peer.pairId, existingBefore);
      return;
    }

    final mac = AcousticHandshakeCodec.computeTranscriptMac(
      rootKey: accepted.peer.rootKey,
      sessionId: offerMsg.sessionId,
      initiatorId: offerMsg.senderEphemeralId,
      responderId: _localId,
      initiatorPublicKey: remoteBundle.publicKey,
      initiatorNonce: remoteBundle.pairingNonce,
      responderPublicKey: accepted.responseBundle.publicKey,
      responderNonce: accepted.responseBundle.pairingNonce,
      cipherSuite: offerMsg.cipherSuite,
      phaseTag: 'R',
      truncateLength: AcousticHandshakeCodec.responseMacBytes,
    );

    final responseWire = AcousticHandshakeCodec.encode(
      AcousticHandshakeMessage(
        type: AcousticHandshakeMessageType.response,
        sessionId: offerMsg.sessionId,
        senderEphemeralId: _localId,
        targetEphemeralId: offerMsg.senderEphemeralId,
        cipherSuite: offerMsg.cipherSuite,
        platformCode: _localPlatformCode,
        publicKey: accepted.responseBundle.publicKey,
        nonce: accepted.responseBundle.pairingNonce,
        transcriptMac: mac,
        deviceName: accepted.responseBundle.deviceName,
      ),
    );

    _activeSession = null;
    _activeSessionId = offerMsg.sessionId;
    _activePeerEphemeralId = offerMsg.senderEphemeralId;
    _activeLocalOffer = accepted.responseBundle;
    _activeRemoteOffer = remoteBundle;
    _activeRemoteResponse = null;
    _cachedResponseWire = responseWire;
    _previousRecordToRestore = existingBefore;
    _lastErrorMessage = null;
    _pendingConfirmation = PendingTrustConfirmation(
      sessionId: offerMsg.sessionId,
      peer: accepted.peer,
      peerName: offerMsg.deviceName,
      peerPlatform: offerMsg.platformLabel,
      peerEphemeralId: offerMsg.senderEphemeralId,
      sasCode: accepted.sasCode,
      cipherSuite: accepted.peer.cipherSuite,
      role: AutomaticPairingRole.responder,
    );
    _phase = AutomaticPairingPhase.awaitingTrustConfirmation;
    _statusMessage =
        'Confirm connection with ${offerMsg.deviceName} (${offerMsg.platformLabel})';
    _notifySafely();

    _armConfirmationTimeout(gen);
    // Allow initiator post-silence, speaker tail, and audio driver teardown to
    // settle before transmitting CDH1|R so its start marker is not masked.
    if (responderDelay > Duration.zero &&
        postSilenceSeconds > 0 &&
        handshakeTimeout >= const Duration(seconds: 3)) {
      await Future<void>.delayed(responderDelay);
      if (_disposed || gen != _generation) return;
    }
    await _transmitWire(responseWire, waitIfBusy: true);
  }

  Future<void> _handleIncomingResponse(AcousticHandshakeMessage respMsg) async {
    if (_phase != AutomaticPairingPhase.initiating ||
        _activeSessionId != respMsg.sessionId ||
        _activeLocalOffer == null) {
      return;
    }
    if (_activePeerEphemeralId != null &&
        respMsg.senderEphemeralId != _activePeerEphemeralId) {
      return;
    }

    final gen = _generation;
    final localOffer = _activeLocalOffer!;
    if (respMsg.cipherSuite != localOffer.cipherSuite) {
      await _failActiveHandshake(
        'Handshake cipher mismatch (${respMsg.cipherSuite.displayName} != ${localOffer.cipherSuite.displayName}).',
      );
      return;
    }

    late final PairingBundle remoteResponse;
    try {
      remoteResponse = PairingBundle(
        deviceName: respMsg.deviceName,
        publicKey: respMsg.publicKey!,
        pairingNonce: respMsg.nonce!,
        cipherSuite: respMsg.cipherSuite,
      );
    } catch (e) {
      await _failActiveHandshake('Invalid handshake response: $e');
      return;
    }

    final candidatePairId = ChirpKeyDerivation.derivePairId(
      pairingManager.localPublicKey,
      remoteResponse.publicKey,
    );
    final existingBefore = pairingManager.findPeer(candidatePairId);

    late final ({PairedPeerRecord peer, String sasCode}) completed;
    try {
      completed = await pairingManager.completePairingWithResponse(
        localOffer: localOffer,
        remoteResponse: remoteResponse,
        peerPlatform: respMsg.platformLabel,
      );
    } catch (e) {
      await _failActiveHandshake('Rejected responder public key: $e');
      return;
    }

    if (_disposed || gen != _generation) {
      await _restoreOrCleanupPending(completed.peer.pairId, existingBefore);
      return;
    }

    final expectedMac = AcousticHandshakeCodec.computeTranscriptMac(
      rootKey: completed.peer.rootKey,
      sessionId: respMsg.sessionId,
      initiatorId: _localId,
      responderId: respMsg.senderEphemeralId,
      initiatorPublicKey: localOffer.publicKey,
      initiatorNonce: localOffer.pairingNonce,
      responderPublicKey: remoteResponse.publicKey,
      responderNonce: remoteResponse.pairingNonce,
      cipherSuite: respMsg.cipherSuite,
      phaseTag: 'R',
      truncateLength: AcousticHandshakeCodec.responseMacBytes,
    );

    if (!ChirpCryptoUtils.constantTimeEquals(
      expectedMac,
      respMsg.transcriptMac!,
    )) {
      await _restoreOrCleanupPending(completed.peer.pairId, existingBefore);
      await _failActiveHandshake(
        'Mismatched handshake transcript detected; connection aborted.',
      );
      return;
    }

    _retryTimer?.cancel();
    _retryTimer = null;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    _activeRemoteResponse = remoteResponse;
    _previousRecordToRestore = existingBefore;
    _pendingConfirmation = PendingTrustConfirmation(
      sessionId: respMsg.sessionId,
      peer: completed.peer,
      peerName: respMsg.deviceName,
      peerPlatform: respMsg.platformLabel,
      peerEphemeralId: respMsg.senderEphemeralId,
      sasCode: completed.sasCode,
      cipherSuite: completed.peer.cipherSuite,
      role: AutomaticPairingRole.initiator,
    );
    _phase = AutomaticPairingPhase.awaitingTrustConfirmation;
    _statusMessage =
        'Confirm connection with ${respMsg.deviceName} (${respMsg.platformLabel})';
    _notifySafely();
  }

  Future<void> _handleIncomingConfirm(AcousticHandshakeMessage confirmMsg) async {
    final pending = _pendingConfirmation;
    if (_phase != AutomaticPairingPhase.awaitingTrustConfirmation ||
        pending == null ||
        pending.sessionId != confirmMsg.sessionId ||
        confirmMsg.senderEphemeralId != pending.peerEphemeralId) {
      return;
    }

    final Uint8List initPub;
    final Uint8List initNonce;
    final Uint8List respPub;
    final Uint8List respNonce;
    final String initId;
    final String respId;

    if (pending.role == AutomaticPairingRole.responder) {
      if (_activeRemoteOffer == null || _activeLocalOffer == null) return;
      initId = pending.peerEphemeralId;
      respId = _localId;
      initPub = _activeRemoteOffer!.publicKey;
      initNonce = _activeRemoteOffer!.pairingNonce;
      respPub = _activeLocalOffer!.publicKey;
      respNonce = _activeLocalOffer!.pairingNonce;
    } else {
      if (_activeLocalOffer == null || _activeRemoteResponse == null) return;
      initId = _localId;
      respId = pending.peerEphemeralId;
      initPub = _activeLocalOffer!.publicKey;
      initNonce = _activeLocalOffer!.pairingNonce;
      respPub = _activeRemoteResponse!.publicKey;
      respNonce = _activeRemoteResponse!.pairingNonce;
    }

    final expectedConfirmMac = AcousticHandshakeCodec.computeTranscriptMac(
      rootKey: pending.peer.rootKey,
      sessionId: confirmMsg.sessionId,
      initiatorId: initId,
      responderId: respId,
      initiatorPublicKey: initPub,
      initiatorNonce: initNonce,
      responderPublicKey: respPub,
      responderNonce: respNonce,
      cipherSuite: pending.cipherSuite,
      phaseTag: 'C',
      truncateLength: AcousticHandshakeCodec.confirmMacBytes,
    );

    if (!ChirpCryptoUtils.constantTimeEquals(
      expectedConfirmMac,
      confirmMsg.transcriptMac!,
    )) {
      await _failActiveHandshake(
        'Peer handshake confirmation check failed; aborting untrusted connection.',
      );
      return;
    }

    _pendingConfirmation = pending.copyWith(peerConfirmed: true);
    _notifySafely();
  }

  Future<void> _handleIncomingReconnectOffer(
    AcousticHandshakeMessage qMsg,
  ) async {
    await pairingManager.initialize();
    if (_disposed) return;

    final pid = qMsg.pairId;
    if (pid == null) return;

    // Idempotent duplicate handling if our Ack for this exact session was lost over air.
    if (_lastReconnectSessionId == qMsg.sessionId &&
        _lastReconnectPairId == pid &&
        _cachedReconnectAckWire != null) {
      unawaited(_transmitWire(_cachedReconnectAckWire!));
      return;
    }

    final record = pairingManager.findPeer(pid);
    if (record == null) {
      // Broadcast manual reconnect probes use anyTargetId ('00000000'); ignore
      // them silently on unrelated bystander devices so they don't abort the
      // target peer's handshake.
      if (qMsg.targetEphemeralId != AcousticHandshakeCodec.anyTargetId) {
        await _sendReconnectReject(
          sessionId: qMsg.sessionId,
          targetEphemeralId: qMsg.senderEphemeralId,
          cipherSuite: qMsg.cipherSuite,
          reasonCode: 'untrusted',
        );
      }
      return;
    }
    if (!record.isVerified) {
      await _sendReconnectReject(
        sessionId: qMsg.sessionId,
        targetEphemeralId: qMsg.senderEphemeralId,
        cipherSuite: qMsg.cipherSuite,
        reasonCode: 'untrusted',
      );
      return;
    }

    // Verify 128-bit HMAC over rootKey, current epoch, and BOTH static X25519 keys.
    final expectedMac = AcousticHandshakeCodec.computeReconnectAuthMac(
      rootKey: record.rootKey,
      sessionId: qMsg.sessionId,
      pairId: record.pairId,
      keyEpoch: record.keyEpoch,
      initiatorId: qMsg.senderEphemeralId,
      responderId: qMsg.targetEphemeralId,
      initiatorPublicKey: record.peerPublicKey,
      responderPublicKey: record.localPublicKey,
      cipherSuite: qMsg.cipherSuite,
      initiatorSalt: qMsg.nonce!,
      phaseTag: 'Q',
    );
    if (!ChirpCryptoUtils.constantTimeEquals(expectedMac, qMsg.transcriptMac!)) {
      await _sendReconnectReject(
        sessionId: qMsg.sessionId,
        targetEphemeralId: qMsg.senderEphemeralId,
        cipherSuite: qMsg.cipherSuite,
        reasonCode: 'authfail',
      );
      return;
    }

    // Handle simultaneous reconnection deterministically: canonical direction 1
    // stays Initiator; direction 2 yields to Responder so both converge cleanly.
    Completer<PeerSecuritySession?>? yieldingCompleter;
    if (isBusy) {
      if (_phase == AutomaticPairingPhase.reconnecting &&
          _activeReconnectPairId == pid) {
        if (record.localDirection == 1) {
          return; // Keep our outgoing Q active; peer (dir 2) will yield.
        }
        yieldingCompleter = _connectCompleter;
        _connectCompleter = null;
        _timeoutTimer?.cancel();
        _timeoutTimer = null;
        _retryTimer?.cancel();
        _retryTimer = null;
      } else {
        return;
      }
    }

    final saltB = ChirpCryptoUtils.randomBytes(PairingBundle.nonceLengthBytes);
    // Compute pre-rotation Ack MAC with current rootKey before epoch advances.
    final ackMac = AcousticHandshakeCodec.computeReconnectAuthMac(
      rootKey: record.rootKey,
      sessionId: qMsg.sessionId,
      pairId: record.pairId,
      keyEpoch: record.keyEpoch,
      initiatorId: qMsg.senderEphemeralId,
      responderId: _localId,
      initiatorPublicKey: record.peerPublicKey,
      responderPublicKey: record.localPublicKey,
      cipherSuite: qMsg.cipherSuite,
      initiatorSalt: qMsg.nonce!,
      responderSalt: saltB,
      phaseTag: 'A',
    );

    final combinedSalt = AcousticHandshakeCodec.computeReconnectRotationSalt(
      sessionId: qMsg.sessionId,
      pairId: record.pairId,
      initiatorSalt: qMsg.nonce!,
      responderSalt: saltB,
    );

    final rotated = await pairingManager.rotatePeerKey(
      record.pairId,
      rotationSalt: combinedSalt,
      newCipherSuite: qMsg.cipherSuite,
      lastConnectedAtUtc: DateTime.now().toUtc(),
      peerPlatform: qMsg.platformLabel,
    );
    final session = await pairingManager.openVerifiedSession(rotated.pairId);

    final ackWire = AcousticHandshakeCodec.encode(
      AcousticHandshakeMessage(
        type: AcousticHandshakeMessageType.reconnectAck,
        sessionId: qMsg.sessionId,
        senderEphemeralId: _localId,
        targetEphemeralId: qMsg.senderEphemeralId,
        cipherSuite: qMsg.cipherSuite,
        platformCode: _localPlatformCode,
        pairId: rotated.pairId,
        nonce: saltB,
        transcriptMac: ackMac,
      ),
    );

    _lastReconnectSessionId = qMsg.sessionId;
    _lastReconnectPairId = rotated.pairId;
    _cachedReconnectAckWire = ackWire;
    _activeSessionId = qMsg.sessionId;
    _activePeerEphemeralId = qMsg.senderEphemeralId;
    _activeReconnectPairId = null;
    _activeReconnectSalt = null;
    _activeReconnectCipher = null;
    _activeReconnectWasAuto = false;
    _connectedSessions[session.pairId] = session;
    _activeSession = session;
    _lastErrorMessage = null;
    _phase = AutomaticPairingPhase.connected;
    _statusMessage = 'Reconnected securely to ${rotated.peerName} (Epoch ${rotated.keyEpoch})';
    if (_ownsTemporaryListener) {
      await stopListening();
    }
    if (yieldingCompleter != null && !yieldingCompleter.isCompleted) {
      yieldingCompleter.complete(session);
    }
    _notifySafely();
    unawaited(_transmitWire(ackWire, waitIfBusy: true));
  }

  Future<void> _handleIncomingReconnectAck(
    AcousticHandshakeMessage aMsg,
  ) async {
    if (_phase != AutomaticPairingPhase.reconnecting ||
        _activeSessionId != aMsg.sessionId ||
        _activeReconnectPairId == null ||
        _activeReconnectSalt == null) {
      return;
    }

    final pid = _activeReconnectPairId!;
    if (aMsg.pairId != pid) {
      await _failActiveHandshake(
        'Reconnect peer identity mismatch (unexpected pairId).',
      );
      return;
    }

    final record = pairingManager.findPeer(pid);
    if (record == null || !record.isVerified) {
      await _failActiveHandshake('Trusted peer record no longer valid.');
      return;
    }

    if (aMsg.cipherSuite != (_activeReconnectCipher ?? record.cipherSuite)) {
      await _failActiveHandshake('Reconnect cipher suite mismatch.');
      return;
    }

    final expectedAckMac = AcousticHandshakeCodec.computeReconnectAuthMac(
      rootKey: record.rootKey,
      sessionId: aMsg.sessionId,
      pairId: record.pairId,
      keyEpoch: record.keyEpoch,
      initiatorId: _localId,
      responderId: aMsg.senderEphemeralId,
      initiatorPublicKey: record.localPublicKey,
      responderPublicKey: record.peerPublicKey,
      cipherSuite: aMsg.cipherSuite,
      initiatorSalt: _activeReconnectSalt!,
      responderSalt: aMsg.nonce!,
      phaseTag: 'A',
    );
    if (!ChirpCryptoUtils.constantTimeEquals(
      expectedAckMac,
      aMsg.transcriptMac!,
    )) {
      await _failActiveHandshake(
        'Peer identity verification failed during reconnect.',
      );
      return;
    }

    final combinedSalt = AcousticHandshakeCodec.computeReconnectRotationSalt(
      sessionId: aMsg.sessionId,
      pairId: record.pairId,
      initiatorSalt: _activeReconnectSalt!,
      responderSalt: aMsg.nonce!,
    );

    _retryTimer?.cancel();
    _retryTimer = null;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;

    final rotated = await pairingManager.rotatePeerKey(
      record.pairId,
      rotationSalt: combinedSalt,
      newCipherSuite: aMsg.cipherSuite,
      lastConnectedAtUtc: DateTime.now().toUtc(),
      peerPlatform: aMsg.platformLabel,
    );
    final session = await pairingManager.openVerifiedSession(rotated.pairId);

    _activeReconnectPairId = null;
    _activeReconnectSalt = null;
    _activeReconnectCipher = null;
    _activeReconnectWasAuto = false;
    _connectedSessions[session.pairId] = session;
    _activeSession = session;
    _lastErrorMessage = null;
    _phase = AutomaticPairingPhase.connected;
    _statusMessage = 'Reconnected securely to ${rotated.peerName} (Epoch ${rotated.keyEpoch})';
    if (_ownsTemporaryListener) {
      await stopListening();
    }
    _completeConnectWaiter(session);
    _notifySafely();
  }

  Future<void> _sendReconnectReject({
    required String sessionId,
    required String targetEphemeralId,
    required ChirpCipherSuite cipherSuite,
    required String reasonCode,
  }) async {
    final wire = AcousticHandshakeCodec.encode(
      AcousticHandshakeMessage(
        type: AcousticHandshakeMessageType.reject,
        sessionId: sessionId,
        senderEphemeralId: _localId,
        targetEphemeralId: targetEphemeralId,
        cipherSuite: cipherSuite,
        platformCode: _localPlatformCode,
        reasonCode: reasonCode,
      ),
    );
    await _transmitWire(wire);
  }

  Future<void> _handleIncomingReject(AcousticHandshakeMessage rejectMsg) async {
    if (!isBusy || _activeSessionId != rejectMsg.sessionId) {
      return;
    }
    if (_activePeerEphemeralId != null &&
        _activePeerEphemeralId != AcousticHandshakeCodec.anyTargetId &&
        rejectMsg.senderEphemeralId != _activePeerEphemeralId) {
      return;
    }
    if (rejectMsg.reasonCode == 'authfail' ||
        rejectMsg.reasonCode == 'untrusted') {
      await _failActiveHandshake(
        _activeReconnectWasAuto
            ? 'Remote device did not verify trusted credentials; manual pairing required.'
            : 'Peer rejected reconnect credentials (${rejectMsg.reasonCode}).',
      );
      return;
    }
    await cancelPairing(
      reason: 'Peer declined or cancelled the connection.',
      sendRejectPacket: false,
    );
  }

  /// Explicitly verifies SAS confirmation (when [expectedSasCode] is supplied)
  /// and activates the encrypted [PeerSecuritySession]. Never activates before
  /// user confirmation succeeds.
  Future<PeerSecuritySession?> confirmConnection({
    String? expectedSasCode,
  }) async {
    final pending = _pendingConfirmation;
    if (_disposed ||
        _phase != AutomaticPairingPhase.awaitingTrustConfirmation ||
        pending == null) {
      throw const PairingVerificationException(
        'No pending connection awaiting trust confirmation.',
      );
    }

    if (expectedSasCode != null) {
      final cleaned = expectedSasCode.replaceAll(RegExp(r'\s+'), '');
      if (!ChirpCryptoUtils.constantTimeEquals(
        utf8.encode(cleaned),
        utf8.encode(pending.sasCode),
      )) {
        await _failActiveHandshake(
          'Security verification number did not match.',
        );
        throw const PairingVerificationException(
          'Security verification number mismatch; device was not trusted.',
        );
      }
    }

    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;

    await pairingManager.confirmPeerTrust(
      pending.peer.pairId,
      lastConnectedAtUtc: DateTime.now().toUtc(),
      peerPlatform: pending.peerPlatform,
    );
    final session = await pairingManager.openVerifiedSession(
      pending.peer.pairId,
    );

    final confirmWire = _buildConfirmWire(pending);
    _connectedSessions[session.pairId] = session;
    _activeSession = session;
    _pendingConfirmation = null;
    _previousRecordToRestore = null;
    _cachedResponseWire = null;
    _lastErrorMessage = null;
    _phase = AutomaticPairingPhase.connected;
    _statusMessage = 'Connected securely to ${pending.peerName}';

    if (_ownsTemporaryListener) {
      await stopListening();
    }
    _completeConnectWaiter(session);
    _notifySafely();

    if (confirmWire != null) {
      unawaited(_transmitWire(confirmWire));
    }
    return session;
  }

  String? _buildConfirmWire(PendingTrustConfirmation pending) {
    final Uint8List initPub;
    final Uint8List initNonce;
    final Uint8List respPub;
    final Uint8List respNonce;
    final String initId;
    final String respId;

    if (pending.role == AutomaticPairingRole.initiator) {
      if (_activeLocalOffer == null || _activeRemoteResponse == null) {
        return null;
      }
      initId = _localId;
      respId = pending.peerEphemeralId;
      initPub = _activeLocalOffer!.publicKey;
      initNonce = _activeLocalOffer!.pairingNonce;
      respPub = _activeRemoteResponse!.publicKey;
      respNonce = _activeRemoteResponse!.pairingNonce;
    } else {
      if (_activeRemoteOffer == null || _activeLocalOffer == null) {
        return null;
      }
      initId = pending.peerEphemeralId;
      respId = _localId;
      initPub = _activeRemoteOffer!.publicKey;
      initNonce = _activeRemoteOffer!.pairingNonce;
      respPub = _activeLocalOffer!.publicKey;
      respNonce = _activeLocalOffer!.pairingNonce;
    }

    final mac = AcousticHandshakeCodec.computeTranscriptMac(
      rootKey: pending.peer.rootKey,
      sessionId: pending.sessionId,
      initiatorId: initId,
      responderId: respId,
      initiatorPublicKey: initPub,
      initiatorNonce: initNonce,
      responderPublicKey: respPub,
      responderNonce: respNonce,
      cipherSuite: pending.cipherSuite,
      phaseTag: 'C',
      truncateLength: AcousticHandshakeCodec.confirmMacBytes,
    );
    return AcousticHandshakeCodec.encode(
      AcousticHandshakeMessage(
        type: AcousticHandshakeMessageType.confirm,
        sessionId: pending.sessionId,
        senderEphemeralId: _localId,
        targetEphemeralId: pending.peerEphemeralId,
        cipherSuite: pending.cipherSuite,
        platformCode: _localPlatformCode,
        transcriptMac: mac,
      ),
    );
  }

  /// Cancels any active handshake or rejects the pending trust prompt cleanly,
  /// ensuring untrusted devices never remain verified or active.
  Future<void> cancelPairing({
    String reason = 'Connection cancelled by user.',
    bool sendRejectPacket = true,
  }) async {
    _generation++;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;

    final pending = _pendingConfirmation;
    final sid = _activeSessionId;
    final peerId = _activePeerEphemeralId;
    final restore = _previousRecordToRestore;

    _pendingConfirmation = null;
    _previousRecordToRestore = null;
    _cachedResponseWire = null;
    _activeLocalOffer = null;
    _activeRemoteOffer = null;
    _activeRemoteResponse = null;
    _activeReconnectPairId = null;
    _activeReconnectSalt = null;
    _activeReconnectCipher = null;
    _activeReconnectWasAuto = false;

    if (pending != null) {
      await _restoreOrCleanupPending(pending.peer.pairId, restore);
    }

    if (sendRejectPacket && sid != null && peerId != null) {
      final rejectWire = AcousticHandshakeCodec.encode(
        AcousticHandshakeMessage(
          type: AcousticHandshakeMessageType.reject,
          sessionId: sid,
          senderEphemeralId: _localId,
          targetEphemeralId: peerId,
          cipherSuite: pending?.cipherSuite ?? ChirpCipherSuite.chaCha20Poly1305,
          platformCode: _localPlatformCode,
          reasonCode: 'cancelled',
        ),
      );
      unawaited(_transmitWire(rejectWire));
    }

    if (_ownsTemporaryListener) {
      await stopListening();
    }
    _phase = AutomaticPairingPhase.cancelled;
    _lastErrorMessage = reason;
    _statusMessage = reason;
    _completeConnectWaiter(null);
    _notifySafely();
  }

  Future<void> _handleHandshakeTimeout() async {
    _generation++;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;

    final pending = _pendingConfirmation;
    final restore = _previousRecordToRestore;
    _pendingConfirmation = null;
    _previousRecordToRestore = null;
    _cachedResponseWire = null;
    _activeLocalOffer = null;
    _activeRemoteOffer = null;
    _activeRemoteResponse = null;
    _activeReconnectPairId = null;
    _activeReconnectSalt = null;
    _activeReconnectCipher = null;
    _activeReconnectWasAuto = false;

    if (pending != null) {
      await _restoreOrCleanupPending(pending.peer.pairId, restore);
    }
    if (_ownsTemporaryListener) {
      await stopListening();
    }

    _phase = AutomaticPairingPhase.timedOut;
    _lastErrorMessage =
        'Connection timed out. Ensure the other device is scanning nearby.';
    _statusMessage = _lastErrorMessage!;
    _completeConnectWaiter(null);
    _notifySafely();
  }

  Future<void> _failActiveHandshake(String message) async {
    _generation++;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;

    final pending = _pendingConfirmation;
    final restore = _previousRecordToRestore;
    _pendingConfirmation = null;
    _previousRecordToRestore = null;
    _cachedResponseWire = null;
    _activeLocalOffer = null;
    _activeRemoteOffer = null;
    _activeRemoteResponse = null;
    _activeReconnectPairId = null;
    _activeReconnectSalt = null;
    _activeReconnectCipher = null;
    _activeReconnectWasAuto = false;

    if (pending != null) {
      await _restoreOrCleanupPending(pending.peer.pairId, restore);
    }
    if (_ownsTemporaryListener) {
      await stopListening();
    }

    _phase = AutomaticPairingPhase.failed;
    _lastErrorMessage = message;
    _statusMessage = message;
    _completeConnectWaiter(null);
    _notifySafely();
  }

  void _armConfirmationTimeout(int gen) {
    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(handshakeTimeout * 3, () {
      if (_disposed || gen != _generation) return;
      if (_phase == AutomaticPairingPhase.awaitingTrustConfirmation) {
        unawaited(_handleHandshakeTimeout());
      }
    });
  }

  Future<void> _restoreOrCleanupPending(
    int pairId,
    PairedPeerRecord? priorRecord,
  ) async {
    if (priorRecord != null && priorRecord.isVerified) {
      try {
        await pairingManager.restorePeerRecord(priorRecord);
      } catch (_) {}
      return;
    }
    try {
      await pairingManager.unpairPeer(pairId);
    } catch (_) {}
  }

  Future<bool> _transmitWire(String wireText, {bool waitIfBusy = false}) async {
    if (_disposed) return false;
    if (_txInFlight) {
      if (!waitIfBusy) return false;
      for (int i = 0; i < 40 && _txInFlight && !_disposed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      if (_disposed || _txInFlight) return false;
    }
    if (isExternalTxBusy?.call() ?? false) return false;

    _txInFlight = true;
    AudioIoService? audio;
    try {
      final raw = _codec.encodeText(
        wireText,
        protocolId: protocolId,
        volume: volume,
      );
      final padded = _padWithSilence(raw);
      audio = _audioServiceFactory();
      final res = await audio.play(padded, outputDeviceId: outputDeviceId);
      return res.samplesPlayed > 0;
    } catch (_) {
      return false;
    } finally {
      if (audio != null) {
        try {
          await audio.dispose();
        } catch (_) {}
      }
      _txInFlight = false;
    }
  }

  Float32List _padWithSilence(Float32List samples) {
    final pre = (preSilenceSeconds * GgwaveConfig.sampleRate).round();
    final post = (postSilenceSeconds * GgwaveConfig.sampleRate).round();
    if (pre <= 0 && post <= 0) return samples;
    final out = Float32List(pre + samples.length + post);
    out.setRange(pre, pre + samples.length, samples);
    return out;
  }

  void _completeConnectWaiter(PeerSecuritySession? session) {
    final c = _connectCompleter;
    _connectCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete(session);
    }
  }

  void _notifySafely() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _timeoutTimer?.cancel();
    _retryTimer?.cancel();
    _completeConnectWaiter(null);
    unawaited(stopListening());
    super.dispose();
  }
}
