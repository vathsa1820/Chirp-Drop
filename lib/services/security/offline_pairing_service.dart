import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'chirp_crypto.dart';
import 'encrypted_packet_codec.dart';
import 'secure_key_storage.dart';

/// Public offline pairing bundle exchanged between nearby devices.
/// Contains ONLY the device's X25519 public key and a public random pairing salt —
/// zero secret key material is ever serialized or transmitted.
class PairingBundle {
  PairingBundle({
    required this.deviceName,
    required Uint8List publicKey,
    required Uint8List pairingNonce,
    this.cipherSuite = ChirpCipherSuite.chaCha20Poly1305,
    this.version = currentVersion,
  }) : publicKey = Uint8List.fromList(publicKey),
       pairingNonce = Uint8List.fromList(pairingNonce) {
    if (version != currentVersion) {
      throw PairingVerificationException(
        'Unsupported pairing bundle version $version (expected $currentVersion).',
      );
    }
    if (this.publicKey.length != ChirpKeyDerivation.x25519KeyLength) {
      throw PairingVerificationException(
        'Invalid X25519 public key length ${this.publicKey.length}.',
      );
    }
    if (this.pairingNonce.length != nonceLengthBytes) {
      throw PairingVerificationException(
        'Invalid pairing nonce length ${this.pairingNonce.length}.',
      );
    }
    if (deviceName.trim().isEmpty) {
      throw const PairingVerificationException('Pairing deviceName must not be empty.');
    }
  }

  static const int currentVersion = 2;
  static const int nonceLengthBytes = 16;
  static const String uriPrefix = 'CDP2:';

  final int version;
  final String deviceName;
  final Uint8List publicKey;
  final Uint8List pairingNonce;
  final ChirpCipherSuite cipherSuite;

  String get fingerprint => ChirpCryptoUtils.formatFingerprint(publicKey);

  /// Encodes public pairing material into compact bytes suitable for OFDM or QR.
  Uint8List toBytes() {
    final nameBytes = utf8.encode(deviceName.trim());
    final truncatedName = nameBytes.length > 64 ? nameBytes.sublist(0, 64) : nameBytes;
    final out = Uint8List(5 + 32 + 16 + truncatedName.length);
    out[0] = 0x43; // 'C'
    out[1] = 0x50; // 'P'
    out[2] = version;
    out[3] = cipherSuite.wireId;
    out[4] = truncatedName.length;
    out.setAll(5, publicKey);
    out.setAll(37, pairingNonce);
    out.setAll(53, truncatedName);
    return out;
  }

  String toShareableCode() {
    return '$uriPrefix${ChirpCryptoUtils.encodeBase64UrlNoPad(toBytes())}';
  }

  static PairingBundle fromBytes(List<int> bytes) {
    if (bytes.length < 54) {
      throw PairingVerificationException(
        'Truncated pairing bundle (${bytes.length} bytes).',
      );
    }
    if (bytes[0] != 0x43 || bytes[1] != 0x50) {
      throw const PairingVerificationException('Invalid pairing bundle header.');
    }
    final version = bytes[2];
    if (version != currentVersion) {
      throw PairingVerificationException(
        'Unsupported pairing bundle version $version.',
      );
    }
    final cipher = ChirpCipherSuite.fromWireId(bytes[3]);
    final nameLen = bytes[4];
    if (nameLen == 0 || bytes.length != 53 + nameLen) {
      throw PairingVerificationException(
        'Malformed pairing bundle name length $nameLen (total=${bytes.length}).',
      );
    }
    final raw = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final pub = Uint8List.sublistView(raw, 5, 37);
    final nonce = Uint8List.sublistView(raw, 37, 53);
    final String name;
    try {
      name = utf8.decode(Uint8List.sublistView(raw, 53, 53 + nameLen));
    } catch (e) {
      throw PairingVerificationException('Invalid UTF-8 name in pairing bundle.', e);
    }
    return PairingBundle(
      deviceName: name,
      publicKey: pub,
      pairingNonce: nonce,
      cipherSuite: cipher,
      version: version,
    );
  }

  static PairingBundle fromShareableCode(String code) {
    final trimmed = code.trim();
    if (!trimmed.startsWith(uriPrefix)) {
      throw const PairingVerificationException(
        'Pairing code must start with "$uriPrefix".',
      );
    }
    final raw = ChirpCryptoUtils.decodeBase64UrlNoPad(
      trimmed.substring(uriPrefix.length),
    );
    return fromBytes(raw);
  }
}

/// Persistent trust record for a paired offline peer.
class PairedPeerRecord {
  PairedPeerRecord({
    required this.pairId,
    required this.peerName,
    this.peerPlatform = 'Device',
    required this.peerPublicKey,
    required this.localPublicKey,
    required this.rootKey,
    required this.keyEpoch,
    required this.cipherSuite,
    required this.localDirection,
    required this.remoteDirection,
    required this.sasCode,
    required this.isVerified,
    required this.pairedAtUtc,
    this.lastConnectedAtUtc,
    this.txTextCounter = 0,
    this.rxTextHighestAccepted = 0,
    List<int>? rxTextBitmapWords,
    List<String>? retiredTransferSalts,
  }) : rxTextBitmapWords = List<int>.from(
         rxTextBitmapWords ?? const <int>[],
       ),
       retiredTransferSalts = List<String>.from(
         retiredTransferSalts ?? const <String>[],
       );

  final int pairId;
  final String peerName;
  final String peerPlatform;
  final Uint8List peerPublicKey;
  final Uint8List localPublicKey;
  final Uint8List rootKey;
  final int keyEpoch;
  final ChirpCipherSuite cipherSuite;
  final int localDirection;
  final int remoteDirection;
  final String sasCode;
  final bool isVerified;
  final DateTime pairedAtUtc;
  final DateTime? lastConnectedAtUtc;
  final int txTextCounter;
  final int rxTextHighestAccepted;
  final List<int> rxTextBitmapWords;
  final List<String> retiredTransferSalts;

  String get peerFingerprint =>
      ChirpCryptoUtils.formatFingerprint(peerPublicKey);

  PairedPeerRecord copyWith({
    String? peerName,
    String? peerPlatform,
    Uint8List? rootKey,
    int? keyEpoch,
    ChirpCipherSuite? cipherSuite,
    bool? isVerified,
    DateTime? lastConnectedAtUtc,
    int? txTextCounter,
    int? rxTextHighestAccepted,
    List<int>? rxTextBitmapWords,
    List<String>? retiredTransferSalts,
  }) {
    return PairedPeerRecord(
      pairId: pairId,
      peerName: peerName ?? this.peerName,
      peerPlatform: peerPlatform ?? this.peerPlatform,
      peerPublicKey: Uint8List.fromList(peerPublicKey),
      localPublicKey: Uint8List.fromList(localPublicKey),
      rootKey: rootKey ?? Uint8List.fromList(this.rootKey),
      keyEpoch: keyEpoch ?? this.keyEpoch,
      cipherSuite: cipherSuite ?? this.cipherSuite,
      localDirection: localDirection,
      remoteDirection: remoteDirection,
      sasCode: sasCode,
      isVerified: isVerified ?? this.isVerified,
      pairedAtUtc: pairedAtUtc,
      lastConnectedAtUtc: lastConnectedAtUtc ?? this.lastConnectedAtUtc,
      txTextCounter: txTextCounter ?? this.txTextCounter,
      rxTextHighestAccepted:
          rxTextHighestAccepted ?? this.rxTextHighestAccepted,
      rxTextBitmapWords: rxTextBitmapWords ?? this.rxTextBitmapWords,
      retiredTransferSalts: retiredTransferSalts ?? this.retiredTransferSalts,
    );
  }

  /// Wipes secret bytes held by this record instance.
  void wipeSecrets() {
    ChirpCryptoUtils.zeroBytes(rootKey);
  }
}

/// Per-file-transfer AEAD session context with directional `K_data` & `K_ack`,
/// strictly monotonic frame counters, and separate replay protection windows.
class TransferEncryptionContext {
  TransferEncryptionContext._({
    required this.pairId,
    required this.keyEpoch,
    required this.cipherSuite,
    required this.sessionSalt,
    required this.localDirection,
    required this.remoteDirection,
    required this._txDataKey,
    required this._rxDataKey,
    required this._txAckKey,
    required this._rxAckKey,
    required this._txCapKey,
    required this._rxCapKey,
    this.requireEncrypted = true,
  });

  factory TransferEncryptionContext.fromRootKey({
    required Uint8List rootKey,
    required int pairId,
    required int keyEpoch,
    required ChirpCipherSuite cipherSuite,
    required int localDirection,
    required int remoteDirection,
    Uint8List? sessionSalt,
    bool requireEncrypted = true,
  }) {
    final salt =
        sessionSalt != null
            ? Uint8List.fromList(sessionSalt)
            : ChirpCryptoUtils.randomBytes(
              EncryptedPacketCodec.sessionSaltLength,
            );
    if (salt.length != EncryptedPacketCodec.sessionSaltLength) {
      throw ChirpSecurityException(
        'sessionSalt must be ${EncryptedPacketCodec.sessionSaltLength} bytes.',
      );
    }

    final txDataKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: rootKey,
      salt: salt,
      domain: EncryptedContextType.fileMeta.kdfDomain,
      pairId: pairId,
      keyEpoch: keyEpoch,
      senderDir: localDirection,
      cipherSuite: cipherSuite,
    );
    final rxDataKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: rootKey,
      salt: salt,
      domain: EncryptedContextType.fileMeta.kdfDomain,
      pairId: pairId,
      keyEpoch: keyEpoch,
      senderDir: remoteDirection,
      cipherSuite: cipherSuite,
    );
    final txAckKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: rootKey,
      salt: salt,
      domain: EncryptedContextType.fileAck.kdfDomain,
      pairId: pairId,
      keyEpoch: keyEpoch,
      senderDir: localDirection,
      cipherSuite: cipherSuite,
    );
    final rxAckKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: rootKey,
      salt: salt,
      domain: EncryptedContextType.fileAck.kdfDomain,
      pairId: pairId,
      keyEpoch: keyEpoch,
      senderDir: remoteDirection,
      cipherSuite: cipherSuite,
    );
    final txCapKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: rootKey,
      salt: salt,
      domain: EncryptedContextType.capabilities.kdfDomain,
      pairId: pairId,
      keyEpoch: keyEpoch,
      senderDir: localDirection,
      cipherSuite: cipherSuite,
    );
    final rxCapKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: rootKey,
      salt: salt,
      domain: EncryptedContextType.capabilities.kdfDomain,
      pairId: pairId,
      keyEpoch: keyEpoch,
      senderDir: remoteDirection,
      cipherSuite: cipherSuite,
    );

    return TransferEncryptionContext._(
      pairId: pairId,
      keyEpoch: keyEpoch,
      cipherSuite: cipherSuite,
      sessionSalt: salt,
      localDirection: localDirection,
      remoteDirection: remoteDirection,
      txDataKey: txDataKey,
      rxDataKey: rxDataKey,
      txAckKey: txAckKey,
      rxAckKey: rxAckKey,
      txCapKey: txCapKey,
      rxCapKey: rxCapKey,
      requireEncrypted: requireEncrypted,
    );
  }

  final int pairId;
  final int keyEpoch;
  final ChirpCipherSuite cipherSuite;
  final Uint8List sessionSalt;
  final int localDirection;
  final int remoteDirection;
  final bool requireEncrypted;

  final Uint8List _txDataKey;
  final Uint8List _rxDataKey;
  final Uint8List _txAckKey;
  final Uint8List _rxAckKey;
  final Uint8List _txCapKey;
  final Uint8List _rxCapKey;

  int _nextDataTxCounter = 0;
  int _nextAckTxCounter = 0;
  int _nextCapTxCounter = 0;

  final ReplayProtectionWindow _rxDataReplayWindow = ReplayProtectionWindow(
    windowSize: 1024,
  );
  final ReplayProtectionWindow _rxAckReplayWindow = ReplayProtectionWindow(
    windowSize: 256,
  );
  final ReplayProtectionWindow _rxCapReplayWindow = ReplayProtectionWindow(
    windowSize: 64,
  );

  bool _disposed = false;

  int get nextDataTxCounterPreview => _nextDataTxCounter + 1;
  int get nextAckTxCounterPreview => _nextAckTxCounter + 1;

  /// Derives a sibling context using the same directional keys for a specific
  /// incoming [remoteSalt] if [sessionSalt] differs.
  void _ensureOpen() {
    if (_disposed) {
      throw const ChirpSecurityException(
        'TransferEncryptionContext has been disposed and wiped.',
      );
    }
  }

  Uint8List sealPduSync({
    required Uint8List innerPdu,
    required EncryptedContextType contextType,
    required int outerPacketId,
  }) {
    _ensureOpen();
    final isAck = contextType == EncryptedContextType.fileAck;
    final isCap = contextType == EncryptedContextType.capabilities;
    final int nextCounter;
    final Uint8List key;
    if (isAck) {
      if (_nextAckTxCounter >= EncryptedPacketCodec.maxUint48) {
        throw const NonceExhaustedException('Transfer ACK nonce counter exhausted.');
      }
      nextCounter = ++_nextAckTxCounter;
      key = _txAckKey;
    } else if (isCap) {
      if (_nextCapTxCounter >= EncryptedPacketCodec.maxUint48) {
        throw const NonceExhaustedException(
          'Capability negotiation nonce counter exhausted.',
        );
      }
      nextCounter = ++_nextCapTxCounter;
      key = _txCapKey;
    } else {
      if (_nextDataTxCounter >= EncryptedPacketCodec.maxUint48) {
        throw const NonceExhaustedException('Transfer data nonce counter exhausted.');
      }
      nextCounter = ++_nextDataTxCounter;
      key = _txDataKey;
    }

    return EncryptedPacketCodec.sealEnvelopeSync(
      plaintext: innerPdu,
      cipherSuite: cipherSuite,
      contextType: contextType,
      pairId: pairId,
      keyEpoch: keyEpoch,
      sessionSalt: sessionSalt,
      senderDirection: localDirection,
      frameCounter: nextCounter,
      outerPacketId: outerPacketId,
      sessionKey: key,
    );
  }

  ({EncryptedEnvelopeHeader header, Uint8List plaintext}) openPduSync({
    required List<int> envelopeBytes,
    required int outerPacketId,
  }) {
    _ensureOpen();
    final header = EncryptedPacketCodec.inspectEnvelopeHeader(envelopeBytes);
    if (header.pairId != pairId) {
      throw AuthenticationFailedException(
        'Packet pairId ${header.pairId} does not match session pairId $pairId.',
      );
    }
    if (header.keyEpoch != keyEpoch) {
      throw AuthenticationFailedException(
        'Packet keyEpoch ${header.keyEpoch} does not match active keyEpoch $keyEpoch.',
      );
    }
    if (!ChirpCryptoUtils.constantTimeEquals(header.sessionSalt, sessionSalt)) {
      throw const AuthenticationFailedException(
        'Packet sessionSalt does not match active transfer session.',
      );
    }
    if (header.senderDirection != remoteDirection) {
      throw AuthenticationFailedException(
        'Invalid senderDirection ${header.senderDirection} (expected $remoteDirection).',
      );
    }

    final isAck = header.contextType == EncryptedContextType.fileAck;
    final isCap = header.contextType == EncryptedContextType.capabilities;
    return EncryptedPacketCodec.openEnvelopeSync(
      envelope: envelopeBytes,
      outerPacketId: outerPacketId,
      sessionKey: isAck
          ? _rxAckKey
          : (isCap ? _rxCapKey : _rxDataKey),
      replayWindow: isAck
          ? _rxAckReplayWindow
          : (isCap ? _rxCapReplayWindow : _rxDataReplayWindow),
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    ChirpCryptoUtils.zeroBytes(_txDataKey);
    ChirpCryptoUtils.zeroBytes(_rxDataKey);
    ChirpCryptoUtils.zeroBytes(_txAckKey);
    ChirpCryptoUtils.zeroBytes(_rxAckKey);
    ChirpCryptoUtils.zeroBytes(_txCapKey);
    ChirpCryptoUtils.zeroBytes(_rxCapKey);
  }
}

/// Active verified cryptographic session for a single paired peer, handling
/// persistent monotonic GGWave text nonces, replay windows, and adaptive
/// dynamic creation/lookup of file-transfer encryption contexts.
class PeerSecuritySession {
  PeerSecuritySession._({
    required this._manager,
    required PairedPeerRecord record,
  }) : _record = record,
       _rxTextWindow = ReplayProtectionWindow(
         windowSize: 256,
         initialHighestAccepted: record.rxTextHighestAccepted,
         seenBitmapWords: record.rxTextBitmapWords,
       ) {
    _loadRetiredSalts(record.retiredTransferSalts);
  }

  final OfflinePairingManager _manager;
  PairedPeerRecord _record;
  ReplayProtectionWindow _rxTextWindow;

  final Map<String, TransferEncryptionContext> _rxTransferContexts =
      <String, TransferEncryptionContext>{};
  final Queue<String> _retiredTransferSaltKeys = Queue<String>();
  final Set<String> _retiredSaltSet = <String>{};
  static const int _maxTrackedSalts = 256;

  void _loadRetiredSalts(List<String> salts) {
    for (final saltKey in salts) {
      if (_retiredSaltSet.add(saltKey)) {
        _retiredTransferSaltKeys.addLast(saltKey);
        while (_retiredTransferSaltKeys.length > _maxTrackedSalts) {
          final dropped = _retiredTransferSaltKeys.removeFirst();
          _retiredSaltSet.remove(dropped);
        }
      }
    }
  }

  PairedPeerRecord get record => _record;
  int get pairId => _record.pairId;
  int get keyEpoch => _record.keyEpoch;
  ChirpCipherSuite get cipherSuite => _record.cipherSuite;
  String get peerName => _record.peerName;
  String get sasCode => _record.sasCode;
  bool get isVerified => _record.isVerified;

  void _refreshRecord(PairedPeerRecord updated) {
    final epochChanged = updated.keyEpoch != _record.keyEpoch;
    _record = updated;
    if (epochChanged) {
      for (final ctx in _rxTransferContexts.values) {
        ctx.dispose();
      }
      _rxTransferContexts.clear();
      _retiredTransferSaltKeys.clear();
      _retiredSaltSet.clear();
      _rxTextWindow = ReplayProtectionWindow(
        windowSize: 256,
        initialHighestAccepted: updated.rxTextHighestAccepted,
        seenBitmapWords: updated.rxTextBitmapWords,
      );
    }
    _loadRetiredSalts(updated.retiredTransferSalts);
    if (!epochChanged &&
        _rxTextWindow.highestAccepted != updated.rxTextHighestAccepted) {
      _rxTextWindow = ReplayProtectionWindow(
        windowSize: 256,
        initialHighestAccepted: updated.rxTextHighestAccepted,
        seenBitmapWords: updated.rxTextBitmapWords,
      );
    }
  }

  /// Derives an unforgeable 32-byte transcript MAC binding negotiated
  /// capabilities (modulation, chunk size, window size, mode) to this
  /// authenticated paired session (`pairId` + `keyEpoch`).
  Uint8List computeCapabilityBindingTag(List<int> transcriptBytes) {
    if (!_record.isVerified) {
      throw const PairingVerificationException(
        'Cannot bind capabilities for an unverified peer session.',
      );
    }
    final taggedMsg = Uint8List.fromList(<int>[
      ...utf8.encode('ChirpDrop-v2-CapBind|pair=${_record.pairId}|epoch=${_record.keyEpoch}|'),
      ...transcriptBytes,
    ]);
    return ChirpKeyDerivation.computeHmacSha256Sync(
      key: _record.rootKey,
      message: taggedMsg,
    );
  }

  /// Verifies [expectedTag] against [computeCapabilityBindingTag], throwing
  /// [AuthenticationFailedException] if capability parameters were downgraded or forged.
  void verifyCapabilityBindingTag(
    List<int> transcriptBytes,
    Uint8List expectedTag,
  ) {
    final computed = computeCapabilityBindingTag(transcriptBytes);
    try {
      if (!ChirpCryptoUtils.constantTimeEquals(computed, expectedTag)) {
        throw const AuthenticationFailedException(
          'Capability negotiation authentication binding mismatch (possible downgrade/tampering).',
        );
      }
    } finally {
      ChirpCryptoUtils.zeroBytes(computed);
    }
  }

  /// Creates an isolated TX/RX [TransferEncryptionContext] for one file transfer.
  /// If [sessionSalt] is omitted, draws 16 fresh CSPRNG bytes so restarts/resumes
  /// NEVER collide on keys/nonces.
  TransferEncryptionContext createFileTransferContext({
    Uint8List? sessionSalt,
    bool requireEncrypted = true,
  }) {
    if (!_record.isVerified) {
      throw const PairingVerificationException(
        'Cannot create file encryption context for unverified peer.',
      );
    }
    return TransferEncryptionContext.fromRootKey(
      rootKey: _record.rootKey,
      pairId: _record.pairId,
      keyEpoch: _record.keyEpoch,
      cipherSuite: _record.cipherSuite,
      localDirection: _record.localDirection,
      remoteDirection: _record.remoteDirection,
      sessionSalt: sessionSalt,
      requireEncrypted: requireEncrypted,
    );
  }

  /// Resolves or creates a stateful RX [TransferEncryptionContext] for an incoming
  /// Protocol v2 wire packet, enforcing `pairId`, `keyEpoch`, anti-replay, and
  /// protecting against whole-session `META` salt replay.
  TransferEncryptionContext resolveIncomingTransferContext(
    List<int> wirePacket, {
    int outerHeaderSize = 12,
    int outerCrcSize = 4,
    bool requireEncrypted = true,
  }) {
    if (!_record.isVerified) {
      throw const PairingVerificationException(
        'Cannot decrypt incoming packets from an unverified peer.',
      );
    }
    if (wirePacket.length < outerHeaderSize + outerCrcSize + EncryptedPacketCodec.totalOverheadBytes) {
      throw const UnsupportedSecurityProtocolException(
        'Truncated encrypted wire packet.',
      );
    }
    final inner = wirePacket.sublist(
      outerHeaderSize,
      wirePacket.length - outerCrcSize,
    );
    final header = EncryptedPacketCodec.inspectEnvelopeHeader(inner);
    if (header.pairId != _record.pairId) {
      throw AuthenticationFailedException(
        'Incoming packet pairId ${header.pairId} does not match paired peer ${_record.pairId}.',
      );
    }
    if (header.keyEpoch != _record.keyEpoch) {
      throw AuthenticationFailedException(
        'Incoming packet keyEpoch ${header.keyEpoch} != active epoch ${_record.keyEpoch}.',
      );
    }

    final saltKey = ChirpCryptoUtils.encodeBase64UrlNoPad(header.sessionSalt);
    final existing = _rxTransferContexts[saltKey];
    if (existing != null) {
      return existing;
    }
    if (_retiredSaltSet.contains(saltKey)) {
      throw const ReplayDetectedException(
        'Replayed sessionSalt from an already retired transfer session.',
      );
    }

    final created = createFileTransferContext(
      sessionSalt: header.sessionSalt,
      requireEncrypted: requireEncrypted,
    );
    if (_rxTransferContexts.length >= 16) {
      final oldestKey = _rxTransferContexts.keys.first;
      _rxTransferContexts.remove(oldestKey)?.dispose();
    }
    _rxTransferContexts[saltKey] = created;
    return created;
  }

  /// Marks a transfer's [sessionSalt] retired after transfer completion so
  /// exact replay of a completed transfer is rejected cleanly.
  void retireTransferSalt(Uint8List sessionSalt) {
    final saltKey = ChirpCryptoUtils.encodeBase64UrlNoPad(sessionSalt);
    _rxTransferContexts.remove(saltKey)?.dispose();
    if (_retiredSaltSet.add(saltKey)) {
      _retiredTransferSaltKeys.addLast(saltKey);
      while (_retiredTransferSaltKeys.length > _maxTrackedSalts) {
        final dropped = _retiredTransferSaltKeys.removeFirst();
        _retiredSaltSet.remove(dropped);
      }
    }
  }

  /// Retires [sessionSalt] in memory AND persists it into [SecureKeyStorage]
  /// so full-session replay attacks remain blocked across application restarts.
  Future<void> retireTransferSaltPersisted(Uint8List sessionSalt) async {
    retireTransferSalt(sessionSalt);
    _record = await _manager._updateCounters(
      pairId: _record.pairId,
      retiredTransferSalts: _retiredTransferSaltKeys.toList(growable: false),
    );
  }

  Uint8List _deriveTextKey({required int senderDirection}) {
    final epochSalt = Uint8List(4);
    ByteData.sublistView(epochSalt).setUint32(0, _record.keyEpoch, Endian.big);
    return ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: _record.rootKey,
      salt: epochSalt,
      domain: EncryptedContextType.ofdmText.kdfDomain,
      pairId: _record.pairId,
      keyEpoch: _record.keyEpoch,
      senderDir: senderDirection,
      cipherSuite: _record.cipherSuite,
    );
  }

  /// Encrypts [utf8Text] using persisted monotonic TX counter (`txTextCounter`)
  /// so two GGWave messages can NEVER reuse a `(key, nonce)` even across restarts.
  Future<String> sealGgwaveText(String utf8Text) async {
    return (await sealGgwaveTextWithMetadata(utf8Text)).wireText;
  }

  /// Same as [sealGgwaveText], also returning the wire packet's authenticated
  /// [keyEpoch], [senderDirection], and [messageCounter].
  Future<({
    String wireText,
    int keyEpoch,
    int senderDirection,
    int messageCounter,
  })>
  sealGgwaveTextWithMetadata(String utf8Text) async {
    if (!_record.isVerified) {
      throw const PairingVerificationException(
        'Peer trust must be verified before encrypting GGWave messages.',
      );
    }
    final nextCounter = _record.txTextCounter + 1;
    if (nextCounter > EncryptedPacketCodec.maxUint48) {
      throw const NonceExhaustedException(
        'Text nonce counter exhausted; rotate peer key to start a new epoch.',
      );
    }
    // Persist incremented TX counter BEFORE returning ciphertext so crash/restart
    // cannot revert to an already-used counter.
    _record = await _manager._updateCounters(
      pairId: _record.pairId,
      txTextCounter: nextCounter,
    );

    final epoch = _record.keyEpoch;
    final senderDir = _record.localDirection;
    final txKey = _deriveTextKey(senderDirection: senderDir);
    try {
      final wireText = EncryptedPacketCodec.sealGgwaveTextSync(
        utf8Text: utf8Text,
        cipherSuite: _record.cipherSuite,
        pairId: _record.pairId,
        keyEpoch: epoch,
        senderDirection: senderDir,
        messageCounter: nextCounter,
        textSessionKey: txKey,
      );
      return (
        wireText: wireText,
        keyEpoch: epoch,
        senderDirection: senderDir,
        messageCounter: nextCounter,
      );
    } finally {
      ChirpCryptoUtils.zeroBytes(txKey);
    }
  }

  /// Authenticates and decrypts an incoming `"CD2:..."` GGWave packet,
  /// rejecting tampered, wrong-key, wrong-epoch, or replayed messages, and
  /// persisting the updated RX anti-replay window.
  Future<String> openGgwaveText(String wireText) async {
    return (await openGgwaveTextWithMetadata(wireText)).text;
  }

  /// Same as [openGgwaveText], also returning the decrypted packet's
  /// [keyEpoch], [senderDirection], and [messageCounter].
  Future<({
    String text,
    int keyEpoch,
    int senderDirection,
    int messageCounter,
  })>
  openGgwaveTextWithMetadata(String wireText) async {
    if (!_record.isVerified) {
      throw const PairingVerificationException(
        'Peer trust must be verified before decrypting GGWave messages.',
      );
    }
    final expectedEpoch = _record.keyEpoch;
    final remoteDir = _record.remoteDirection;
    final rxKey = _deriveTextKey(senderDirection: remoteDir);
    try {
      final result = EncryptedPacketCodec.openGgwaveTextSync(
        wireText: wireText,
        expectedPairId: _record.pairId,
        expectedKeyEpoch: expectedEpoch,
        remoteSenderDirection: remoteDir,
        remoteTextKey: rxKey,
        replayWindow: _rxTextWindow,
      );
      _record = await _manager._updateCounters(
        pairId: _record.pairId,
        rxTextHighestAccepted: _rxTextWindow.highestAccepted,
        rxTextBitmapWords: _rxTextWindow.exportBitmapWords(),
      );
      return (
        text: result.text,
        keyEpoch: expectedEpoch,
        senderDirection: remoteDir,
        messageCounter: result.messageCounter,
      );
    } finally {
      ChirpCryptoUtils.zeroBytes(rxKey);
    }
  }

  void dispose() {
    for (final ctx in _rxTransferContexts.values) {
      ctx.dispose();
    }
    _rxTransferContexts.clear();
  }
}

/// Manages local device X25519 identity, completely offline device pairing,
/// SAS visual trust confirmation, HKDF root/session keys, key rotation, and
/// platform-secure secret persistence.
class OfflinePairingManager {
  OfflinePairingManager({
    SecureKeyStorage? storage,
    this.localDeviceName = 'ChirpDrop Device',
  }) : storage = storage ?? createPlatformSecureKeyStorage();

  final SecureKeyStorage storage;
  final String localDeviceName;

  static const String _identitySeedKey = 'identity.x25519.seed.v2';
  static const String _identityPubKey = 'identity.x25519.pub.v2';
  static const String _peerPrefix = 'peer.v2.';

  SimpleKeyPairData? _identityKeyPair;
  Uint8List? _localPublicKey;
  final Map<int, PairedPeerRecord> _peers = <int, PairedPeerRecord>{};
  final Map<int, PeerSecuritySession> _sessions = <int, PeerSecuritySession>{};
  bool _initialized = false;

  bool get isInitialized => _initialized;
  Uint8List get localPublicKey {
    final pub = _localPublicKey;
    if (pub == null) {
      throw const ChirpSecurityException('OfflinePairingManager not initialized.');
    }
    return Uint8List.fromList(pub);
  }

  String get localFingerprint => ChirpCryptoUtils.formatFingerprint(localPublicKey);

  List<PairedPeerRecord> get pairedPeers =>
      List<PairedPeerRecord>.unmodifiable(_peers.values);

  /// Remembers only peers whose out-of-band SAS confirmation succeeded, sorted
  /// most-recently-trusted first and deduplicated by [PairedPeerRecord.pairId].
  List<PairedPeerRecord> get trustedPeers {
    final byId = <int, PairedPeerRecord>{};
    for (final peer in _peers.values) {
      if (peer.isVerified) {
        byId[peer.pairId] = peer;
      }
    }
    final list = byId.values.toList(growable: false)
      ..sort((a, b) {
        final cmp = b.pairedAtUtc.compareTo(a.pairedAtUtc);
        return cmp != 0 ? cmp : a.pairId.compareTo(b.pairId);
      });
    return List<PairedPeerRecord>.unmodifiable(list);
  }

  /// Peers present in storage whose SAS verification has not been confirmed.
  List<PairedPeerRecord> get pendingUnverifiedPeers {
    final list = _peers.values
        .where((peer) => !peer.isVerified)
        .toList(growable: false)
      ..sort((a, b) => b.pairedAtUtc.compareTo(a.pairedAtUtc));
    return List<PairedPeerRecord>.unmodifiable(list);
  }

  /// Finds a persisted peer record by [pairId], or `null` if unknown.
  PairedPeerRecord? findPeer(int pairId) => _peers[pairId];

  /// Finds a persisted peer record matching [publicKey] in constant time.
  PairedPeerRecord? findPeerByPublicKey(Uint8List publicKey) {
    for (final peer in _peers.values) {
      if (ChirpCryptoUtils.constantTimeEquals(peer.peerPublicKey, publicKey)) {
        return peer;
      }
    }
    return null;
  }

  /// Initializes or loads the device's X25519 identity keypair and persisted
  /// paired peer secrets from platform-secure [storage].
  Future<void> initialize() async {
    if (_initialized) return;

    final savedSeed = await storage.readSecret(_identitySeedKey);
    final savedPub = await storage.readSecret(_identityPubKey);
    if (savedSeed != null &&
        savedSeed.length == ChirpKeyDerivation.x25519KeyLength) {
      _identityKeyPair = await ChirpKeyDerivation.keyPairFromSeed(savedSeed);
      ChirpCryptoUtils.zeroBytes(savedSeed);
      final pub = Uint8List.fromList((await _identityKeyPair!.extractPublicKey()).bytes);
      _localPublicKey = pub;
      if (savedPub == null || !ChirpCryptoUtils.constantTimeEquals(savedPub, pub)) {
        await storage.writeSecret(_identityPubKey, pub);
      }
    } else {
      final generated = await ChirpKeyDerivation.generateIdentityKeyPair();
      final seed = Uint8List.fromList(generated.bytes);
      final pub = Uint8List.fromList(generated.publicKey.bytes);
      try {
        await storage.writeSecret(_identitySeedKey, seed);
        await storage.writeSecret(_identityPubKey, pub);
      } finally {
        ChirpCryptoUtils.zeroBytes(seed);
      }
      _identityKeyPair = generated;
      _localPublicKey = pub;
    }

    await _loadAllPeersFromStorage();
    _initialized = true;
  }

  Future<void> _ensureInitialized() async {
    if (!_initialized) {
      await initialize();
    }
  }

  /// Creates an offline pairing offer bundle containing only public key & random
  /// challenge nonce (safe to share over audio, QR, or local screen).
  Future<PairingBundle> createPairingOffer({
    ChirpCipherSuite cipherSuite = ChirpCipherSuite.chaCha20Poly1305,
  }) async {
    await _ensureInitialized();
    final nonce = ChirpCryptoUtils.randomBytes(PairingBundle.nonceLengthBytes);
    return PairingBundle(
      deviceName: localDeviceName,
      publicKey: localPublicKey,
      pairingNonce: nonce,
      cipherSuite: cipherSuite,
    );
  }

  /// Processes a remote peer's offline pairing offer, establishes the shared
  /// ECDH root secret + 6-digit SAS code, saves the unverified peer record, and
  /// returns our response bundle to return to the initiator.
  Future<({PairedPeerRecord peer, PairingBundle responseBundle, String sasCode})>
  acceptPairingOffer(
    PairingBundle remoteOffer, {
    String peerPlatform = 'Device',
  }) async {
    await _ensureInitialized();
    final myNonce = ChirpCryptoUtils.randomBytes(PairingBundle.nonceLengthBytes);
    final peer = await _establishPendingPairing(
      remoteBundle: remoteOffer,
      localNonce: myNonce,
      negotiatedCipher: remoteOffer.cipherSuite,
      peerPlatform: peerPlatform,
    );
    final response = PairingBundle(
      deviceName: localDeviceName,
      publicKey: localPublicKey,
      pairingNonce: myNonce,
      cipherSuite: remoteOffer.cipherSuite,
    );
    return (peer: peer, responseBundle: response, sasCode: peer.sasCode);
  }

  /// Completes pairing on the offer initiator side once the remote response
  /// bundle (including remote public key & response nonce) is received.
  Future<({PairedPeerRecord peer, String sasCode})> completePairingWithResponse({
    required PairingBundle localOffer,
    required PairingBundle remoteResponse,
    String peerPlatform = 'Device',
  }) async {
    await _ensureInitialized();
    final peer = await _establishPendingPairing(
      remoteBundle: remoteResponse,
      localNonce: localOffer.pairingNonce,
      negotiatedCipher: localOffer.cipherSuite,
      peerPlatform: peerPlatform,
    );
    return (peer: peer, sasCode: peer.sasCode);
  }

  Future<PairedPeerRecord> _establishPendingPairing({
    required PairingBundle remoteBundle,
    required Uint8List localNonce,
    required ChirpCipherSuite negotiatedCipher,
    String peerPlatform = 'Device',
  }) async {
    final kp = _identityKeyPair!;
    final myPub = localPublicKey;
    if (ChirpCryptoUtils.constantTimeEquals(myPub, remoteBundle.publicKey)) {
      throw const PairingVerificationException(
        'Cannot pair a device with its own public key.',
      );
    }

    final sharedSecret = await ChirpKeyDerivation.computeSharedSecret(
      localKeyPair: kp,
      remotePublicKeyBytes: remoteBundle.publicKey,
    );
    try {
      final pairId = ChirpKeyDerivation.derivePairId(
        myPub,
        remoteBundle.publicKey,
      );
      final ordered = ChirpKeyDerivation.canonicalOrder(
        myPub,
        remoteBundle.publicKey,
      );
      final localDir = ordered.firstIsLow ? 1 : 2;
      final remoteDir = ordered.firstIsLow ? 2 : 1;

      final sasCode = await ChirpKeyDerivation.deriveSasCode(
        sharedSecret: sharedSecret,
        localPub: myPub,
        localNonce: localNonce,
        remotePub: remoteBundle.publicKey,
        remoteNonce: remoteBundle.pairingNonce,
      );
      final rootKey = await ChirpKeyDerivation.deriveRootKey(
        sharedSecret: sharedSecret,
        localPub: myPub,
        localNonce: localNonce,
        remotePub: remoteBundle.publicKey,
        remoteNonce: remoteBundle.pairingNonce,
      );

      final record = PairedPeerRecord(
        pairId: pairId,
        peerName: remoteBundle.deviceName,
        peerPlatform: peerPlatform,
        peerPublicKey: Uint8List.fromList(remoteBundle.publicKey),
        localPublicKey: myPub,
        rootKey: rootKey,
        keyEpoch: 1,
        cipherSuite: negotiatedCipher,
        localDirection: localDir,
        remoteDirection: remoteDir,
        sasCode: sasCode,
        isVerified: false,
        pairedAtUtc: DateTime.now().toUtc(),
      );
      await _persistPeerRecord(record);
      return record;
    } finally {
      ChirpCryptoUtils.zeroBytes(sharedSecret);
    }
  }

  /// Marks [pairId] as SAS-verified after visual confirmation on both devices.
  Future<PairedPeerRecord> confirmPeerTrust(
    int pairId, {
    DateTime? lastConnectedAtUtc,
    String? peerPlatform,
  }) async {
    await _ensureInitialized();
    final existing = _peers[pairId];
    if (existing == null) {
      throw PairingVerificationException('Unknown paired peer $pairId.');
    }
    final verified = existing.copyWith(
      isVerified: true,
      lastConnectedAtUtc: lastConnectedAtUtc ?? DateTime.now().toUtc(),
      peerPlatform: peerPlatform,
    );
    await _persistPeerRecord(verified);
    return verified;
  }

  /// Updates persisted display name, platform, or last-connected timestamp
  /// for an existing trusted peer without duplicating entries.
  Future<PairedPeerRecord> updateConnectionMetadata(
    int pairId, {
    String? peerName,
    String? peerPlatform,
    DateTime? lastConnectedAtUtc,
  }) async {
    await _ensureInitialized();
    final existing = _peers[pairId];
    if (existing == null) {
      throw PairingVerificationException('Unknown paired peer $pairId.');
    }
    final updated = existing.copyWith(
      peerName: peerName,
      peerPlatform: peerPlatform,
      lastConnectedAtUtc: lastConnectedAtUtc ?? DateTime.now().toUtc(),
    );
    await _persistPeerRecord(updated);
    return updated;
  }

  /// Restores a previously verified [PairedPeerRecord] when a fresh handshake
  /// attempt is cancelled or fails before trust confirmation.
  Future<void> restorePeerRecord(PairedPeerRecord record) async {
    await _ensureInitialized();
    await _persistPeerRecord(record);
  }

  /// Opens a verified [PeerSecuritySession] ready for AEAD encryption/decryption.
  Future<PeerSecuritySession> openVerifiedSession(int pairId) async {
    await _ensureInitialized();
    final record = _peers[pairId];
    if (record == null) {
      throw PairingVerificationException('No pairing found for pairId=$pairId.');
    }
    if (!record.isVerified) {
      throw PairingVerificationException(
        'Peer "${record.peerName}" (SAS ${record.sasCode}) has not been confirmed yet.',
      );
    }
    return _sessions.putIfAbsent(
      pairId,
      () => PeerSecuritySession._(manager: this, record: record),
    ).._refreshRecord(record);
  }

  /// Rotates the peer's root key deterministically when both peers synchronize on
  /// [rotationSalt] (or via fresh ephemeral/epoch step), advancing `keyEpoch + 1`,
  /// resetting replay counters, and zeroing the previous key.
  Future<PairedPeerRecord> rotatePeerKey(
    int pairId, {
    required Uint8List rotationSalt,
    ChirpCipherSuite? newCipherSuite,
    DateTime? lastConnectedAtUtc,
    String? peerName,
    String? peerPlatform,
  }) async {
    await _ensureInitialized();
    if (rotationSalt.length < 16) {
      throw const ChirpSecurityException(
        'rotationSalt must be at least 16 bytes.',
      );
    }
    final existing = _peers[pairId];
    if (existing == null) {
      throw PairingVerificationException('Unknown paired peer $pairId.');
    }
    final nextEpoch = existing.keyEpoch + 1;
    final nextRoot = ChirpKeyDerivation.deriveRotatedRootKeySync(
      currentRootKey: existing.rootKey,
      pairId: pairId,
      nextEpoch: nextEpoch,
      rotationSalt: rotationSalt,
    );
    final rotated = existing.copyWith(
      peerName: peerName,
      peerPlatform: peerPlatform,
      rootKey: nextRoot,
      keyEpoch: nextEpoch,
      cipherSuite: newCipherSuite ?? existing.cipherSuite,
      lastConnectedAtUtc: lastConnectedAtUtc ?? existing.lastConnectedAtUtc,
      txTextCounter: 0,
      rxTextHighestAccepted: 0,
      rxTextBitmapWords: const <int>[],
      retiredTransferSalts: const <String>[],
    );
    existing.wipeSecrets();
    await _persistPeerRecord(rotated);
    return rotated;
  }

  /// Removes pairing trust and wipes all stored secrets for [pairId].
  Future<void> unpairPeer(int pairId) async {
    await _ensureInitialized();
    _sessions.remove(pairId)?.dispose();
    _peers.remove(pairId)?.wipeSecrets();
    await storage.deleteSecret('$_peerPrefix$pairId');
  }

  /// Rotates the device's own X25519 identity keypair and clears all existing
  /// pairings safely (wiping secrets from memory and platform storage).
  Future<void> resetIdentityAndPairings() async {
    for (final s in _sessions.values) {
      s.dispose();
    }
    _sessions.clear();
    for (final p in _peers.values) {
      p.wipeSecrets();
    }
    _peers.clear();
    ChirpCryptoUtils.zeroBytes(_localPublicKey);
    _localPublicKey = null;
    _identityKeyPair = null;
    _initialized = false;
    await storage.clearAll();
    await initialize();
  }

  Future<PairedPeerRecord> _updateCounters({
    required int pairId,
    int? txTextCounter,
    int? rxTextHighestAccepted,
    List<int>? rxTextBitmapWords,
    List<String>? retiredTransferSalts,
  }) async {
    final existing = _peers[pairId];
    if (existing == null) {
      throw PairingVerificationException('Missing peer $pairId during counter update.');
    }
    final updated = existing.copyWith(
      txTextCounter: txTextCounter,
      rxTextHighestAccepted: rxTextHighestAccepted,
      rxTextBitmapWords: rxTextBitmapWords,
      retiredTransferSalts: retiredTransferSalts,
    );
    await _persistPeerRecord(updated);
    return updated;
  }

  Future<void> _persistPeerRecord(PairedPeerRecord record) async {
    final payload = jsonEncode(<String, Object?>{
      'v': 2,
      'pairId': record.pairId,
      'peerName': record.peerName,
      'peerPlatform': record.peerPlatform,
      'peerPublicKey': ChirpCryptoUtils.encodeBase64UrlNoPad(record.peerPublicKey),
      'localPublicKey': ChirpCryptoUtils.encodeBase64UrlNoPad(record.localPublicKey),
      'rootKey': ChirpCryptoUtils.encodeBase64UrlNoPad(record.rootKey),
      'keyEpoch': record.keyEpoch,
      'cipherSuite': record.cipherSuite.wireId,
      'localDirection': record.localDirection,
      'remoteDirection': record.remoteDirection,
      'sasCode': record.sasCode,
      'isVerified': record.isVerified,
      'pairedAtUtc': record.pairedAtUtc.toIso8601String(),
      if (record.lastConnectedAtUtc != null)
        'lastConnectedAtUtc': record.lastConnectedAtUtc!.toIso8601String(),
      'txTextCounter': record.txTextCounter,
      'rxTextHighestAccepted': record.rxTextHighestAccepted,
      'rxTextBitmapWords': record.rxTextBitmapWords,
      'retiredTransferSalts': record.retiredTransferSalts,
    });
    final encoded = Uint8List.fromList(utf8.encode(payload));
    try {
      await storage.writeSecret('$_peerPrefix${record.pairId}', encoded);
    } finally {
      ChirpCryptoUtils.zeroBytes(encoded);
    }
    _peers[record.pairId] = record;
    _sessions[record.pairId]?._refreshRecord(record);
  }

  Future<void> _loadAllPeersFromStorage() async {
    final keys = await storage.listKeys(prefix: _peerPrefix);
    for (final k in keys) {
      final raw = await storage.readSecret(k);
      if (raw == null) continue;
      try {
        final jsonMap = jsonDecode(utf8.decode(raw)) as Map<String, Object?>;
        final pairId = (jsonMap['pairId'] as num).toInt();
        final record = PairedPeerRecord(
          pairId: pairId,
          peerName: jsonMap['peerName'] as String,
          peerPlatform: jsonMap['peerPlatform'] as String? ?? 'Device',
          peerPublicKey: ChirpCryptoUtils.decodeBase64UrlNoPad(
            jsonMap['peerPublicKey'] as String,
          ),
          localPublicKey: ChirpCryptoUtils.decodeBase64UrlNoPad(
            jsonMap['localPublicKey'] as String,
          ),
          rootKey: ChirpCryptoUtils.decodeBase64UrlNoPad(
            jsonMap['rootKey'] as String,
          ),
          keyEpoch: (jsonMap['keyEpoch'] as num).toInt(),
          cipherSuite: ChirpCipherSuite.fromWireId(
            (jsonMap['cipherSuite'] as num).toInt(),
          ),
          localDirection: (jsonMap['localDirection'] as num).toInt(),
          remoteDirection: (jsonMap['remoteDirection'] as num).toInt(),
          sasCode: jsonMap['sasCode'] as String,
          isVerified: jsonMap['isVerified'] as bool,
          pairedAtUtc: DateTime.parse(jsonMap['pairedAtUtc'] as String),
          lastConnectedAtUtc: jsonMap['lastConnectedAtUtc'] is String
              ? DateTime.tryParse(jsonMap['lastConnectedAtUtc'] as String)
              : null,
          txTextCounter: (jsonMap['txTextCounter'] as num).toInt(),
          rxTextHighestAccepted:
              (jsonMap['rxTextHighestAccepted'] as num).toInt(),
          rxTextBitmapWords: (jsonMap['rxTextBitmapWords'] as List<Object?>)
              .map((e) => (e as num).toInt())
              .toList(growable: false),
          retiredTransferSalts:
              (jsonMap['retiredTransferSalts'] as List<Object?>?)
                  ?.map((e) => e.toString())
                  .toList(growable: false),
        );
        _peers[pairId] = record;
      } finally {
        ChirpCryptoUtils.zeroBytes(raw);
      }
    }
  }
}
