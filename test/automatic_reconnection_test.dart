import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/models/chat_models.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/chat/chat_history_store.dart';
import 'package:chirpdrop/services/discovery/acoustic_discovery_service.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/contacts_devices_workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Deterministic lightweight GGWave carrier framing UTF-8 strings directly
/// inside float32 buffers for fast, repeatable protocol-logic tests.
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

/// Multi-endpoint simulated acoustic channel supporting 2 or 3 devices.
class _MultiEndpointAcousticBus {
  final Map<String, List<_CaptureHandle>> _capsByNode =
      <String, List<_CaptureHandle>>{};
  final List<({String from, String text})> sentMessages =
      <({String from, String text})>[];

  Float32List? Function(String from, String to, Float32List samples)?
  packetFilter;

  AudioIoService createEndpoint(String nodeId) =>
      _NodeAudioService(bus: this, nodeId: nodeId);

  Future<void> send({
    required String from,
    required Float32List samples,
  }) async {
    final decoded = _PacketGgwaveReceiver().feedFloat32(samples);
    for (final m in decoded) {
      sentMessages.add((from: from, text: m));
    }
    await Future<void>.delayed(Duration.zero);
    for (final entry in _capsByNode.entries) {
      if (entry.key == from) continue;
      final out =
          packetFilter != null
              ? packetFilter!(from, entry.key, samples)
              : samples;
      if (out == null) continue;
      for (final cap in List<_CaptureHandle>.from(entry.value)) {
        cap.push(out);
      }
    }
  }
}

class _NodeAudioService implements AudioIoService {
  _NodeAudioService({required this.bus, required this.nodeId});

  final _MultiEndpointAcousticBus bus;
  final String nodeId;
  final List<_CaptureHandle> _ownedCaps = <_CaptureHandle>[];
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
      _ownedCaps.remove(handle);
      bus._capsByNode[nodeId]?.remove(handle);
      _capturing = _ownedCaps.isNotEmpty;
    });
    _ownedCaps.add(handle);
    bus._capsByNode.putIfAbsent(nodeId, () => <_CaptureHandle>[]).add(handle);
    return handle;
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    _playing = true;
    try {
      await bus.send(from: nodeId, samples: samples);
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

  Future<void> stopCapture() async {
    for (final cap in List<_CaptureHandle>.from(_ownedCaps)) {
      await cap.stop();
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    await stopCapture();
  }
}

Future<({PeerSecuritySession aSession, PeerSecuritySession bSession})>
_pairFirstTime({
  required _MultiEndpointAcousticBus bus,
  required OfflinePairingManager mgrA,
  required OfflinePairingManager mgrB,
  String ephA = 'AAAA1111',
  String ephB = 'BBBB2222',
  String bPlatformLabel = 'Android',
  String bPlatformCode = 'A',
}) async {
  final codec = _PacketGgwaveCodec();
  final coordA = AutomaticPairingCoordinator(
    pairingManager: mgrA,
    codec: codec,
    audioServiceFactory: () => bus.createEndpoint('A'),
    localEphemeralIdProvider: () => ephA,
    localPlatformCode: 'W',
    handshakeTimeout: const Duration(seconds: 3),
    offerRetryInterval: const Duration(milliseconds: 120),
  );
  final coordB = AutomaticPairingCoordinator(
    pairingManager: mgrB,
    codec: codec,
    audioServiceFactory: () => bus.createEndpoint('B'),
    localEphemeralIdProvider: () => ephB,
    localPlatformCode: bPlatformCode,
    handshakeTimeout: const Duration(seconds: 3),
    offerRetryInterval: const Duration(milliseconds: 120),
  );

  await coordB.startListening();
  final connectFut = coordA.connectToDevice(
    DiscoveredDevice(
      deviceId: ephB,
      displayName: mgrB.localDeviceName,
      platformLabel: bPlatformLabel,
      fingerprintPrefix: ephB,
      lastSeenAt: DateTime.now(),
    ),
  );

  for (int i = 0;
      i < 80 &&
          (coordA.phase != AutomaticPairingPhase.awaitingTrustConfirmation ||
              coordB.phase != AutomaticPairingPhase.awaitingTrustConfirmation);
      i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }

  expect(coordA.phase, AutomaticPairingPhase.awaitingTrustConfirmation);
  expect(coordB.phase, AutomaticPairingPhase.awaitingTrustConfirmation);

  final sA = await coordA.confirmConnection();
  final sB = await coordB.confirmConnection();
  await connectFut;

  await coordB.stopListening();
  coordA.dispose();
  coordB.dispose();
  return (aSession: sA!, bSession: sB!);
}

void main() {
  group('Batch 2 trusted-device persistence, reconnect & UI', () {
    test(
      '1. Trusted-device persistence survives app restart with platform, timestamp, no duplicates, and clean epoch',
      () async {
        final bus = _MultiEndpointAcousticBus();
        final storageA = MemorySecureKeyStorage();
        final storageB = MemorySecureKeyStorage();

        final mgrA1 = OfflinePairingManager(
          storage: storageA,
          localDeviceName: 'Windows Lab',
        );
        final mgrB1 = OfflinePairingManager(
          storage: storageB,
          localDeviceName: 'Pixel 9 Pro',
        );

        final paired = await _pairFirstTime(
          bus: bus,
          mgrA: mgrA1,
          mgrB: mgrB1,
          bPlatformLabel: 'Android',
          bPlatformCode: 'A',
        );
        expect(paired.aSession.record.peerName, 'Pixel 9 Pro');
        expect(paired.aSession.record.peerPlatform, 'Android');
        expect(paired.aSession.record.lastConnectedAtUtc, isNotNull);
        expect(paired.aSession.record.keyEpoch, 1);
        expect(paired.bSession.record.peerPlatform, 'Windows');
        expect(paired.bSession.record.lastConnectedAtUtc, isNotNull);

        // Simulate full application restart with fresh OfflinePairingManager
        // reading the same persisted secure storage.
        final mgrA2 = OfflinePairingManager(
          storage: storageA,
          localDeviceName: 'Windows Lab',
        );
        await mgrA2.initialize();

        expect(mgrA2.trustedPeers.length, 1);
        final restored = mgrA2.trustedPeers.single;
        expect(restored.pairId, paired.aSession.pairId);
        expect(restored.peerName, 'Pixel 9 Pro');
        expect(restored.peerPlatform, 'Android');
        expect(restored.lastConnectedAtUtc, isNotNull);
        expect(restored.peerPublicKey, paired.aSession.record.peerPublicKey);
        expect(restored.localPublicKey, paired.aSession.record.localPublicKey);
        expect(restored.keyEpoch, 1);
        expect(restored.isVerified, isTrue);

        // Re-confirming the same peer does not duplicate entries.
        await mgrA2.confirmPeerTrust(
          restored.pairId,
          peerPlatform: 'Android',
          lastConnectedAtUtc: DateTime.now().toUtc(),
        );
        expect(mgrA2.trustedPeers.length, 1);
      },
    );

    test(
      '2. Reconnection wire codec round-trips CDH1|Q and CDH1|A within GGWave 140-byte limit',
      () {
        final q = AcousticHandshakeMessage(
          type: AcousticHandshakeMessageType.reconnectOffer,
          sessionId: '0A0B0C0D',
          senderEphemeralId: 'ABCD1234',
          targetEphemeralId: 'EF567890',
          platformCode: 'W',
          cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
          nonce: Uint8List.fromList(List<int>.generate(16, (i) => i + 1)),
          transcriptMac: Uint8List.fromList(
            List<int>.generate(16, (i) => 0xA0 + i),
          ),
          deviceName: 'Win Host',
          pairId: 0x12345678,
        );
        final wireQ = AcousticHandshakeCodec.encode(q);
        expect(utf8.encode(wireQ).length, lessThanOrEqualTo(140));
        final parsedQ = AcousticHandshakeCodec.tryParseOrThrow(wireQ);
        expect(parsedQ, isNotNull);
        expect(parsedQ!.type, AcousticHandshakeMessageType.reconnectOffer);
        expect(parsedQ.pairId, 0x12345678);
        expect(parsedQ.nonce, q.nonce);
        expect(parsedQ.transcriptMac, q.transcriptMac);

        final realCodec = NativeGgwaveCodec();
        final pcm = realCodec.encodeText(wireQ);
        final rx = realCodec.createReceiver();
        final decoded = rx.feedFloat32(pcm);
        rx.close();
        expect(decoded, isNotEmpty);
        final wireParsed = AcousticHandshakeCodec.tryParseOrThrow(decoded.first);
        expect(wireParsed, isNotNull);
        expect(wireParsed!.pairId, 0x12345678);
        expect(wireParsed.nonce, q.nonce);
        expect(wireParsed.transcriptMac, q.transcriptMac);
      },
    );

    test(
      '3. Authenticated automatic reconnection on discovery skips SAS, rotates epoch/keys, and communicates bidirectionally',
      () async {
        final bus = _MultiEndpointAcousticBus();
        final storageA = MemorySecureKeyStorage();
        final storageB = MemorySecureKeyStorage();

        final mgrA1 = OfflinePairingManager(
          storage: storageA,
          localDeviceName: 'WinHost',
        );
        final mgrB1 = OfflinePairingManager(
          storage: storageB,
          localDeviceName: 'PixelPhone',
        );
        final first = await _pairFirstTime(
          bus: bus,
          mgrA: mgrA1,
          mgrB: mgrB1,
          bPlatformLabel: 'Android',
          bPlatformCode: 'A',
        );
        final epoch1Timestamp = first.aSession.record.lastConnectedAtUtc!;
        await Future<void>.delayed(const Duration(milliseconds: 5));

        // Epoch 1 encrypted packet captured before restart.
        final epoch1Packet = await first.aSession.sealGgwaveText(
          'hello from epoch 1',
        );

        // App restart on both sides with new managers and new ephemeral beacon IDs.
        final mgrA2 = OfflinePairingManager(
          storage: storageA,
          localDeviceName: 'WinHost',
        );
        final mgrB2 = OfflinePairingManager(
          storage: storageB,
          localDeviceName: 'PixelPhone',
        );
        await mgrA2.initialize();
        await mgrB2.initialize();

        final codec = _PacketGgwaveCodec();
        final coordA = AutomaticPairingCoordinator(
          pairingManager: mgrA2,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('A'),
          localEphemeralIdProvider: () => 'NEWA1111',
          localPlatformCode: 'W',
          handshakeTimeout: const Duration(seconds: 3),
          offerRetryInterval: const Duration(milliseconds: 120),
        );
        final coordB = AutomaticPairingCoordinator(
          pairingManager: mgrB2,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('B'),
          localEphemeralIdProvider: () => 'NEWB2222',
          localPlatformCode: 'A',
          handshakeTimeout: const Duration(seconds: 3),
          offerRetryInterval: const Duration(milliseconds: 120),
        );

        var enteredTrustPrompt = false;
        coordA.addListener(() {
          if (coordA.phase == AutomaticPairingPhase.awaitingTrustConfirmation) {
            enteredTrustPrompt = true;
          }
        });
        coordB.addListener(() {
          if (coordB.phase == AutomaticPairingPhase.awaitingTrustConfirmation) {
            enteredTrustPrompt = true;
          }
        });

        await coordB.startListening();

        final discoveredB = DiscoveredDevice(
          deviceId: 'NEWB2222',
          displayName: 'PixelPhone',
          platformLabel: 'Android',
          fingerprintPrefix: 'NEWB2222',
          lastSeenAt: DateTime.now(),
          matchesRememberedHint: true,
        );

        final reconnectedA =
            await coordA.handleDiscoveredDeviceForAutoReconnect(discoveredB);
        expect(reconnectedA, isNotNull);
        expect(coordA.phase, AutomaticPairingPhase.connected);
        expect(coordB.phase, AutomaticPairingPhase.connected);
        expect(enteredTrustPrompt, isFalse);

        final reconnectedB = coordB.connectedSessionFor(first.bSession.pairId);
        expect(reconnectedB, isNotNull);
        expect(reconnectedA!.record.keyEpoch, 2);
        expect(reconnectedB!.record.keyEpoch, 2);
        expect(
          reconnectedA.record.lastConnectedAtUtc!.isAfter(epoch1Timestamp) ||
              reconnectedA.record.lastConnectedAtUtc!.isAtSameMomentAs(
                epoch1Timestamp,
              ),
          isTrue,
        );

        // Fresh Epoch 2 encrypted messaging works in both directions.
        final cAtoB = await reconnectedA.sealGgwaveText('Reconnected A -> B!');
        final pAtoB = await reconnectedB.openGgwaveText(cAtoB);
        expect(pAtoB, 'Reconnected A -> B!');

        final cBtoA = await reconnectedB.sealGgwaveText('Reconnected B -> A!');
        final pBtoA = await reconnectedA.openGgwaveText(cBtoA);
        expect(pBtoA, 'Reconnected B -> A!');

        // Expired Epoch 1 ciphertext is rejected by Epoch 2 session!
        await expectLater(
          reconnectedB.openGgwaveText(epoch1Packet),
          throwsA(isA<Object>()),
        );

        await coordB.stopListening();
        coordA.dispose();
        coordB.dispose();
      },
    );

    test(
      '4. Rejects beacon impersonation, unknown identities, and changed/unpaired keys (never trusting beacon name/ID)',
      () async {
        final bus = _MultiEndpointAcousticBus();
        final storageA = MemorySecureKeyStorage();
        final storageB = MemorySecureKeyStorage();

        final mgrA = OfflinePairingManager(
          storage: storageA,
          localDeviceName: 'WinHost',
        );
        final mgrB = OfflinePairingManager(
          storage: storageB,
          localDeviceName: 'PixelPhone',
        );
        final first = await _pairFirstTime(bus: bus, mgrA: mgrA, mgrB: mgrB);

        // Attacker C impersonates PixelPhone's beacon displayName without
        // possessing A's trusted rootKey.
        final mgrAttacker = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'PixelPhone',
        );
        await mgrAttacker.initialize();

        final codec = _PacketGgwaveCodec();
        final coordA = AutomaticPairingCoordinator(
          pairingManager: mgrA,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('A'),
          localEphemeralIdProvider: () => 'AAAA9999',
          localPlatformCode: 'W',
          handshakeTimeout: const Duration(milliseconds: 350),
          offerRetryInterval: const Duration(milliseconds: 100),
        );
        final coordAttacker = AutomaticPairingCoordinator(
          pairingManager: mgrAttacker,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('B'),
          localEphemeralIdProvider: () => 'FAKELOC1',
          localPlatformCode: 'A',
          handshakeTimeout: const Duration(milliseconds: 350),
        );

        await coordAttacker.startListening();

        final spoofedBeacon = DiscoveredDevice(
          deviceId: 'FAKELOC1',
          displayName: 'PixelPhone',
          platformLabel: 'Android',
          fingerprintPrefix: 'FAKELOC1',
          lastSeenAt: DateTime.now(),
        );

        final res1 = await coordA.handleDiscoveredDeviceForAutoReconnect(
          spoofedBeacon,
        );
        expect(res1, isNull);
        expect(coordA.isPeerConnected(first.aSession.pairId), isFalse);

        // Unpaired peer B: A calls explicit targeted reconnectToTrustedPeer ->
        // B rejects with 'untrusted' and A fails cleanly.
        await mgrB.unpairPeer(first.bSession.pairId);
        coordA.clearAutoAttemptedBeacons();
        final manualRes = await coordA.reconnectToTrustedPeer(
          mgrA.trustedPeers.single,
          targetEphemeralId: 'FAKELOC1',
        );
        expect(manualRes, isNull);
        expect(coordA.phase, AutomaticPairingPhase.failed);
        expect(coordA.lastErrorMessage, isNotNull);
        expect(coordA.isPeerConnected(first.aSession.pairId), isFalse);

        await coordAttacker.stopListening();
        coordA.dispose();
        coordAttacker.dispose();
      },
    );

    test(
      '5. Unrelated third bystander ignores broadcast CDH1|Q without aborting genuine two-device reconnect',
      () async {
        final bus = _MultiEndpointAcousticBus();
        final storageA = MemorySecureKeyStorage();
        final storageB = MemorySecureKeyStorage();
        final mgrA = OfflinePairingManager(
          storage: storageA,
          localDeviceName: 'WinHost',
        );
        final mgrB = OfflinePairingManager(
          storage: storageB,
          localDeviceName: 'PixelPhone',
        );
        final first = await _pairFirstTime(bus: bus, mgrA: mgrA, mgrB: mgrB);

        final mgrBystander = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'BystanderPhone',
        );
        await mgrBystander.initialize();

        final codec = _PacketGgwaveCodec();
        final coordA = AutomaticPairingCoordinator(
          pairingManager: mgrA,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('A'),
          localEphemeralIdProvider: () => 'AAAA3333',
          handshakeTimeout: const Duration(seconds: 2),
          offerRetryInterval: const Duration(milliseconds: 120),
        );
        final coordB = AutomaticPairingCoordinator(
          pairingManager: mgrB,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('B'),
          localEphemeralIdProvider: () => 'BBBB4444',
          handshakeTimeout: const Duration(seconds: 2),
        );
        final coordC = AutomaticPairingCoordinator(
          pairingManager: mgrBystander,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('C'),
          localEphemeralIdProvider: () => 'CCCC5555',
          handshakeTimeout: const Duration(seconds: 2),
        );

        await coordB.startListening();
        await coordC.startListening();

        final sessionA = await coordA.reconnectToTrustedPeer(
          mgrA.findPeer(first.aSession.pairId)!,
        );
        expect(sessionA, isNotNull);
        expect(coordA.phase, AutomaticPairingPhase.connected);
        expect(coordB.phase, AutomaticPairingPhase.connected);
        // Bystander C must not emit any CDH1|R reject frames on broadcast probes.
        expect(
          bus.sentMessages.where(
            (m) => m.from == 'C' && m.text.contains('|R|'),
          ),
          isEmpty,
        );

        await coordB.stopListening();
        await coordC.stopListening();
        coordA.dispose();
        coordB.dispose();
        coordC.dispose();
      },
    );

    test(
      '6. Simultaneous reconnection resolves deterministically via tie-breaker without duplicate sessions',
      () async {
        final bus = _MultiEndpointAcousticBus();
        final storageA = MemorySecureKeyStorage();
        final storageB = MemorySecureKeyStorage();
        final mgrA = OfflinePairingManager(
          storage: storageA,
          localDeviceName: 'WinHost',
        );
        final mgrB = OfflinePairingManager(
          storage: storageB,
          localDeviceName: 'PixelPhone',
        );
        final first = await _pairFirstTime(bus: bus, mgrA: mgrA, mgrB: mgrB);

        final codec = _PacketGgwaveCodec();
        final coordA = AutomaticPairingCoordinator(
          pairingManager: mgrA,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('A'),
          localEphemeralIdProvider: () => 'AAAA7777',
          handshakeTimeout: const Duration(seconds: 4),
          offerRetryInterval: const Duration(milliseconds: 140),
        );
        final coordB = AutomaticPairingCoordinator(
          pairingManager: mgrB,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('B'),
          localEphemeralIdProvider: () => 'BBBB8888',
          handshakeTimeout: const Duration(seconds: 4),
          offerRetryInterval: const Duration(milliseconds: 140),
        );

        final peerBOnA = mgrA.findPeer(first.aSession.pairId)!;
        final peerAOnB = mgrB.findPeer(first.bSession.pairId)!;

        // Both endpoints initiate reconnect simultaneously!
        final results = await Future.wait([
          coordA.reconnectToTrustedPeer(peerBOnA),
          coordB.reconnectToTrustedPeer(peerAOnB),
        ]);

        final sA = results[0];
        final sB = results[1];
        expect(sA, isNotNull);
        expect(sB, isNotNull);
        expect(coordA.phase, AutomaticPairingPhase.connected);
        expect(coordB.phase, AutomaticPairingPhase.connected);
        expect(coordA.connectedPairIds.length, 1);
        expect(coordB.connectedPairIds.length, 1);
        expect(sA!.record.keyEpoch, sB!.record.keyEpoch);

        final enc = await sA.sealGgwaveText('simultaneous ok');
        final dec = await sB.openGgwaveText(enc);
        expect(dec, 'simultaneous ok');

        coordA.dispose();
        coordB.dispose();
      },
    );

    test(
      '7. Reconnect loop prevention & duplicate active session prevention, plus timeout handling',
      () async {
        final bus = _MultiEndpointAcousticBus();
        final storageA = MemorySecureKeyStorage();
        final storageB = MemorySecureKeyStorage();
        final mgrA = OfflinePairingManager(
          storage: storageA,
          localDeviceName: 'WinHost',
        );
        final mgrB = OfflinePairingManager(
          storage: storageB,
          localDeviceName: 'PixelPhone',
        );
        final first = await _pairFirstTime(bus: bus, mgrA: mgrA, mgrB: mgrB);

        final codec = _PacketGgwaveCodec();
        final coordA = AutomaticPairingCoordinator(
          pairingManager: mgrA,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('A'),
          localEphemeralIdProvider: () => 'AAAA1212',
          handshakeTimeout: const Duration(milliseconds: 300),
          offerRetryInterval: const Duration(milliseconds: 100),
        );

        final peerB = mgrA.findPeer(first.aSession.pairId)!;
        final beaconB = DiscoveredDevice(
          deviceId: 'BBBB3434',
          displayName: 'PixelPhone',
          platformLabel: 'Android',
          fingerprintPrefix: 'BBBB3434',
          lastSeenAt: DateTime.now(),
          matchesRememberedHint: true,
        );

        // Responder B is offline -> times out cleanly on first probe.
        final failedFirst = await coordA.handleDiscoveredDeviceForAutoReconnect(
          beaconB,
        );
        expect(failedFirst, isNull);
        expect(coordA.phase, AutomaticPairingPhase.timedOut);

        final sentCountAfterFirstProbe = bus.sentMessages.length;
        // Repeated beacon updates must NOT hammer the channel in a reconnect loop!
        final skippedSecond =
            await coordA.handleDiscoveredDeviceForAutoReconnect(beaconB);
        expect(skippedSecond, isNull);
        expect(bus.sentMessages.length, sentCountAfterFirstProbe);

        // Now bring B online, clear scan probe cache, reconnect once, then
        // verify connected session prevents redundant reconnects.
        final coordB = AutomaticPairingCoordinator(
          pairingManager: mgrB,
          codec: codec,
          audioServiceFactory: () => bus.createEndpoint('B'),
          localEphemeralIdProvider: () => 'BBBB3434',
          handshakeTimeout: const Duration(seconds: 2),
        );
        await coordB.startListening();
        coordA.clearAutoAttemptedBeacons();

        final connected = await coordA.handleDiscoveredDeviceForAutoReconnect(
          beaconB,
        );
        expect(connected, isNotNull);
        expect(coordA.isPeerConnected(peerB.pairId), isTrue);

        final txBeforeRepeat = bus.sentMessages.length;
        // Repeated beacon updates while already probed or connected must NOT
        // transmit any extra reconnect frames.
        final skippedWhileConnected =
            await coordA.handleDiscoveredDeviceForAutoReconnect(beaconB);
        expect(skippedWhileConnected, isNull);
        expect(bus.sentMessages.length, txBeforeRepeat);

        coordA.clearAutoAttemptedBeacons();
        final skippedEvenAfterClear =
            await coordA.handleDiscoveredDeviceForAutoReconnect(beaconB);
        expect(skippedEvenAfterClear, isNull);
        expect(bus.sentMessages.length, txBeforeRepeat);

        // Direct reconnectToTrustedPeer when already connected returns the
        // existing active session rather than creating a duplicate session.
        final directExisting = await coordA.reconnectToTrustedPeer(peerB);
        expect(directExisting, same(connected));
        expect(bus.sentMessages.length, txBeforeRepeat);

        await coordB.stopListening();
        coordA.dispose();
        coordB.dispose();
      },
    );

    test(
      '8. ChatHistoryStore preserves existing history on reconnect, avoids duplicate conversations, and handles Disconnect vs Unpair vs Delete',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'chirp_reconn_hist_',
        );
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final storageA = MemorySecureKeyStorage();
        final storageB = MemorySecureKeyStorage();
        final bus = _MultiEndpointAcousticBus();
        final mgrA = OfflinePairingManager(
          storage: storageA,
          localDeviceName: 'WinHost',
        );
        final mgrB = OfflinePairingManager(
          storage: storageB,
          localDeviceName: 'PixelPhone',
        );
        final paired = await _pairFirstTime(bus: bus, mgrA: mgrA, mgrB: mgrB);
        final peerRecord = paired.aSession.record;

        final store1 = ChatHistoryStore(storageDirectory: tempDir);
        await store1.initialize();
        final conv1 = await store1.upsertTrustedPeer(peerRecord, isOnline: true);
        expect(conv1.id, ChatHistoryStore.peerConversationId(peerRecord.pairId));
        expect(conv1.isOnline, isTrue);
        expect(conv1.deviceName, 'Android • Trusted peer');
        // No raw key fingerprint exposed in conversation subtitle.
        expect(
          conv1.deviceName.contains(peerRecord.peerFingerprint.substring(0, 8)),
          isFalse,
        );

        await store1.appendMessage(
          conv1.id,
          const ChatMessage(
            id: 'msg-1',
            isSent: true,
            timeLabel: '10:00',
            deliveryState: MessageDeliveryState.delivered,
            text: 'First message before restart',
          ),
        );
        await store1.appendMessage(
          conv1.id,
          const ChatMessage(
            id: 'msg-2',
            isSent: false,
            timeLabel: '10:01',
            deliveryState: MessageDeliveryState.delivered,
            text: 'Reply before restart',
          ),
        );

        // Simulate disconnect: peer becomes offline, history & trust intact.
        await store1.setPeerOnlineStatus(peerRecord.pairId, false);
        expect(store1.conversationById(conv1.id)!.isOnline, isFalse);
        expect(store1.messagesFor(conv1.id).length, 2);

        // Restart ChatHistoryStore and reconnect.
        final store2 = ChatHistoryStore(storageDirectory: tempDir);
        await store2.initialize();
        await store2.reconcileTrustedPeers(
          mgrA.trustedPeers,
          connectedPairIds: <int>{peerRecord.pairId},
        );
        final conv2 = await store2.upsertTrustedPeer(peerRecord, isOnline: true);

        expect(store2.conversations.length, 1);
        expect(conv2.id, conv1.id);
        expect(conv2.isOnline, isTrue);
        expect(store2.messagesFor(conv2.id).length, 2);
        expect(
          store2.messagesFor(conv2.id).map((m) => m.text).toList(),
          ['First message before restart', 'Reply before restart'],
        );

        // Unpair & Revoke Trust preserves history by default.
        await mgrA.unpairPeer(peerRecord.pairId);
        await store2.removePeerConversation(peerRecord.pairId);
        expect(store2.messagesFor(conv2.id).length, 2);

        // Explicit Delete Contact & Chat removes both conversation and history.
        await store2.removePeerConversation(
          peerRecord.pairId,
          deleteHistory: true,
        );
        expect(store2.conversationById(conv2.id), isNull);
        expect(store2.messagesFor(conv2.id), isEmpty);
      },
    );

    testWidgets(
      '9. ContactsDevicesWorkspace renders Connected/Offline status, Last connected, Reconnect button, Disconnect action, and hides raw crypto fingerprints',
      (tester) async {
        final bus = _MultiEndpointAcousticBus();
        final mgrA = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'WinHost',
        );
        final mgrB = OfflinePairingManager(
          storage: MemorySecureKeyStorage(),
          localDeviceName: 'Pixel 9',
        );
        final paired = await tester.runAsync(
          () => _pairFirstTime(bus: bus, mgrA: mgrA, mgrB: mgrB),
        );
        final peer = paired!.aSession.record;

        final discovery = AcousticDiscoveryService(
          trustedPeersProvider: () => mgrA.trustedPeers,
          audioServiceFactory: () => bus.createEndpoint('D'),
          codec: _PacketGgwaveCodec(),
          localDeviceName: 'WinHost',
        );

        PairedPeerRecord? reconnectedPeer;
        PairedPeerRecord? disconnectedPeer;
        var connectedSet = <int>{};

        Future<void> pumpWorkspace() async {
          await tester.pumpWidget(
            MaterialApp(
              theme: ChirpDropTheme.dark,
              home: Scaffold(
                body: ContactsDevicesWorkspace(
                  discoveryService: discovery,
                  trustedPeers: <PairedPeerRecord>[peer],
                  pendingPeers: const <PairedPeerRecord>[],
                  searchQuery: '',
                  connectedPairIds: connectedSet,
                  onToggleScanning: () async {},
                  onBroadcastPing: () async {},
                  onOpenPairDialog: () {},
                  onOpenPeerChat: (_) {},
                  onReconnectPeer: (p) => reconnectedPeer = p,
                  onDisconnectPeer: (p) => disconnectedPeer = p,
                  onUnpairPeer: (_) {},
                  onDeleteContact: (_) {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        // Offline state: shows Offline badge, Reconnect button, no raw fingerprint.
        await pumpWorkspace();
        expect(find.text('Nearby Devices'), findsOneWidget);
        expect(find.text('Trusted Devices'), findsOneWidget);
        expect(find.text('Offline'), findsOneWidget);
        expect(find.textContaining('Last connected'), findsOneWidget);
        expect(
          find.byKey(ValueKey('reconnect_trusted_peer_${peer.pairId}')),
          findsOneWidget,
        );
        expect(
          find.textContaining(peer.peerFingerprint.substring(0, 9)),
          findsNothing,
        );

        await tester.tap(
          find.byKey(ValueKey('reconnect_trusted_peer_${peer.pairId}')),
        );
        expect(reconnectedPeer?.pairId, peer.pairId);

        // Connected state: shows Connected badge, hides Reconnect, offers Disconnect menu item.
        connectedSet = <int>{peer.pairId};
        await pumpWorkspace();
        expect(find.text('Connected'), findsOneWidget);
        expect(
          find.byKey(ValueKey('reconnect_trusted_peer_${peer.pairId}')),
          findsNothing,
        );

        await tester.tap(
          find.byKey(ValueKey('trusted_peer_menu_${peer.pairId}')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(ValueKey('disconnect_trusted_peer_${peer.pairId}')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(ValueKey('disconnect_trusted_peer_${peer.pairId}')),
        );
        await tester.pumpAndSettle();
        expect(disconnectedPeer?.pairId, peer.pairId);

        await tester.pumpWidget(const SizedBox.shrink());
        discovery.dispose();
      },
    );
  });
}
