import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/discovery/acoustic_discovery_service.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/modem/packet_framing.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/chat/trust_confirmation_dialog.dart';
import 'package:chirpdrop/widgets/contacts_devices_workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Deterministic lightweight GGWave carrier framing UTF-8 strings directly inside
/// float32 buffers for fast, repeatable protocol-logic tests.
class _PacketGgwaveCodec implements GgwaveCodec {
  static const double _magic0 = 0.77125;
  static const double _magic1 = -0.6625;

  @override
  Float32List encodeText(
    String text, {
    int protocolId = GgwaveConfig.defaultProtocolId,
    int volume = GgwaveConfig.defaultVolume,
  }) {
    final bytes = utf8.encode(text);
    if (bytes.isEmpty || bytes.length > GgwaveConfig.maxTextBytes) {
      throw GgwavePayloadTooLargeException(
        'Length ${bytes.length} outside 1..${GgwaveConfig.maxTextBytes}',
      );
    }
    final out = Float32List(3 + bytes.length);
    out[0] = _magic0;
    out[1] = _magic1;
    out[2] = bytes.length.toDouble();
    for (int i = 0; i < bytes.length; i++) {
      out[3 + i] = bytes[i].toDouble();
    }
    return out;
  }

  @override
  GgwaveReceiverSession createReceiver() => _PacketGgwaveReceiver();
}

class _PacketGgwaveReceiver implements GgwaveReceiverSession {
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  void close() {
    _closed = true;
  }

  @override
  String? decodePcmBytes(Uint8List pcmBytes) => null;

  @override
  List<String> feedFloat32(Float32List samples) {
    if (_closed) return const <String>[];
    final out = <String>[];
    for (int i = 0; i + 2 < samples.length; i++) {
      if ((samples[i] - _PacketGgwaveCodec._magic0).abs() < 1e-4 &&
          (samples[i + 1] - _PacketGgwaveCodec._magic1).abs() < 1e-4) {
        final len = samples[i + 2].round();
        if (len > 0 && i + 3 + len <= samples.length) {
          final bytes = List<int>.generate(
            len,
            (j) => samples[i + 3 + j].round().clamp(0, 255),
          );
          out.add(utf8.decode(bytes));
          i += 2 + len;
        }
      }
    }
    return out;
  }
}

class _CaptureHandle implements AudioCaptureSession {
  _CaptureHandle(this.onStop);

  final Future<void> Function() onStop;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  void push(Float32List samples) {
    if (!_closed && !_controller.isClosed) {
      _controller.add(samples);
    }
  }

  void pushError(Object err) {
    if (!_closed && !_controller.isClosed) {
      _controller.addError(err);
    }
  }

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  AudioDeviceInfo? get device => null;

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    await onStop();
    await _controller.close();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

class _AcousticPairingBus {
  final List<_CaptureHandle> _aCaps = <_CaptureHandle>[];
  final List<_CaptureHandle> _bCaps = <_CaptureHandle>[];
  int aTxCount = 0;
  int bTxCount = 0;
  bool failAllPlay = false;

  Float32List? Function(Float32List samples, int txIndex)? transformAToB;
  Float32List? Function(Float32List samples, int txIndex)? transformBToA;

  AudioIoService createEndpoint({required bool isA}) =>
      _BusAudioService(bus: this, isA: isA);

  Future<void> send({required bool fromA, required Float32List samples}) async {
    if (failAllPlay) {
      throw const AudioDeviceException('Simulated speaker failure');
    }
    final idx = fromA ? aTxCount++ : bTxCount++;
    final fn = fromA ? transformAToB : transformBToA;
    final out = fn != null ? fn(samples, idx) : samples;
    if (out == null) return;
    final targets = List<_CaptureHandle>.from(fromA ? _bCaps : _aCaps);
    await Future<void>.delayed(Duration.zero);
    for (final cap in targets) {
      cap.push(out);
    }
  }
}

class _BusAudioService implements AudioIoService {
  _BusAudioService({required this.bus, required this.isA});

  final _AcousticPairingBus bus;
  final bool isA;
  bool _capturing = false;
  bool _playing = false;
  bool _disposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => _capturing;

  @override
  bool get isPlaying => _playing;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) => throw UnimplementedError();

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    _capturing = true;
    late final _CaptureHandle handle;
    handle = _CaptureHandle(() async {
      _capturing = false;
      (isA ? bus._aCaps : bus._bCaps).remove(handle);
    });
    (isA ? bus._aCaps : bus._bCaps).add(handle);
    return handle;
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    _playing = true;
    try {
      await bus.send(fromA: isA, samples: samples);
      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: const Duration(milliseconds: 50),
      );
    } finally {
      _playing = false;
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
  }
}

void main() {
  group('Batch 1: Automatic Secure Connection Engine', () {
    test(
      'completes automatic X25519 handshake, derives identical HKDF session keys, and activates ONLY after trust confirmation (ChaCha20 & AES-256-GCM)',
      () async {
        for (final suite in ChirpCipherSuite.values) {
          final bus = _AcousticPairingBus();
          final codec = _PacketGgwaveCodec();
          final winMgr = OfflinePairingManager(
            storage: MemorySecureKeyStorage(),
            localDeviceName: 'Windows Lab PC',
          );
          final droidMgr = OfflinePairingManager(
            storage: MemorySecureKeyStorage(),
            localDeviceName: 'Pixel Phone',
          );

          final winDiscovery = AcousticDiscoveryService(
            codec: codec,
            audioServiceFactory: () => bus.createEndpoint(isA: true),
            localDeviceName: 'Windows Lab PC',
            initialEphemeralBeaconId: 'AAAA1111',
            preSilenceSeconds: 0.0,
            postSilenceSeconds: 0.0,
          );
          final droidDiscovery = AcousticDiscoveryService(
            codec: codec,
            audioServiceFactory: () => bus.createEndpoint(isA: false),
            localDeviceName: 'Pixel Phone',
            initialEphemeralBeaconId: 'BBBB2222',
            preSilenceSeconds: 0.0,
            postSilenceSeconds: 0.0,
          );

          final winPairing = AutomaticPairingCoordinator(
            pairingManager: winMgr,
            codec: codec,
            audioServiceFactory: () => bus.createEndpoint(isA: true),
            localEphemeralIdProvider: () => winDiscovery.currentEphemeralBeaconId,
            localPlatformCode: 'W',
            isExternalMicBusy: () => winDiscovery.isScanning,
            preSilenceSeconds: 0.0,
            postSilenceSeconds: 0.0,
            handshakeTimeout: const Duration(seconds: 2),
          );
          final droidPairing = AutomaticPairingCoordinator(
            pairingManager: droidMgr,
            codec: codec,
            audioServiceFactory: () => bus.createEndpoint(isA: false),
            localEphemeralIdProvider:
                () => droidDiscovery.currentEphemeralBeaconId,
            localPlatformCode: 'A',
            isExternalMicBusy: () => droidDiscovery.isScanning,
            preSilenceSeconds: 0.0,
            postSilenceSeconds: 0.0,
            handshakeTimeout: const Duration(seconds: 2),
          );

          winDiscovery.onHandshakeMessage =
              (msg) => unawaited(winPairing.ingestAcousticMessage(msg));
          droidDiscovery.onHandshakeMessage =
              (msg) => unawaited(droidPairing.ingestAcousticMessage(msg));

          await winDiscovery.startScanning(broadcastSelfBeacon: false);
          await droidDiscovery.startScanning(broadcastSelfBeacon: true);
          for (int i = 0;
              i < 30 && winDiscovery.discoveredDevices.isEmpty;
              i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(winDiscovery.discoveredDevices.length, 1);
          final discoveredAndroid = winDiscovery.discoveredDevices.single;
          expect(discoveredAndroid.isTrusted, isFalse);

          // Initiator taps CONNECT -> automatic handshake runs over audio.
          final connectFuture = winPairing.connectToDevice(
            discoveredAndroid,
            cipherSuite: suite,
          );
          for (int i = 0;
              i < 40 &&
                  (winPairing.phase !=
                          AutomaticPairingPhase.awaitingTrustConfirmation ||
                      droidPairing.phase !=
                          AutomaticPairingPhase.awaitingTrustConfirmation);
              i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }

          expect(
            winPairing.phase,
            AutomaticPairingPhase.awaitingTrustConfirmation,
          );
          expect(
            droidPairing.phase,
            AutomaticPairingPhase.awaitingTrustConfirmation,
          );

          final winPending = winPairing.pendingConfirmation!;
          final droidPending = droidPairing.pendingConfirmation!;
          expect(winPending.sasCode, equals(droidPending.sasCode));
          expect(winPending.peerPlatform, 'Android');
          expect(droidPending.peerPlatform, 'Windows');
          expect(winPending.peer.cipherSuite, suite);

          // CRITICAL INVARIANT: Session MUST NOT activate before trust confirmation!
          expect(winMgr.trustedPeers, isEmpty);
          expect(droidMgr.trustedPeers, isEmpty);
          expect(winPairing.activeSession, isNull);
          expect(droidPairing.activeSession, isNull);
          await expectLater(
            () => winMgr.openVerifiedSession(winPending.peer.pairId),
            throwsA(isA<PairingVerificationException>()),
          );

          // Both users confirm trust.
          final winSession = await connectFuture.timeout(
            const Duration(seconds: 2),
            onTimeout: () async {
              return await winPairing.confirmConnection(
                expectedSasCode: winPending.sasCode,
              );
            },
          );
          // Notice connectFuture completes when confirmConnection() is invoked!
          expect(winSession, isNotNull);
          final droidSession = await droidPairing.confirmConnection(
            expectedSasCode: droidPending.sasCode,
          );
          expect(droidSession, isNotNull);

          expect(winPairing.phase, AutomaticPairingPhase.connected);
          expect(droidPairing.phase, AutomaticPairingPhase.connected);
          expect(winMgr.trustedPeers.single.isVerified, isTrue);
          expect(droidMgr.trustedPeers.single.isVerified, isTrue);

          // Directional keys match symmetrically across encrypted ChirpText messages!
          expect(
            winSession!.record.localDirection,
            isNot(droidSession!.record.localDirection),
          );
          final cipherWire = await winSession.sealGgwaveText(
            'Encrypted over ${suite.displayName}',
          );
          expect(
            await droidSession.openGgwaveText(cipherWire),
            'Encrypted over ${suite.displayName}',
          );

          await winDiscovery.stopScanning();
          await droidDiscovery.stopScanning();
          winPairing.dispose();
          droidPairing.dispose();
          winDiscovery.dispose();
          droidDiscovery.dispose();
        }
      },
    );

    test(
      'rejects invalid, all-zero, self, and low-order X25519 public keys cleanly',
      () async {
        // Codec level: all-zero key & truncated key
        final zeroPub = Uint8List(32);
        final validNonce = Uint8List(16)..fillRange(0, 16, 7);
        expect(
          () => AcousticHandshakeCodec.encode(
            AcousticHandshakeMessage(
              type: AcousticHandshakeMessageType.offer,
              sessionId: '11223344',
              senderEphemeralId: 'AAAA1111',
              targetEphemeralId: 'BBBB2222',
              cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
              platformCode: 'W',
              publicKey: Uint8List(16), // bad length
              nonce: validNonce,
              deviceName: 'Bad',
            ),
          ),
          throwsA(isA<PairingVerificationException>()),
        );

        final badZeroWire = () {
          final pubB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(zeroPub);
          final nB64 = ChirpCryptoUtils.encodeBase64UrlNoPad(validNonce);
          final crcInput = 'CDH1|O|11223344|AAAA1111|BBBB2222|1W|$pubB64|$nB64|BadZero';
          final crcVal = computeCrc32(utf8.encode(crcInput));
          final crcBytes = Uint8List(4);
          ByteData.sublistView(crcBytes).setUint32(0, crcVal, Endian.big);
          final crcField = ChirpCryptoUtils.encodeBase64UrlNoPad(crcBytes);
          return 'CDH1|O|11223344|AAAA1111|BBBB2222|1W|$pubB64|$nB64|$crcField|BadZero';
        }();
        expect(
          () => AcousticHandshakeCodec.tryParseOrThrow(badZeroWire),
          throwsA(
            isA<PairingVerificationException>().having(
              (e) => e.message,
              'message',
              contains('all-zero'),
            ),
          ),
        );

        // Low-order Curve25519 point (1, 0, 0, ...) -> all-zero shared secret!
        final lowOrder = Uint8List(32)..[0] = 1;
        final bobMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Bob',
        );
        await bobMgr.initialize();
        final bobPairing = AutomaticPairingCoordinator(
          pairingManager: bobMgr,
          codec: _PacketGgwaveCodec(),
          localEphemeralIdProvider: () => 'BBBB2222',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );

        final lowOrderOffer = AcousticHandshakeCodec.encode(
          AcousticHandshakeMessage(
            type: AcousticHandshakeMessageType.offer,
            sessionId: '11223344',
            senderEphemeralId: 'AAAA1111',
            targetEphemeralId: 'BBBB2222',
            cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
            platformCode: 'W',
            publicKey: lowOrder,
            nonce: validNonce,
            deviceName: 'LowOrder',
          ),
        );
        await bobPairing.ingestAcousticMessage(lowOrderOffer);
        expect(bobPairing.phase, AutomaticPairingPhase.failed);
        expect(bobPairing.lastErrorMessage, contains('Rejected'));
        expect(bobMgr.pairedPeers, isEmpty);

        // Self public key masquerading under another ephemeral ID
        final selfKeyOffer = AcousticHandshakeCodec.encode(
          AcousticHandshakeMessage(
            type: AcousticHandshakeMessageType.offer,
            sessionId: '55667788',
            senderEphemeralId: 'CCCC3333',
            targetEphemeralId: 'BBBB2222',
            cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
            platformCode: 'W',
            publicKey: bobMgr.localPublicKey,
            nonce: validNonce,
            deviceName: 'Clone',
          ),
        );
        await bobPairing.ingestAcousticMessage(selfKeyOffer);
        expect(bobPairing.phase, AutomaticPairingPhase.failed);
        expect(bobMgr.pairedPeers, isEmpty);
        bobPairing.dispose();
      },
    );

    test(
      'rejects mismatched handshake transcripts and corrupted frames without trusting',
      () async {
        final bus = _AcousticPairingBus();
        final codec = _PacketGgwaveCodec();
        final aliceMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Alice',
        );
        final bobMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Bob',
        );

        // Tamper the Response transcript MAC on air!
        bus.transformBToA = (samples, txIdx) {
          final decoded = codec.createReceiver().feedFloat32(samples);
          if (decoded.isEmpty) return samples;
          final parsed = AcousticHandshakeCodec.tryParseOrThrow(decoded.first);
          if (parsed == null ||
              parsed.type != AcousticHandshakeMessageType.response) {
            return samples;
          }
          final badMac = Uint8List.fromList(parsed.transcriptMac!)..[0] ^= 0xFF;
          final forged = AcousticHandshakeCodec.encode(
            AcousticHandshakeMessage(
              type: AcousticHandshakeMessageType.response,
              sessionId: parsed.sessionId,
              senderEphemeralId: parsed.senderEphemeralId,
              targetEphemeralId: parsed.targetEphemeralId,
              cipherSuite: parsed.cipherSuite,
              platformCode: parsed.platformCode,
              publicKey: parsed.publicKey,
              nonce: parsed.nonce,
              transcriptMac: badMac,
              deviceName: parsed.deviceName,
            ),
          );
          return codec.encodeText(forged);
        };

        final alice = AutomaticPairingCoordinator(
          pairingManager: aliceMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'AAAA1111',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
          handshakeTimeout: const Duration(seconds: 2),
        );
        final bob = AutomaticPairingCoordinator(
          pairingManager: bobMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          localEphemeralIdProvider: () => 'BBBB2222',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
          handshakeTimeout: const Duration(seconds: 2),
        );

        await bob.startListening();
        final target = DiscoveredDevice(
          deviceId: 'BBBB2222',
          displayName: 'Bob',
          platformLabel: 'Android',
          fingerprintPrefix: 'BBBB2222',
          lastSeenAt: DateTime.now(),
        );

        final session = await alice.connectToDevice(target);
        expect(session, isNull);
        expect(alice.phase, AutomaticPairingPhase.failed);
        expect(alice.lastErrorMessage, contains('Mismatched handshake transcript'));
        expect(aliceMgr.trustedPeers, isEmpty);
        expect(aliceMgr.pairedPeers, isEmpty);

        await bob.stopListening();
        alice.dispose();
        bob.dispose();
      },
    );

    test(
      'rejects SAS verification failure and wipes untrusted peer state cleanly',
      () async {
        final bus = _AcousticPairingBus();
        final codec = _PacketGgwaveCodec();
        final aliceMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Alice',
        );
        final bobMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Bob',
        );
        final alice = AutomaticPairingCoordinator(
          pairingManager: aliceMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'AAAA1111',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        final bob = AutomaticPairingCoordinator(
          pairingManager: bobMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          localEphemeralIdProvider: () => 'BBBB2222',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );

        await bob.startListening();
        final connectFut = alice.connectToDevice(
          DiscoveredDevice(
            deviceId: 'BBBB2222',
            displayName: 'Bob',
            platformLabel: 'Android',
            fingerprintPrefix: 'BBBB2222',
            lastSeenAt: DateTime.now(),
          ),
        );

        for (int i = 0;
            i < 30 &&
                alice.phase != AutomaticPairingPhase.awaitingTrustConfirmation;
            i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(alice.phase, AutomaticPairingPhase.awaitingTrustConfirmation);

        final wrongSas = alice.pendingConfirmation!.sasCode == '000000'
            ? '111111'
            : '000000';
        await expectLater(
          () => alice.confirmConnection(expectedSasCode: wrongSas),
          throwsA(isA<PairingVerificationException>()),
        );
        expect(await connectFut, isNull);
        expect(alice.phase, AutomaticPairingPhase.failed);
        expect(aliceMgr.trustedPeers, isEmpty);
        expect(aliceMgr.pairedPeers, isEmpty);

        await bob.stopListening();
        alice.dispose();
        bob.dispose();
      },
    );

    test(
      'handles handshake timeout cleanly when no peer responds',
      () async {
        final bus = _AcousticPairingBus();
        final aliceMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Alice',
        );
        final alice = AutomaticPairingCoordinator(
          pairingManager: aliceMgr,
          codec: _PacketGgwaveCodec(),
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'AAAA1111',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
          handshakeTimeout: const Duration(milliseconds: 120),
          offerRetryInterval: const Duration(milliseconds: 50),
        );

        final session = await alice.connectToDevice(
          DiscoveredDevice(
            deviceId: 'DEAD9999',
            displayName: 'Ghost Device',
            platformLabel: 'Android',
            fingerprintPrefix: 'DEAD9999',
            lastSeenAt: DateTime.now(),
          ),
        );
        expect(session, isNull);
        expect(alice.phase, AutomaticPairingPhase.timedOut);
        expect(alice.isListening, isFalse);
        expect(alice.activeSession, isNull);
        expect(aliceMgr.pairedPeers, isEmpty);
        alice.dispose();
      },
    );

    test(
      'handles duplicate Offer and duplicate Response frames idempotently',
      () async {
        final bus = _AcousticPairingBus();
        final codec = _PacketGgwaveCodec();
        final aliceMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Alice',
        );
        final bobMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Bob',
        );

        // Drop the first Response from Bob so Alice retries Offer (testing duplicate Offer on Bob),
        // AND let Bob's 2nd Response deliver twice to Alice (testing duplicate Response on Alice).
        bool droppedFirstResp = false;
        bus.transformBToA = (samples, txIdx) {
          if (!droppedFirstResp) {
            droppedFirstResp = true;
            return null;
          }
          return samples;
        };

        final alice = AutomaticPairingCoordinator(
          pairingManager: aliceMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'AAAA1111',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
          handshakeTimeout: const Duration(seconds: 2),
          offerRetryInterval: const Duration(milliseconds: 80),
        );
        final bob = AutomaticPairingCoordinator(
          pairingManager: bobMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          localEphemeralIdProvider: () => 'BBBB2222',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
          handshakeTimeout: const Duration(seconds: 2),
        );

        await bob.startListening();
        final connectFut = alice.connectToDevice(
          DiscoveredDevice(
            deviceId: 'BBBB2222',
            displayName: 'Bob',
            platformLabel: 'Android',
            fingerprintPrefix: 'BBBB2222',
            lastSeenAt: DateTime.now(),
          ),
        );

        for (int i = 0;
            i < 60 &&
                alice.phase != AutomaticPairingPhase.awaitingTrustConfirmation;
            i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(alice.phase, AutomaticPairingPhase.awaitingTrustConfirmation);
        expect(bob.phase, AutomaticPairingPhase.awaitingTrustConfirmation);
        final sasBefore = alice.pendingConfirmation!.sasCode;
        expect(sasBefore, bob.pendingConfirmation!.sasCode);

        // Inject duplicate Response directly into Alice while awaiting confirmation -> no state reset!
        await alice.ingestAcousticMessage(
          AcousticHandshakeCodec.encode(
            AcousticHandshakeMessage(
              type: AcousticHandshakeMessageType.response,
              sessionId: alice.pendingConfirmation!.sessionId,
              senderEphemeralId: 'BBBB2222',
              targetEphemeralId: 'AAAA1111',
              cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
              platformCode: 'A',
              publicKey: bobMgr.localPublicKey,
              nonce: Uint8List(16),
              transcriptMac: Uint8List(8),
              deviceName: 'Bob',
            ),
          ),
        );
        expect(alice.phase, AutomaticPairingPhase.awaitingTrustConfirmation);
        expect(alice.pendingConfirmation!.sasCode, sasBefore);

        final confirmedSession = await alice.confirmConnection();
        expect(await connectFut, same(confirmedSession));
        expect(confirmedSession!.record.isVerified, isTrue);

        await bob.stopListening();
        alice.dispose();
        bob.dispose();
      },
    );

    test(
      'handles interrupted/cancelled handshakes safely and preserves any previously verified peer record',
      () async {
        final bus = _AcousticPairingBus();
        final codec = _PacketGgwaveCodec();
        final aliceMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Alice',
        );
        final bobMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Bob',
        );

        // Pre-pair Bob & Alice once so Alice has an existing verified record for Bob!
        final priorOffer = await aliceMgr.createPairingOffer();
        final priorAcc = await bobMgr.acceptPairingOffer(priorOffer);
        final priorDone = await aliceMgr.completePairingWithResponse(
          localOffer: priorOffer,
          remoteResponse: priorAcc.responseBundle,
        );
        await aliceMgr.confirmPeerTrust(priorDone.peer.pairId);
        await bobMgr.confirmPeerTrust(priorAcc.peer.pairId);
        expect(aliceMgr.trustedPeers.single.isVerified, isTrue);

        final alice = AutomaticPairingCoordinator(
          pairingManager: aliceMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'AAAA1111',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
          handshakeTimeout: const Duration(seconds: 2),
        );
        final bob = AutomaticPairingCoordinator(
          pairingManager: bobMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          localEphemeralIdProvider: () => 'BBBB2222',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
          handshakeTimeout: const Duration(seconds: 2),
        );

        await bob.startListening();
        final connectFut = alice.connectToDevice(
          DiscoveredDevice(
            deviceId: 'BBBB2222',
            displayName: 'Bob',
            platformLabel: 'Android',
            fingerprintPrefix: 'BBBB2222',
            lastSeenAt: DateTime.now(),
          ),
        );

        for (int i = 0;
            i < 30 &&
                alice.phase != AutomaticPairingPhase.awaitingTrustConfirmation;
            i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(alice.phase, AutomaticPairingPhase.awaitingTrustConfirmation);

        // User taps Cancel before trusting!
        await alice.cancelPairing();
        expect(await connectFut, isNull);
        expect(alice.phase, AutomaticPairingPhase.cancelled);
        expect(alice.isListening, isFalse);
        // Existing prior trusted peer record was preserved, not wiped or left unverified!
        expect(aliceMgr.trustedPeers.single.isVerified, isTrue);
        expect(
          aliceMgr.trustedPeers.single.rootKey,
          equals(priorDone.peer.rootKey),
        );

        // Also test audio stream interruption during initiation
        final failBus = _AcousticPairingBus()..failAllPlay = true;
        final aliceErr = AutomaticPairingCoordinator(
          pairingManager: OfflinePairingManager(storage: MemorySecureKeyStorage()),
          codec: codec,
          audioServiceFactory: () => failBus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'AAAA1111',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        final errSession = await aliceErr.connectToDevice(
          DiscoveredDevice(
            deviceId: 'BBBB2222',
            displayName: 'Bob',
            platformLabel: 'Android',
            fingerprintPrefix: 'BBBB2222',
            lastSeenAt: DateTime.now(),
          ),
        );
        expect(errSession, isNull);
        expect(aliceErr.phase, AutomaticPairingPhase.failed);
        expect(aliceErr.isListening, isFalse);

        await bob.stopListening();
        aliceErr.dispose();
        alice.dispose();
        bob.dispose();
      },
    );

    testWidgets(
      'ContactsDevicesWorkspace Connect button + First-Time Trust Confirmation dialog hides raw keys and trusts only after Confirm Connection',
      (tester) async {
        final bus = _AcousticPairingBus();
        final codec = _PacketGgwaveCodec();
        final winMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Windows Presenter',
        );
        final phoneMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Demo Android',
        );

        final winDiscovery = AcousticDiscoveryService(
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localDeviceName: 'Windows Presenter',
          initialEphemeralBeaconId: 'AAAA1111',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        final winPairing = AutomaticPairingCoordinator(
          pairingManager: winMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'AAAA1111',
          localPlatformCode: 'W',
          isExternalMicBusy: () => winDiscovery.isScanning,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        final phonePairing = AutomaticPairingCoordinator(
          pairingManager: phoneMgr,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          localEphemeralIdProvider: () => 'BBBB2222',
          localPlatformCode: 'A',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );
        winDiscovery.onHandshakeMessage =
            (msg) => unawaited(winPairing.ingestAcousticMessage(msg));

        await tester.runAsync(() async {
          await winDiscovery.startScanning();
          await phonePairing.startListening();
          winDiscovery.ingestBeaconPayloadForTest('CDB1|BBBB2222|A|Demo Android');
        });

        PeerSecuritySession? activatedSession;
        bool dialogShown = false;

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  return ContactsDevicesWorkspace(
                    discoveryService: winDiscovery,
                    trustedPeers: winMgr.trustedPeers,
                    pendingPeers: winMgr.pendingUnverifiedPeers,
                    searchQuery: '',
                    onToggleScanning: () {},
                    onBroadcastPing: () {},
                    onOpenPairDialog: () {},
                    onOpenPeerChat: (_) {},
                    onUnpairPeer: (_) {},
                    pairingCoordinator: winPairing,
                    onConnectDevice: (device) {
                      unawaited(() async {
                        final session = await winPairing.connectToDevice(device);
                        activatedSession = session;
                        setState(() {});
                      }());
                    },
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('connect_discovered_BBBB2222')),
          findsOneWidget,
        );
        expect(find.text('Connect'), findsOneWidget);

        await tester.runAsync(() async {
          await tester.tap(
            find.byKey(const ValueKey('connect_discovered_BBBB2222')),
          );
          for (int i = 0;
              i < 30 &&
                  winPairing.phase !=
                      AutomaticPairingPhase.awaitingTrustConfirmation;
              i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          winPairing.phase,
          AutomaticPairingPhase.awaitingTrustConfirmation,
        );
        expect(winMgr.trustedPeers, isEmpty);
        expect(activatedSession, isNull);

        // Present the simplified First-Time Trust Confirmation dialog.
        final pending = winPairing.pendingConfirmation!;
        unawaited(() async {
          if (dialogShown) return;
          dialogShown = true;
          final ctx = tester.element(find.byType(ContactsDevicesWorkspace));
          final ok = await showTrustConfirmationDialog(ctx, confirmation: pending);
          if (ok == true) {
            await winPairing.confirmConnection();
          }
        }());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(
          find.byKey(const ValueKey('trust_confirmation_dialog')),
          findsOneWidget,
        );
        expect(find.text('Demo Android'), findsWidgets);
        expect(find.text('Platform: Android'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('trust_confirmation_sas_code')),
          findsOneWidget,
        );
        expect(find.text('Confirm Connection'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('trust_cancel_connection_button')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('trust_confirmation_dialog')),
            matching: find.text('Cancel'),
          ),
          findsOneWidget,
        );
        // Must NOT expose raw CDP2 pairing offer/response strings!
        expect(find.textContaining('CDP2:'), findsNothing);

        await tester.tap(
          find.byKey(const ValueKey('trust_confirm_connection_button')),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();

        expect(winPairing.phase, AutomaticPairingPhase.connected);
        expect(activatedSession, isNotNull);
        expect(winMgr.trustedPeers.single.isVerified, isTrue);

        await tester.runAsync(() async {
          await winDiscovery.stopScanning();
          await phonePairing.stopListening();
        });
        await tester.pumpWidget(const SizedBox.shrink());
        winPairing.dispose();
        phonePairing.dispose();
        winDiscovery.dispose();
      },
    );

    test(
      'encodes and decodes CDH1 automatic handshake frames through real NativeGgwaveCodec acoustic modulation',
      () async {
        final realCodec = NativeGgwaveCodec();
        final bus = _AcousticPairingBus();
        final winMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'WinHost',
        );
        final androidMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'PixelDemo',
        );

        final win = AutomaticPairingCoordinator(
          pairingManager: winMgr,
          codec: realCodec,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'AAAA1111',
          localPlatformCode: 'W',
          handshakeTimeout: const Duration(seconds: 10),
          offerRetryInterval: const Duration(seconds: 6),
        );
        final android = AutomaticPairingCoordinator(
          pairingManager: androidMgr,
          codec: realCodec,
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          localEphemeralIdProvider: () => 'BBBB2222',
          localPlatformCode: 'A',
          handshakeTimeout: const Duration(seconds: 10),
        );

        await android.startListening();
        final connectFut = win.connectToDevice(
          DiscoveredDevice(
            deviceId: 'BBBB2222',
            displayName: 'PixelDemo',
            platformLabel: 'Android',
            fingerprintPrefix: 'BBBB2222',
            lastSeenAt: DateTime.now(),
          ),
        );

        for (int i = 0;
            i < 120 &&
                (win.phase != AutomaticPairingPhase.awaitingTrustConfirmation ||
                    android.phase !=
                        AutomaticPairingPhase.awaitingTrustConfirmation);
            i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        expect(win.phase, AutomaticPairingPhase.awaitingTrustConfirmation);
        expect(android.phase, AutomaticPairingPhase.awaitingTrustConfirmation);
        expect(
          win.pendingConfirmation!.sasCode,
          android.pendingConfirmation!.sasCode,
        );

        final winSess = await win.confirmConnection();
        final androidSess = await android.confirmConnection();
        expect(await connectFut, same(winSess));
        expect(winSess, isNotNull);
        expect(androidSess, isNotNull);

        await android.stopListening();
        win.dispose();
        android.dispose();
      },
    );

    test(
      'post-TX retry scheduling avoids half-duplex Offer/Response collision and asymmetric timeout',
      () async {
        final probeMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Probe',
        );
        final defaultCoord = AutomaticPairingCoordinator(
          pairingManager: probeMgr,
        );
        expect(
          defaultCoord.handshakeTimeout,
          greaterThanOrEqualTo(const Duration(seconds: 40)),
        );
        expect(
          defaultCoord.offerRetryInterval,
          greaterThanOrEqualTo(const Duration(seconds: 12)),
        );
        expect(
          defaultCoord.responderDelay,
          greaterThanOrEqualTo(const Duration(milliseconds: 300)),
        );
        defaultCoord.dispose();

        // Simulate realistic timed half-duplex acoustic playback:
        // If Initiator starts a retry playback while Responder's CDH1|R is in the air,
        // the self-playback collides and destroys CDH1|R (reproducing asymmetric SAS).
        final bus = _AcousticPairingBus();
        bool responderInFlight = false;
        bool responseCollided = false;
        int responderDelivered = 0;

        AudioIoService wrapTimed({required bool isA, required Duration txDur}) {
          final inner = bus.createEndpoint(isA: isA);
          return _TimedCollisionAudioService(
            inner: inner,
            txDuration: txDur,
            onPlayStart: () {
              if (isA && responderInFlight) {
                responseCollided = true;
              }
              if (!isA) {
                responderInFlight = true;
              }
            },
            onPlayEnd: () {
              if (!isA) {
                responderInFlight = false;
              }
            },
          );
        }

        // Responder delivers Response only if no Initiator retry collided during its air time.
        bus.transformBToA = (samples, idx) {
          if (responseCollided) return null;
          responderDelivered++;
          return samples;
        };

        final winMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'WinLaptop',
        );
        final androidMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'AndroidPhone',
        );

        final win = AutomaticPairingCoordinator(
          pairingManager: winMgr,
          codec: _PacketGgwaveCodec(),
          audioServiceFactory: () => wrapTimed(
            isA: true,
            txDur: const Duration(milliseconds: 220),
          ),
          localEphemeralIdProvider: () => 'WIN10001',
          localPlatformCode: 'W',
          // Wait 450 ms AFTER CDH1|O TX finishes before retrying, giving Response (250 ms)
          // time to arrive cleanly without collision.
          handshakeTimeout: const Duration(seconds: 3),
          offerRetryInterval: const Duration(milliseconds: 450),
          responderDelay: const Duration(milliseconds: 40),
        );
        final android = AutomaticPairingCoordinator(
          pairingManager: androidMgr,
          codec: _PacketGgwaveCodec(),
          audioServiceFactory: () => wrapTimed(
            isA: false,
            txDur: const Duration(milliseconds: 250),
          ),
          localEphemeralIdProvider: () => 'AND20002',
          localPlatformCode: 'A',
          handshakeTimeout: const Duration(seconds: 3),
          responderDelay: const Duration(milliseconds: 40),
        );

        await android.startListening();
        final connectFut = win.connectToDevice(
          DiscoveredDevice(
            deviceId: 'AND20002',
            displayName: 'AndroidPhone',
            platformLabel: 'Android',
            fingerprintPrefix: 'AND20002',
            lastSeenAt: DateTime.now(),
          ),
        );

        for (int i = 0; i < 60; i++) {
          if (win.phase == AutomaticPairingPhase.awaitingTrustConfirmation &&
              android.phase ==
                  AutomaticPairingPhase.awaitingTrustConfirmation) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }

        expect(responseCollided, isFalse);
        expect(responderDelivered, 1);
        expect(win.phase, AutomaticPairingPhase.awaitingTrustConfirmation);
        expect(android.phase, AutomaticPairingPhase.awaitingTrustConfirmation);
        expect(
          win.pendingConfirmation!.sasCode,
          android.pendingConfirmation!.sasCode,
        );

        final winSess = await win.confirmConnection();
        final androidSess = await android.confirmConnection();
        expect(await connectFut, same(winSess));
        expect(winSess, isNotNull);
        expect(androidSess, isNotNull);

        await android.stopListening();
        win.dispose();
        android.dispose();
      },
    );

    test(
      'initiator ignores own CDH1|O self-echo and decodes Android CDH1|R through real NativeGgwaveCodec + discovery forwarding',
      () async {
        final realCodec = NativeGgwaveCodec();
        final bus = _AcousticPairingBus();

        final winMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'WinLaptop',
        );
        final androidMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'PixelPhone',
        );

        late final AutomaticPairingCoordinator winPairing;
        final winDiscovery = AcousticDiscoveryService(
          localDeviceName: 'WinLaptop',
          codec: realCodec,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          initialEphemeralBeaconId: 'WIN10001',
          onHandshakeMessage: (msg) =>
              unawaited(winPairing.ingestAcousticMessage(msg)),
        );
        winPairing = AutomaticPairingCoordinator(
          pairingManager: winMgr,
          codec: realCodec,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'WIN10001',
          localPlatformCode: 'W',
          isExternalMicBusy: () => winDiscovery.isScanning,
          isExternalTxBusy: () => winDiscovery.isBroadcasting,
          handshakeTimeout: const Duration(seconds: 12),
          offerRetryInterval: const Duration(seconds: 10),
        );

        final androidPairing = AutomaticPairingCoordinator(
          pairingManager: androidMgr,
          codec: realCodec,
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          localEphemeralIdProvider: () => 'AND20002',
          localPlatformCode: 'A',
          handshakeTimeout: const Duration(seconds: 12),
          responderDelay: const Duration(milliseconds: 450),
        );

        // Capture real CDH1|O self-echo + Android CDH1|R into a continuous audio buffer,
        // wait until Android encodes CDH1|R and pushes it on the bus, and also inject
        // a copy of Windows' own CDH1|O into Windows' discovery capture first.
        final List<Float32List> capturedOfferEcho = <Float32List>[];
        bus.transformAToB = (samples, idx) {
          capturedOfferEcho.add(Float32List.fromList(samples));
          return samples;
        };

        await androidPairing.startListening();
        await winDiscovery.startScanning();

        final connectFut = winPairing.connectToDevice(
          DiscoveredDevice(
            deviceId: 'AND20002',
            displayName: 'PixelPhone',
            platformLabel: 'Android',
            fingerprintPrefix: 'AND20002',
            lastSeenAt: DateTime.now(),
          ),
        );

        // Feed Windows' own CDH1|O self-echo into Windows' capture right after Offer TX
        // so Windows tests both self-echo rejection and subsequent real CDH1|R decoding.
        for (int i = 0; i < 40 && capturedOfferEcho.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(capturedOfferEcho, isNotEmpty);
        for (final cap in List<_CaptureHandle>.from(bus._aCaps)) {
          cap.push(capturedOfferEcho.first);
        }

        for (int i = 0; i < 100; i++) {
          if (winPairing.phase ==
                  AutomaticPairingPhase.awaitingTrustConfirmation &&
              androidPairing.phase ==
                  AutomaticPairingPhase.awaitingTrustConfirmation) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }

        expect(
          winPairing.phase,
          AutomaticPairingPhase.awaitingTrustConfirmation,
        );
        expect(
          androidPairing.phase,
          AutomaticPairingPhase.awaitingTrustConfirmation,
        );
        expect(
          winPairing.pendingConfirmation!.sasCode,
          androidPairing.pendingConfirmation!.sasCode,
        );

        final winSess = await winPairing.confirmConnection();
        final androidSess = await androidPairing.confirmConnection();
        expect(await connectFut, same(winSess));
        expect(winSess, isNotNull);
        expect(androidSess, isNotNull);

        await winDiscovery.stopScanning();
        await androidPairing.stopListening();
        winDiscovery.dispose();
        winPairing.dispose();
        androidPairing.dispose();
      },
    );

    test(
      'stopping discovery scanning mid-handshake hands microphone listening over to pairing coordinator',
      () async {
        final bus = _AcousticPairingBus();
        bool allowResponse = false;
        final List<Float32List> heldResponses = <Float32List>[];

        // Hold Android's CDH1|R until Windows stops discovery scanning mid-handshake.
        bus.transformBToA = (samples, idx) {
          if (!allowResponse) {
            heldResponses.add(Float32List.fromList(samples));
            return null;
          }
          return samples;
        };

        final winMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'WinLaptop',
        );
        final androidMgr = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'AndroidPhone',
        );

        late final AutomaticPairingCoordinator winPairing;
        final winDiscovery = AcousticDiscoveryService(
          localDeviceName: 'WinLaptop',
          codec: _PacketGgwaveCodec(),
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          initialEphemeralBeaconId: 'WIN10001',
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
          onHandshakeMessage: (msg) =>
              unawaited(winPairing.ingestAcousticMessage(msg)),
        );
        winPairing = AutomaticPairingCoordinator(
          pairingManager: winMgr,
          codec: _PacketGgwaveCodec(),
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          localEphemeralIdProvider: () => 'WIN10001',
          localPlatformCode: 'W',
          isExternalMicBusy: () => winDiscovery.isScanning,
          isExternalTxBusy: () => winDiscovery.isBroadcasting,
          handshakeTimeout: const Duration(seconds: 5),
          offerRetryInterval: const Duration(seconds: 4),
          responderDelay: Duration.zero,
          preSilenceSeconds: 0.0,
          postSilenceSeconds: 0.0,
        );

        final androidPairing = AutomaticPairingCoordinator(
          pairingManager: androidMgr,
          codec: _PacketGgwaveCodec(),
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          localEphemeralIdProvider: () => 'AND20002',
          localPlatformCode: 'A',
          handshakeTimeout: const Duration(seconds: 5),
          responderDelay: Duration.zero,
        );

        await androidPairing.startListening();
        await winDiscovery.startScanning();

        final connectFut = winPairing.connectToDevice(
          DiscoveredDevice(
            deviceId: 'AND20002',
            displayName: 'AndroidPhone',
            platformLabel: 'Android',
            fingerprintPrefix: 'AND20002',
            lastSeenAt: DateTime.now(),
          ),
        );

        for (int i = 0; i < 40 && heldResponses.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(heldResponses, isNotEmpty);
        expect(
          androidPairing.phase,
          AutomaticPairingPhase.awaitingTrustConfirmation,
        );
        expect(winPairing.phase, AutomaticPairingPhase.initiating);
        expect(winPairing.isListening, isFalse);

        // User stops discovery scanning mid-handshake! Handover must open pairing mic listener.
        await winDiscovery.stopScanning();
        final handedOver = await winPairing.ensureListeningIfExternalStopped();
        expect(handedOver, isTrue);
        expect(winPairing.isListening, isTrue);

        // Now deliver the held CDH1|R response over the handed-over capture session.
        allowResponse = true;
        for (final cap in List<_CaptureHandle>.from(bus._aCaps)) {
          cap.push(heldResponses.first);
        }

        for (int i = 0; i < 40; i++) {
          if (winPairing.phase ==
              AutomaticPairingPhase.awaitingTrustConfirmation) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        expect(
          winPairing.phase,
          AutomaticPairingPhase.awaitingTrustConfirmation,
        );
        expect(
          winPairing.pendingConfirmation!.sasCode,
          androidPairing.pendingConfirmation!.sasCode,
        );

        final winSess = await winPairing.confirmConnection();
        final androidSess = await androidPairing.confirmConnection();
        expect(await connectFut, same(winSess));
        expect(winSess, isNotNull);
        expect(androidSess, isNotNull);

        await androidPairing.stopListening();
        winDiscovery.dispose();
        winPairing.dispose();
        androidPairing.dispose();
      },
    );
  });
}

class _TimedCollisionAudioService implements AudioIoService {
  _TimedCollisionAudioService({
    required this.inner,
    required this.txDuration,
    required this.onPlayStart,
    required this.onPlayEnd,
  });

  final AudioIoService inner;
  final Duration txDuration;
  final void Function() onPlayStart;
  final void Function() onPlayEnd;
  bool _playing = false;

  @override
  AudioFormat get format => inner.format;

  @override
  bool get isCapturing => inner.isCapturing;

  @override
  bool get isPlaying => _playing || inner.isPlaying;

  @override
  bool get isDisposed => inner.isDisposed;

  @override
  Future<bool> hasMicrophonePermission() => inner.hasMicrophonePermission();

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() => inner.listInputDevices();

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() => inner.listOutputDevices();

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) => inner.record(duration, inputDeviceId: inputDeviceId);

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) => inner.startCapture(
    inputDeviceId: inputDeviceId,
    chunkFrames: chunkFrames,
  );

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    _playing = true;
    onPlayStart();
    try {
      await Future<void>.delayed(txDuration);
      return await inner.play(samples, outputDeviceId: outputDeviceId);
    } finally {
      onPlayEnd();
      _playing = false;
    }
  }

  @override
  Future<void> dispose() => inner.dispose();
}
