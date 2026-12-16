import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import '../audio_models.dart';
import '../audio_service.dart';
import '../ggwave/ggwave_service.dart';
import '../security/chirp_crypto.dart';
import '../security/offline_pairing_service.dart';

/// Current operational state of real offline acoustic device discovery.
enum DiscoveryStatus {
  idle,
  scanning,
  unavailable,
}

/// Real device detected from an unauthenticated offline acoustic beacon.
///
/// Discovery beacons are NEVER cryptographically authenticated and NEVER
/// establish trust or identity bindings on their own.
class DiscoveredDevice {
  const DiscoveredDevice({
    required this.deviceId,
    required this.displayName,
    required this.platformLabel,
    required this.fingerprintPrefix,
    required this.lastSeenAt,
    this.matchesRememberedHint = false,
    this.signalCount = 1,
  });

  final String deviceId;
  final String displayName;
  final String platformLabel;
  final String fingerprintPrefix;
  final DateTime lastSeenAt;

  /// Purely informational UI hint indicating whether an unauthenticated beacon
  /// claims an identifier overlapping a known device; NEVER grants trust.
  final bool matchesRememberedHint;
  final int signalCount;

  /// Always `false` for unauthenticated discovery broadcasts. Real trust
  /// exists solely inside [OfflinePairingManager.trustedPeers] after SAS verification.
  bool get isTrusted => false;

  /// Always `null`: unauthenticated beacons MUST NOT resolve to a stored `pairId`.
  int? get pairId => null;

  DiscoveredDevice copyWith({
    String? displayName,
    String? platformLabel,
    DateTime? lastSeenAt,
    bool? matchesRememberedHint,
    int? signalCount,
  }) {
    return DiscoveredDevice(
      deviceId: deviceId,
      displayName: displayName ?? this.displayName,
      platformLabel: platformLabel ?? this.platformLabel,
      fingerprintPrefix: fingerprintPrefix,
      lastSeenAt: lastSeenAt ?? this.lastSeenAt,
      matchesRememberedHint:
          matchesRememberedHint ?? this.matchesRememberedHint,
      signalCount: signalCount ?? this.signalCount,
    );
  }
}

/// Compact offline acoustic beacon packet (`<= 100` UTF-8 bytes) carried via
/// GGWave audio frames using a rotating ephemeral 32-bit session identifier
/// so passive observers cannot track a device's static X25519 identity key.
@immutable
class AcousticBeaconPayload {
  const AcousticBeaconPayload({
    required this.ephemeralId,
    required this.platformCode,
    required this.displayName,
  });

  static const String prefix = 'CDB1';

  final String ephemeralId;
  final String platformCode;
  final String displayName;

  String get fingerprintPrefix => ephemeralId;

  String get platformLabel => switch (platformCode) {
    'W' => 'Windows',
    'A' => 'Android',
    'M' => 'macOS',
    'I' => 'iOS',
    _ => 'Device',
  };

  static String currentPlatformCode() {
    if (kIsWeb) return 'D';
    if (Platform.isWindows) return 'W';
    if (Platform.isAndroid) return 'A';
    if (Platform.isMacOS) return 'M';
    if (Platform.isIOS) return 'I';
    return 'D';
  }

  /// Generates a cryptographically random 8-char uppercase hex ephemeral ID.
  static String generateEphemeralId() {
    final bytes = ChirpCryptoUtils.randomBytes(4);
    final buf = StringBuffer();
    for (final b in bytes) {
      buf.write(b.toRadixString(16).padLeft(2, '0').toUpperCase());
    }
    return buf.toString();
  }

  /// Normalizes a hex identifier into an 8-char uppercase hex prefix.
  static String normalizeHexPrefix(String raw) {
    final hexOnly = raw.toUpperCase().replaceAll(RegExp(r'[^0-9A-F]'), '');
    if (hexOnly.isEmpty) {
      return generateEphemeralId();
    }
    if (hexOnly.length >= 8) {
      return hexOnly.substring(0, 8);
    }
    return hexOnly.padRight(8, '0');
  }

  /// Kept for UI formatting of trusted peer fingerprints (not beacon broadcasts).
  static String normalizeFingerprintPrefix(String raw) =>
      normalizeHexPrefix(raw);

  String encode() {
    final id = normalizeHexPrefix(ephemeralId);
    final sanitizedName = displayName
        .replaceAll('|', ' ')
        .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
        .trim();
    final safeName = sanitizedName.isEmpty ? 'ChirpDrop Device' : sanitizedName;
    var truncated = safeName;
    while (utf8.encode('$prefix|$id|$platformCode|$truncated').length > 100 &&
        truncated.isNotEmpty) {
      truncated = truncated.substring(0, truncated.length - 1);
    }
    return '$prefix|$id|$platformCode|$truncated';
  }

  static AcousticBeaconPayload? tryParse(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('$prefix|')) {
      return null;
    }
    final parts = trimmed.split('|');
    if (parts.length < 4 || parts[0] != prefix) {
      return null;
    }
    final id = parts[1].toUpperCase();
    if (!RegExp(r'^[0-9A-F]{6,16}$').hasMatch(id)) {
      return null;
    }
    final platform = parts[2].toUpperCase();
    if (!RegExp(r'^[WAMID]$').hasMatch(platform)) {
      return null;
    }
    final name = parts.sublist(3).join('|').trim();
    if (name.isEmpty) {
      return null;
    }
    return AcousticBeaconPayload(
      ephemeralId: id.length >= 8 ? id.substring(0, 8) : id,
      platformCode: platform,
      displayName: name,
    );
  }
}

/// Real offline speaker/microphone beacon discovery service.
///
/// Security & privacy invariants:
/// - Scanning is passive (receive-only) by default so listening does not leak
///   device presence automatically.
/// - Announced beacons use a rotating ephemeral CSPRNG session ID rather than
///   the device's long-term X25519 identity key fingerprint.
/// - Unauthenticated beacons NEVER establish trust, `pairId` links, or crypto sessions.
class AcousticDiscoveryService extends ChangeNotifier {
  AcousticDiscoveryService({
    GgwaveCodec? codec,
    AudioIoService Function()? audioServiceFactory,
    this.localDeviceName = 'Nearby ChirpDrop',
    this.trustedPeersProvider,
    this.isExternalMicBusy,
    this.isExternalTxBusy,
    this.inputDeviceId,
    this.outputDeviceId,
    this.onHandshakeMessage,
    this.protocolId = GgwaveConfig.defaultProtocolId,
    this.volume = GgwaveConfig.defaultVolume,
    this.preSilenceSeconds = 0.25,
    this.postSilenceSeconds = 0.25,
    this.captureChunkFrames = 2048,
    String? initialEphemeralBeaconId,
  }) : _codec = codec ?? NativeGgwaveCodec(),
       _audioServiceFactory =
           audioServiceFactory ??
           (() => createPlatformAudioService(format: AudioFormat.ofdmDefault)),
       _ephemeralBeaconId =
           initialEphemeralBeaconId != null
               ? AcousticBeaconPayload.normalizeHexPrefix(
                 initialEphemeralBeaconId,
               )
               : AcousticBeaconPayload.generateEphemeralId();

  final GgwaveCodec _codec;
  final AudioIoService Function() _audioServiceFactory;
  final String localDeviceName;
  final List<PairedPeerRecord> Function()? trustedPeersProvider;
  final bool Function()? isExternalMicBusy;
  final bool Function()? isExternalTxBusy;

  String? inputDeviceId;
  String? outputDeviceId;
  void Function(String decodedMessage)? onHandshakeMessage;
  final int protocolId;
  final int volume;
  final double preSilenceSeconds;
  final double postSilenceSeconds;
  final int captureChunkFrames;

  String _ephemeralBeaconId;
  DiscoveryStatus _status = DiscoveryStatus.idle;
  String _statusMessage = 'Idle — scan passively for acoustic beacons.';
  String? _unavailableReason;
  bool _isBroadcasting = false;
  bool _disposed = false;

  final Map<String, DiscoveredDevice> _discoveredById =
      <String, DiscoveredDevice>{};

  AudioIoService? _rxAudio;
  AudioCaptureSession? _rxCapture;
  StreamSubscription<Float32List>? _rxSub;
  GgwaveReceiverSession? _rxCodec;
  AudioIoService? _txAudio;
  Future<void>? _activeCleanup;

  String get currentEphemeralBeaconId => _ephemeralBeaconId;
  DiscoveryStatus get status => _status;
  String get statusMessage => _statusMessage;
  String? get unavailableReason => _unavailableReason;
  bool get isScanning => _status == DiscoveryStatus.scanning;
  bool get isBroadcasting => _isBroadcasting;

  List<DiscoveredDevice> get discoveredDevices {
    final list = _discoveredById.values.toList(growable: false)
      ..sort((a, b) => b.lastSeenAt.compareTo(a.lastSeenAt));
    return List<DiscoveredDevice>.unmodifiable(list);
  }

  /// Rotates the local discovery session ID so repeated opt-in broadcasts
  /// cannot be linked to a static hardware or identity identifier.
  String rotateEphemeralBeaconId() {
    _ephemeralBeaconId = AcousticBeaconPayload.generateEphemeralId();
    return _ephemeralBeaconId;
  }

  /// Starts live acoustic discovery by opening microphone capture and listening
  /// for `CDB1|...` beacons.
  ///
  /// Passive (`broadcastSelfBeacon: false`) by default to preserve privacy unless
  /// the user explicitly opts into announcing presence.
  Future<bool> startScanning({bool broadcastSelfBeacon = false}) async {
    if (_disposed) return false;
    if (_status == DiscoveryStatus.scanning) {
      return true;
    }

    if (isExternalMicBusy?.call() ?? false) {
      _status = DiscoveryStatus.unavailable;
      _unavailableReason =
          'Microphone is currently in use by another audio listener.';
      _statusMessage = _unavailableReason!;
      _notifySafely();
      return false;
    }

    final audio = _audioServiceFactory();
    try {
      final hasPermission = await audio.hasMicrophonePermission();
      if (_disposed) {
        await audio.dispose();
        return false;
      }
      if (!hasPermission) {
        await audio.dispose();
        _status = DiscoveryStatus.unavailable;
        _unavailableReason =
            'Microphone access is denied or no microphone is available.';
        _statusMessage = _unavailableReason!;
        _notifySafely();
        return false;
      }

      final codecRx = _codec.createReceiver();
      final capture = await audio.startCapture(
        inputDeviceId: inputDeviceId,
        chunkFrames: captureChunkFrames,
      );
      if (_disposed) {
        await capture.stop();
        codecRx.close();
        await audio.dispose();
        return false;
      }

      _rxAudio = audio;
      _rxCapture = capture;
      _rxCodec = codecRx;
      _unavailableReason = null;
      _status = DiscoveryStatus.scanning;
      _statusMessage = 'Passively listening for unverified acoustic beacons...';

      _rxSub = capture.stream.listen(
        (samples) {
          if (_disposed || _rxCodec == null || _rxCodec!.isClosed) return;
          final decoded = _rxCodec!.feedFloat32(samples);
          for (final msg in decoded) {
            _handleDecodedText(msg);
          }
        },
        onError: (Object error) {
          if (_disposed) return;
          _unavailableReason = 'Discovery stream error: $error';
          _statusMessage = _unavailableReason!;
          unawaited(_stopScanningWithStatus(DiscoveryStatus.unavailable));
        },
      );
      _notifySafely();

      if (broadcastSelfBeacon && !(isExternalTxBusy?.call() ?? false)) {
        unawaited(broadcastBeaconOnce());
      }
      return true;
    } catch (error) {
      await audio.dispose();
      _status = DiscoveryStatus.unavailable;
      _unavailableReason = 'Acoustic discovery unavailable: $error';
      _statusMessage = _unavailableReason!;
      _notifySafely();
      return false;
    }
  }

  /// Explicitly broadcasts one unauthenticated ephemeral beacon (`CDB1|...`) so
  /// nearby devices can spot this device when opted in.
  Future<bool> broadcastBeaconOnce({bool rotateId = false}) async {
    if (_disposed || _isBroadcasting) return false;
    if (isExternalTxBusy?.call() ?? false) return false;

    if (rotateId) {
      rotateEphemeralBeaconId();
    }

    final payload = AcousticBeaconPayload(
      ephemeralId: _ephemeralBeaconId,
      platformCode: AcousticBeaconPayload.currentPlatformCode(),
      displayName: localDeviceName,
    ).encode();

    _isBroadcasting = true;
    _notifySafely();

    AudioIoService? audio;
    try {
      final raw = _codec.encodeText(
        payload,
        protocolId: protocolId,
        volume: volume,
      );
      final padded = _padWithSilence(raw);
      audio = _audioServiceFactory();
      _txAudio = audio;
      final res = await audio.play(padded, outputDeviceId: outputDeviceId);
      return res.samplesPlayed > 0;
    } catch (_) {
      return false;
    } finally {
      _txAudio = null;
      if (audio != null) {
        try {
          await audio.dispose();
        } catch (_) {}
      }
      _isBroadcasting = false;
      _notifySafely();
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

  /// Processes a decoded GGWave string, returning true if it represented a
  /// valid non-self peer beacon.
  @visibleForTesting
  bool ingestBeaconPayloadForTest(String payload, {DateTime? seenAt}) {
    return _handleDecodedText(payload, seenAt: seenAt);
  }

  bool _handleDecodedText(String rawText, {DateTime? seenAt}) {
    final trimmed = rawText.trim();
    if (trimmed.startsWith('CDH1|')) {
      onHandshakeMessage?.call(trimmed);
      return false;
    }
    final parsed = AcousticBeaconPayload.tryParse(rawText);
    if (parsed == null) return false;

    if (parsed.ephemeralId == _ephemeralBeaconId) {
      return false;
    }

    final existing = _discoveredById[parsed.ephemeralId];
    final timestamp = seenAt ?? DateTime.now();

    _discoveredById[parsed.ephemeralId] = DiscoveredDevice(
      deviceId: parsed.ephemeralId,
      displayName: parsed.displayName,
      platformLabel: parsed.platformLabel,
      fingerprintPrefix: parsed.ephemeralId,
      lastSeenAt: timestamp,
      matchesRememberedHint: false,
      signalCount: (existing?.signalCount ?? 0) + 1,
    );
    _statusMessage =
        'Detected ${_discoveredById.length} unverified nearby '
        'beacon${_discoveredById.length == 1 ? '' : 's'}';
    _notifySafely();
    return true;
  }

  void refreshTrustState() {
    // Discovery beacons intentionally never acquire verified trust state.
  }

  void clearDiscovered() {
    if (_discoveredById.isEmpty) return;
    _discoveredById.clear();
    if (_status == DiscoveryStatus.scanning) {
      _statusMessage = 'Passively listening for unverified acoustic beacons...';
    }
    _notifySafely();
  }

  Future<void> stopScanning() async {
    await _stopScanningWithStatus(DiscoveryStatus.idle);
  }

  Future<void> _stopScanningWithStatus(DiscoveryStatus nextStatus) async {
    if (_activeCleanup != null) {
      await _activeCleanup;
      return;
    }
    final completer = Completer<void>();
    _activeCleanup = completer.future;
    try {
      await _rxSub?.cancel();
      _rxSub = null;
      if (_rxCapture != null) {
        try {
          await _rxCapture!.stop();
        } catch (_) {}
        _rxCapture = null;
      }
      if (_rxCodec != null) {
        _rxCodec!.close();
        _rxCodec = null;
      }
      if (_rxAudio != null) {
        try {
          await _rxAudio!.dispose();
        } catch (_) {}
        _rxAudio = null;
      }
      _status = nextStatus;
      if (nextStatus == DiscoveryStatus.idle) {
        _unavailableReason = null;
        _statusMessage =
            _discoveredById.isEmpty
                ? 'Idle — tap Scan to listen passively.'
                : 'Scan complete — ${_discoveredById.length} unverified beacon'
                    '${_discoveredById.length == 1 ? '' : 's'} heard.';
      }
      _notifySafely();
    } finally {
      _activeCleanup = null;
      completer.complete();
    }
  }

  void _notifySafely() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_stopScanningWithStatus(DiscoveryStatus.idle));
    final tx = _txAudio;
    _txAudio = null;
    if (tx != null) {
      unawaited(tx.dispose());
    }
    super.dispose();
  }
}
