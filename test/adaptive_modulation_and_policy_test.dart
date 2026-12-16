import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/live_ofdm_receiver_coordinator.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/security/security.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestCaptureSession implements AudioCaptureSession {
  _TestCaptureSession(this.device, this.onStopped);

  @override
  final AudioDeviceInfo? device;

  final void Function() onStopped;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;
  Future<void> _chain = Future<void>.value();

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  Future<void> deliverWaveform(
    Float32List samples, {
    int chunkFrames = 4096,
  }) {
    final next = _chain.then((_) async {
      for (int off = 0; off < samples.length && !_closed; off += chunkFrames) {
        final end = math.min(off + chunkFrames, samples.length);
        if (!_controller.isClosed) {
          _controller.add(Float32List.fromList(samples.sublist(off, end)));
        }
        await Future<void>.delayed(Duration.zero);
      }
    });
    _chain = next.catchError((_) {});
    return next;
  }

  @override
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    await _controller.close();
    onStopped();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

class _DuplexAirChannel {
  final List<_TestCaptureSession> _aCaps = <_TestCaptureSession>[];
  final List<_TestCaptureSession> _bCaps = <_TestCaptureSession>[];

  int aToBPlays = 0;
  int bToAPlays = 0;

  Float32List? Function(Float32List samples, int playIndex)? transformAToB;
  Float32List? Function(Float32List samples, int playIndex)? transformBToA;

  AudioIoService createEndpoint({required bool isA}) =>
      _VirtualEndpointService(channel: this, isA: isA);

  Future<void> _play({
    required bool fromA,
    required Float32List samples,
  }) async {
    final idx = fromA ? aToBPlays++ : bToAPlays++;
    final transform = fromA ? transformAToB : transformBToA;
    final copy = Float32List.fromList(samples);
    final out = transform != null ? transform(copy, idx) : copy;
    if (out == null) return;
    final targets = List<_TestCaptureSession>.from(fromA ? _bCaps : _aCaps);
    for (final cap in targets) {
      if (!cap.isClosed) {
        unawaited(cap.deliverWaveform(out));
      }
    }
  }
}

class _VirtualEndpointService implements AudioIoService {
  _VirtualEndpointService({required this.channel, required this.isA});

  final _DuplexAirChannel channel;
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
  Future<List<AudioDeviceInfo>> listInputDevices() async => [
    AudioDeviceInfo(
      id: 'mic-$isA',
      name: isA ? 'Sender Mic' : 'Receiver Mic',
      isInput: true,
      isOutput: false,
      maxChannels: 1,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => [
    AudioDeviceInfo(
      id: 'spk-$isA',
      name: isA ? 'Sender Spk' : 'Receiver Spk',
      isInput: false,
      isOutput: true,
      maxChannels: 2,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    if (_disposed) throw const AudioDisposedException('Disposed');
    _playing = true;
    try {
      await channel._play(fromA: isA, samples: samples);
      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: Duration(
          microseconds: (samples.length * 1e6 / format.sampleRate).round(),
        ),
      );
    } finally {
      _playing = false;
    }
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 4096,
  }) async {
    _capturing = true;
    final dev = (await listInputDevices()).first;
    late final _TestCaptureSession cap;
    cap = _TestCaptureSession(dev, () {
      _capturing = false;
      (isA ? channel._aCaps : channel._bCaps).remove(cap);
    });
    (isA ? channel._aCaps : channel._bCaps).add(cap);
    return cap;
  }

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) => throw UnimplementedError();

  @override
  Future<void> dispose() async {
    _disposed = true;
  }
}

/// Identifies contiguous non-silent OFDM frame spans separated by at least
/// [minGapZeroSamples] samples of silence and zeros out any ordinal in
/// [frameOrdinalsToDrop].
Float32List _zeroOutFrameRuns(
  Float32List samples,
  Set<int> frameOrdinalsToDrop, {
  int minGapZeroSamples = 4000,
}) {
  final out = Float32List.fromList(samples);
  final spans = <({int start, int end})>[];
  int? currentStart;
  int lastNonZero = -1;
  int consecutiveZeros = 0;

  for (int i = 0; i < out.length; i++) {
    if (out[i].abs() > 1e-4) {
      currentStart ??= i;
      lastNonZero = i;
      consecutiveZeros = 0;
    } else if (currentStart != null) {
      consecutiveZeros++;
      if (consecutiveZeros >= minGapZeroSamples) {
        spans.add((start: currentStart, end: lastNonZero + 1));
        currentStart = null;
        consecutiveZeros = 0;
      }
    }
  }
  if (currentStart != null && lastNonZero >= currentStart) {
    spans.add((start: currentStart, end: lastNonZero + 1));
  }

  for (final ord in frameOrdinalsToDrop) {
    if (ord >= 0 && ord < spans.length) {
      final span = spans[ord];
      for (int i = span.start; i < span.end; i++) {
        out[i] = 0.0;
      }
    }
  }
  return out;
}

Future<({PeerSecuritySession alice, PeerSecuritySession bob})>
_createPairedSessions() async {
  final aliceMgr = OfflinePairingManager(
    storage: MemorySecureKeyStorage(),
    localDeviceName: 'AliceLaptop',
  );
  final bobMgr = OfflinePairingManager(
    storage: MemorySecureKeyStorage(),
    localDeviceName: 'BobPhone',
  );
  await aliceMgr.initialize();
  await bobMgr.initialize();

  final offer = await aliceMgr.createPairingOffer();
  final accepted = await bobMgr.acceptPairingOffer(
    PairingBundle.fromShareableCode(offer.toShareableCode()),
  );
  final completed = await aliceMgr.completePairingWithResponse(
    localOffer: offer,
    remoteResponse: PairingBundle.fromShareableCode(
      accepted.responseBundle.toShareableCode(),
    ),
  );
  await aliceMgr.confirmPeerTrust(completed.peer.pairId);
  await bobMgr.confirmPeerTrust(accepted.peer.pairId);

  return (
    alice: await aliceMgr.openVerifiedSession(completed.peer.pairId),
    bob: await bobMgr.openVerifiedSession(accepted.peer.pairId),
  );
}

Uint8List _deterministicBytes(int length, {int seed = 17}) {
  final out = Uint8List(length);
  int x = seed;
  for (int i = 0; i < length; i++) {
    x = (x * 1664525 + 1013904223) & 0xFFFFFFFF;
    out[i] = (x >> 16) & 0xFF;
  }
  return out;
}

Float32List _padWithSilence(
  Float32List waveform, {
  int leadingSamples = 4800,
  int trailingSamples = 9600,
}) {
  final out = Float32List(leadingSamples + waveform.length + trailingSamples);
  out.setRange(leadingSamples, leadingSamples + waveform.length, waveform);
  return out;
}

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final sw = Stopwatch()..start();
  while (!predicate()) {
    if (sw.elapsed > timeout) {
      throw TimeoutException('Condition not met within $timeout.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  group('Task 1: Adaptive Modulation PHY, Signaling & Downgrade Protection', () {
    test('OfdmIntegratedModem round-trips BPSK, QPSK, and 16-QAM cleanly (known & blind)', () {
      final modem = OfdmIntegratedModem();
      final shortPayload = _deterministicBytes(3, seed: 3);
      final mediumPayload = _deterministicBytes(73, seed: 41);

      for (final mod in OfdmModulation.values) {
        final payload = mod == OfdmModulation.qam16
            ? shortPayload
            : mediumPayload;
        final tx = modem.encodeFrame(
          payload,
          packetId: 100 + mod.wireId,
          modulation: mod,
        );
        expect(tx.modulation, mod);
        if (mod == OfdmModulation.qam16) {
          expect(tx.symbolCount, 1);
        }

        final padded = _padWithSilence(tx.waveform);
        final decodedKnown = modem.decodeFrame(
          padded,
          expectedPayloadLength: payload.length,
          modulation: mod,
        );
        expect(decodedKnown.modulation, mod);
        expect(decodedKnown.packet.packetId, 100 + mod.wireId);
        expect(decodedKnown.packet.payload, equals(payload));

        final decodedBlind = modem.decodeFrame(
          padded,
          expectedPayloadLength: null,
          modulation: mod,
        );
        expect(decodedBlind.modulation, mod);
        expect(decodedBlind.packet.packetId, 100 + mod.wireId);
        expect(decodedBlind.packet.payload, equals(payload));
      }
    });

    test('LiveOfdmReceiverCoordinator decodes sequential frames across QPSK -> 16-QAM -> BPSK switches', () async {
      final modem = OfdmIntegratedModem();
      final cap = _TestCaptureSession(null, () {});
      final coord = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: null,
        maxBlindPayloadLength: 1024,
        modem: modem,
        initialModulation: OfdmModulation.qpsk,
        allowAdaptiveModulation: true,
      );
      final decodedPayloads = <({OfdmModulation mod, Uint8List payload})>[];
      final sub = coord.events.listen((ev) {
        if (ev is OfdmFrameDecodedEvent) {
          decodedPayloads.add((
            mod: ev.result.modulation,
            payload: Uint8List.fromList(ev.result.packet.payload),
          ));
        }
      });

      await coord.start(cap);

      final p1 = _deterministicBytes(24, seed: 11);
      final f1 = _padWithSilence(
        modem.encodeFrame(p1, packetId: 1, modulation: OfdmModulation.qpsk)
            .waveform,
      );
      await cap.deliverWaveform(f1);
      await _waitUntil(() => decodedPayloads.length == 1);
      expect(decodedPayloads[0].mod, OfdmModulation.qpsk);
      expect(decodedPayloads[0].payload, equals(p1));

      coord.activeModulation = OfdmModulation.qam16;
      final p2 = _deterministicBytes(15, seed: 22);
      final f2 = _padWithSilence(
        modem.encodeFrame(p2, packetId: 2, modulation: OfdmModulation.qam16)
            .waveform,
      );
      await cap.deliverWaveform(f2);
      await _waitUntil(() => decodedPayloads.length == 2);
      expect(decodedPayloads[1].mod, OfdmModulation.qam16);
      expect(decodedPayloads[1].payload, equals(p2));

      coord.activeModulation = OfdmModulation.bpsk;
      final p3 = _deterministicBytes(35, seed: 33);
      final f3 = _padWithSilence(
        modem.encodeFrame(p3, packetId: 3, modulation: OfdmModulation.bpsk)
            .waveform,
      );
      await cap.deliverWaveform(f3);
      await _waitUntil(() => decodedPayloads.length == 3);
      expect(decodedPayloads[2].mod, OfdmModulation.bpsk);
      expect(decodedPayloads[2].payload, equals(p3));

      await sub.cancel();
      await coord.stop(stopCaptureSession: true);
    });

    test('Rejects invalid modulation wire IDs, corrupted capability CRCs, and invalid policy configs', () {
      expect(() => OfdmModulation.fromWireId(0x00), throwsFormatException);
      expect(() => OfdmModulation.fromWireId(0x04), throwsFormatException);
      expect(() => OfdmModulation.fromWireId(0xFF), throwsFormatException);

      expect(
        () => TransferPolicy(supportedChunkSizes: const [32, 129]),
        throwsA(isA<FileTransferProtocolException>()),
      );
      expect(
        () => TransferPolicy(supportedChunkSizes: const [1024]),
        throwsA(isA<FileTransferProtocolException>()),
      );
      expect(
        () => TransferPolicy(
          supportedAckWindows: const [1, 2],
          enableSelectiveRepeat: true,
        ),
        throwsA(isA<FileTransferProtocolException>()),
      );
      expect(
        () => TransferPolicy(
          supportedAckWindows: const [1, 16],
          enableSelectiveRepeat: true,
        ),
        throwsA(isA<FileTransferProtocolException>()),
      );
      expect(
        () => AcousticSendController(chunkSize: 512),
        throwsArgumentError,
      );

      final policy = TransferPolicy.negotiable();
      final offer = policy.toOffer();
      final offerWire = FileTransferCodec.encodeCapabilityOfferWirePacket(offer);
      final tampered = Uint8List.fromList(offerWire);
      tampered[tampered.length - 1] ^= 0x5A; // Corrupt CRC
      expect(
        () => FileTransferCodec.decodeTransferWirePacket(tampered),
        throwsA(isA<FileTransferProtocolException>()),
      );

      // Corrupt modulation wire ID inside accept payload + recompute outer CRC via codec round-trip check
      final badAccept = List<int>.from(
        FileTransferCodec.encodeCapabilityAcceptWirePacket(
          TransferCapabilityAccept(
            accepted: true,
            selectedModulation: OfdmModulation.qpsk,
            selectedChunkSize: 256,
            selectedAckWindow: 1,
            selectedMode: TransferMode.stopAndWait,
            echoedSessionNonce: offer.sessionNonce,
          ),
        ),
      );
      // Offset 14 inside CAPABILITY_ACCEPT payload is selectedModulation; corrupt without fixing CRC
      badAccept[14] = 0x7F;
      expect(
        () => FileTransferCodec.decodeTransferWirePacket(badAccept),
        throwsA(isA<FileTransferProtocolException>()),
      );
    });

    test('Authenticated capability binding prevents downgrade/tampering and allows safe v1 fallback', () async {
      final paired = await _createPairedSessions();

      final senderPolicy = TransferPolicy.negotiable(
        supportedModulations: const [
          OfdmModulation.bpsk,
          OfdmModulation.qpsk,
          OfdmModulation.qam16,
        ],
        preferredModulation: OfdmModulation.qam16,
        supportedChunkSizes: TransferPolicy.allSupportedChunkSizes,
        maxChunkSize: 960,
        preferredChunkSize: 512,
        supportedAckWindows: const [1, 4, 8],
        preferredAckWindow: 8,
        enableSelectiveRepeat: true,
      );
      final receiverPolicy = TransferPolicy.negotiable(
        supportedModulations: const [OfdmModulation.qpsk, OfdmModulation.qam16],
        preferredModulation: OfdmModulation.qam16,
        supportedChunkSizes: const [32, 64, 128, 256, 512],
        maxChunkSize: 512,
        preferredChunkSize: 512,
        supportedAckWindows: const [1, 4],
        preferredAckWindow: 4,
        enableSelectiveRepeat: true,
      );

      final offer = senderPolicy.toOffer();
      final negotiated = TransferNegotiator.negotiateOffer(
        offer: offer,
        localPolicy: receiverPolicy,
        authenticatedSession: paired.bob,
      );
      expect(negotiated.profile.modulation, OfdmModulation.qam16);
      expect(negotiated.profile.chunkSize, 512);
      expect(negotiated.profile.ackWindowSize, 4);
      expect(negotiated.profile.transferMode, TransferMode.selectiveRepeat);

      // Sender finalizes authentic response cleanly.
      final finalized = TransferNegotiator.finalizeNegotiation(
        localOffer: offer,
        remoteAccept: negotiated.accept,
        localPolicy: senderPolicy,
        authenticatedSession: paired.alice,
      );
      expect(finalized.modulation, OfdmModulation.qam16);
      expect(finalized.chunkSize, 512);
      expect(finalized.ackWindowSize, 4);
      expect(finalized.isBoundToAuthenticatedSession, isTrue);

      // Attacker alters selectedModulation (silent downgrade 16-QAM -> BPSK) reusing Bob's tag.
      final downgradedAccept = TransferCapabilityAccept(
        accepted: true,
        selectedModulation: OfdmModulation.bpsk,
        selectedChunkSize: negotiated.accept.selectedChunkSize,
        selectedAckWindow: negotiated.accept.selectedAckWindow,
        selectedMode: negotiated.accept.selectedMode,
        echoedSessionNonce: negotiated.accept.echoedSessionNonce,
        authenticatedBindingTag: negotiated.accept.authenticatedBindingTag,
      );
      expect(
        () => TransferNegotiator.finalizeNegotiation(
          localOffer: offer,
          remoteAccept: downgradedAccept,
          localPolicy: senderPolicy,
          authenticatedSession: paired.alice,
        ),
        throwsA(isA<AuthenticationFailedException>()),
      );

      // Attacker strips HMAC binding tag on paired session.
      final strippedTagAccept = TransferCapabilityAccept(
        accepted: true,
        selectedModulation: negotiated.accept.selectedModulation,
        selectedChunkSize: negotiated.accept.selectedChunkSize,
        selectedAckWindow: negotiated.accept.selectedAckWindow,
        selectedMode: negotiated.accept.selectedMode,
        echoedSessionNonce: negotiated.accept.echoedSessionNonce,
        authenticatedBindingTag: null,
      );
      expect(
        () => TransferNegotiator.finalizeNegotiation(
          localOffer: offer,
          remoteAccept: strippedTagAccept,
          localPolicy: senderPolicy,
          authenticatedSession: paired.alice,
        ),
        throwsA(isA<SecurityDowngradeException>()),
      );

      // Legacy v1 receiver cleanly falls back when negotiation is disabled.
      final legacyResult = TransferNegotiator.negotiateOffer(
        offer: offer,
        localPolicy: TransferPolicy.conservative,
        authenticatedSession: paired.bob,
      );
      expect(legacyResult.profile.usedSafeFallback, isTrue);
      expect(legacyResult.profile.modulation, OfdmModulation.qpsk);
      expect(legacyResult.profile.chunkSize, 256);
      expect(legacyResult.profile.ackWindowSize, 1);
      expect(legacyResult.profile.transferMode, TransferMode.stopAndWait);
    });
  });

  group('Task 2: End-to-End Policy, Selective-Repeat, Loss Recovery & Resume', () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('chirp_adaptive_test_');
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('Plaintext negotiation: 16-QAM + 512 B chunks + Selective-Repeat W=4 completes end-to-end', () async {
      final bus = _DuplexAirChannel();
      final outDir = Directory('${tempRoot.path}${Platform.pathSeparator}rx1');
      final resumeDir = Directory('${tempRoot.path}${Platform.pathSeparator}res1');
      final policy = TransferPolicy.negotiable(
        supportedModulations: const [
          OfdmModulation.bpsk,
          OfdmModulation.qpsk,
          OfdmModulation.qam16,
        ],
        preferredModulation: OfdmModulation.qam16,
        supportedChunkSizes: TransferPolicy.allSupportedChunkSizes,
        maxChunkSize: 960,
        preferredChunkSize: 512,
        supportedAckWindows: const [1, 4, 8],
        preferredAckWindow: 4,
        enableSelectiveRepeat: true,
      );

      final rx = AcousticReceiveController(
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => outDir,
        resumeStore: TransferResumeStore(directory: resumeDir),
        transferPolicy: policy,
        requireEncryption: false,
        ackPreSilenceSeconds: 0.05,
        ackPostSilenceSeconds: 0.08,
        ackEchoGuardSeconds: 0.0,
      );
      final tx = AcousticSendController(
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        transferPolicy: policy,
        requireEncryption: false,
        useAdaptiveChunkSize: false,
        chunkSize: 512,
        preSilenceSeconds: 0.08,
        chunkLeadSilenceSeconds: 0.08,
        interFrameSilenceSeconds: 0.16,
        postSilenceSeconds: 0.10,
        echoGuardSeconds: 0.02,
        ackTimeout: const Duration(seconds: 8),
        capabilityTimeout: const Duration(seconds: 4),
      );

      await rx.startListening();

      final payload = _deterministicBytes(1550, seed: 77); // 4 chunks @ 512 B
      final ok = await tx.sendBytes(
        fileName: 'qam16_512_w4.bin',
        bytes: payload,
      );
      await _waitUntil(() => rx.phase == AcousticReceivePhase.completed);

      expect(ok, isTrue);
      expect(tx.activeModulation, OfdmModulation.qam16);
      expect(tx.selectedChunkSize, 512);
      expect(tx.activeTransferMode, TransferMode.selectiveRepeat);
      expect(tx.activeAckWindow, 4);
      expect(rx.activeModulation, OfdmModulation.qam16);
      expect(rx.activeAckWindow, 4);
      expect(rx.totalBytes, payload.length);
      expect(
        rx.verifiedSha256Hex,
        computeSha256Hex(payload),
      );
      final savedBytes = await File(rx.savedFilePath!).readAsBytes();
      expect(savedBytes, equals(payload));
      // Selective-Repeat batching: 1 forward CAP_OFFER + 1 META + 1 burst of 4 chunks = 3;
      // return channel emits 1 CAP_ACCEPT + 1 META_ACK + 2 repeat copies of completeVerified <= 4
      // (vs Stop-and-Wait requiring an ACK per chunk: 1+1+3+2 = 7).
      expect(bus.aToBPlays, 3);
      expect(
        bus.bToAPlays,
        lessThanOrEqualTo(4),
        reason:
            'aToB=${bus.aToBPlays} bToA=${bus.bToAPlays} '
            'retries=${tx.retransmissionCount} acksSent=${rx.acksSentCount} '
            'lastAck=${rx.lastAckKindLabel} rxFailed=${rx.framesFailed} '
            'rxDecoded=${rx.framesDecoded}',
      );

      await rx.stopListening();
      rx.dispose();
      tx.dispose();
    });

    test('Encrypted paired BPSK + Selective-Repeat W=4 recovers middle & tail chunk drops', () async {
      final paired = await _createPairedSessions();
      final bus = _DuplexAirChannel();
      final outDir = Directory('${tempRoot.path}${Platform.pathSeparator}rx2');
      final resumeDir = Directory('${tempRoot.path}${Platform.pathSeparator}res2');

      // play 0 = CAPABILITY_OFFER, play 1 = META, play 2 = first W=4 chunk batch [0, 1, 2, 3]
      bool droppedBurst = false;
      bus.transformAToB = (samples, idx) {
        if (!droppedBurst && idx == 2) {
          droppedBurst = true;
          // Drop chunk #1 (middle) AND chunk #3 (tail!) in the first W=4 batch.
          return _zeroOutFrameRuns(samples, const <int>{1, 3});
        }
        return samples;
      };

      final policy = TransferPolicy.negotiable(
        supportedModulations: const [OfdmModulation.bpsk, OfdmModulation.qpsk],
        preferredModulation: OfdmModulation.bpsk,
        supportedChunkSizes: const [32, 64, 128, 256, 512],
        maxChunkSize: 256,
        preferredChunkSize: 64,
        supportedAckWindows: const [1, 4, 8],
        preferredAckWindow: 4,
        enableSelectiveRepeat: true,
      );

      final rx = AcousticReceiveController(
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => outDir,
        resumeStore: TransferResumeStore(directory: resumeDir),
        securitySession: paired.bob,
        requireEncryption: true,
        transferPolicy: policy,
        ackPreSilenceSeconds: 0.05,
        ackPostSilenceSeconds: 0.08,
        ackEchoGuardSeconds: 0.0,
      );
      final tx = AcousticSendController(
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        securitySession: paired.alice,
        requireEncryption: true,
        transferPolicy: policy,
        useAdaptiveChunkSize: false,
        chunkSize: 64,
        preSilenceSeconds: 0.08,
        chunkLeadSilenceSeconds: 0.08,
        interFrameSilenceSeconds: 0.16,
        postSilenceSeconds: 0.10,
        echoGuardSeconds: 0.02,
        ackTimeout: const Duration(seconds: 10),
        capabilityTimeout: const Duration(seconds: 5),
      );

      await rx.startListening();
      final payload = _deterministicBytes(320, seed: 99); // 5 chunks @ 64 B
      final ok = await tx.sendBytes(
        fileName: 'encrypted_bpsk_drop.bin',
        bytes: payload,
      );
      await _waitUntil(() => rx.phase == AcousticReceivePhase.completed);

      expect(ok, isTrue);
      expect(droppedBurst, isTrue);
      expect(tx.activeModulation, OfdmModulation.bpsk);
      expect(tx.activeTransferProfile.isBoundToAuthenticatedSession, isTrue);
      expect(tx.retransmissionCount, greaterThanOrEqualTo(2));
      expect(
        await File(rx.savedFilePath!).readAsBytes(),
        equals(payload),
      );

      await rx.stopListening();
      rx.dispose();
      tx.dispose();
    });

    test('Encrypted Selective-Repeat interrupted transfer resumes across controller restarts & verifies SHA-256', () async {
      final paired = await _createPairedSessions();
      final bus = _DuplexAirChannel();
      final outDir = Directory('${tempRoot.path}${Platform.pathSeparator}rx3');
      final rxResumeDir =
          Directory('${tempRoot.path}${Platform.pathSeparator}rx_res3');
      final txResumeDir =
          Directory('${tempRoot.path}${Platform.pathSeparator}tx_res3');
      final rxResumeStore = TransferResumeStore(directory: rxResumeDir);
      final txResumeStore = SenderResumeStore(directory: txResumeDir);

      final policy = TransferPolicy.negotiable(
        supportedModulations: const [OfdmModulation.qpsk, OfdmModulation.qam16],
        preferredModulation: OfdmModulation.qpsk,
        supportedChunkSizes: TransferPolicy.allSupportedChunkSizes,
        maxChunkSize: 512,
        preferredChunkSize: 128,
        supportedAckWindows: const [1, 4, 8],
        preferredAckWindow: 4,
        enableSelectiveRepeat: true,
      );

      final sourceFile = File(
        '${tempRoot.path}${Platform.pathSeparator}resume_payload.bin',
      );
      final payload = _deterministicBytes(1024, seed: 202); // 8 chunks @ 128 B
      await sourceFile.writeAsBytes(payload, flush: true);

      // Abort the very first W=4 batch after chunk burst #1 ACK so chunks 0..3 stay checkpointed.
      int metaOrBatchCount = 0;
      final rx1 = AcousticReceiveController(
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => outDir,
        resumeStore: rxResumeStore,
        securitySession: paired.bob,
        requireEncryption: true,
        transferPolicy: policy,
        ackPreSilenceSeconds: 0.05,
        ackPostSilenceSeconds: 0.08,
        ackEchoGuardSeconds: 0.0,
      );
      final tx1 = AcousticSendController(
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        senderResumeStore: txResumeStore,
        securitySession: paired.alice,
        requireEncryption: true,
        transferPolicy: policy,
        useAdaptiveChunkSize: false,
        chunkSize: 128,
        preSilenceSeconds: 0.08,
        chunkLeadSilenceSeconds: 0.08,
        interFrameSilenceSeconds: 0.16,
        postSilenceSeconds: 0.10,
        echoGuardSeconds: 0.02,
        maxRetries: 0,
        ackTimeout: const Duration(seconds: 4),
        capabilityTimeout: const Duration(seconds: 4),
      );

      bus.transformAToB = (samples, idx) {
        metaOrBatchCount++;
        // Drop second batch (play 3) so first batch (chunks 0..3) finishes checkpointing, then tx1 fails.
        if (metaOrBatchCount == 4) {
          return null;
        }
        return samples;
      };

      await rx1.startListening();
      final firstRunOk = await tx1.sendFile(sourceFile);
      expect(firstRunOk, isFalse);
      await rx1.stopListening();
      rx1.dispose();
      tx1.dispose();

      // Verify receiver checkpoint persisted verified partial chunks.
      final interrupted = rxResumeStore.listRecoverableSummaries();
      expect(interrupted.length, 1);
      expect(interrupted.single.verifiedChunkCount, 4);

      // Restart both controllers without drops and resume!
      bus.transformAToB = null;
      final rx2 = AcousticReceiveController(
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => outDir,
        resumeStore: rxResumeStore,
        securitySession: paired.bob,
        requireEncryption: true,
        transferPolicy: policy,
        ackPreSilenceSeconds: 0.05,
        ackPostSilenceSeconds: 0.08,
        ackEchoGuardSeconds: 0.0,
      );
      final tx2 = AcousticSendController(
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        senderResumeStore: txResumeStore,
        securitySession: paired.alice,
        requireEncryption: true,
        transferPolicy: policy,
        useAdaptiveChunkSize: false,
        chunkSize: 128,
        preSilenceSeconds: 0.08,
        chunkLeadSilenceSeconds: 0.08,
        interFrameSilenceSeconds: 0.16,
        postSilenceSeconds: 0.10,
        echoGuardSeconds: 0.02,
        ackTimeout: const Duration(seconds: 8),
        capabilityTimeout: const Duration(seconds: 4),
      );

      await rx2.startListening();
      final secondRunOk = await tx2.sendFile(sourceFile);
      await _waitUntil(() => rx2.phase == AcousticReceivePhase.completed);

      expect(secondRunOk, isTrue);
      expect(tx2.isResuming, isTrue);
      expect(
        await File(rx2.savedFilePath!).readAsBytes(),
        equals(payload),
      );
      expect(
        rx2.verifiedSha256Hex,
        computeSha256Hex(payload),
      );
      expect(rxResumeStore.listRecoverableSummaries(), isEmpty);

      await rx2.stopListening();
      rx2.dispose();
      tx2.dispose();
    });

    test('Negotiable sender falls back safely to v1 QPSK Stop-and-Wait against conservative receiver', () async {
      final bus = _DuplexAirChannel();
      final outDir = Directory('${tempRoot.path}${Platform.pathSeparator}rx4');
      final resumeDir = Directory('${tempRoot.path}${Platform.pathSeparator}res4');

      // Simulate a legacy v1 receiver using conservative defaults (ignores optimization / falls back to <=256B W=1).
      final rx = AcousticReceiveController(
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => outDir,
        resumeStore: TransferResumeStore(directory: resumeDir),
        transferPolicy: TransferPolicy.conservative,
        requireEncryption: false,
        ackPreSilenceSeconds: 0.05,
        ackPostSilenceSeconds: 0.08,
        ackEchoGuardSeconds: 0.0,
      );
      final tx = AcousticSendController(
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        transferPolicy: TransferPolicy.negotiable(
          supportedModulations: const [
            OfdmModulation.bpsk,
            OfdmModulation.qpsk,
            OfdmModulation.qam16,
          ],
          preferredModulation: OfdmModulation.qam16,
          supportedChunkSizes: TransferPolicy.allSupportedChunkSizes,
          maxChunkSize: 960,
          preferredChunkSize: 512,
          supportedAckWindows: const [1, 4, 8],
          preferredAckWindow: 8,
          enableSelectiveRepeat: true,
        ),
        requireEncryption: false,
        useAdaptiveChunkSize: false,
        chunkSize: 512,
        preSilenceSeconds: 0.08,
        chunkLeadSilenceSeconds: 0.08,
        interFrameSilenceSeconds: 0.14,
        postSilenceSeconds: 0.10,
        echoGuardSeconds: 0.02,
        ackTimeout: const Duration(seconds: 6),
        capabilityTimeout: const Duration(milliseconds: 500),
      );

      await rx.startListening();
      final payload = _deterministicBytes(300, seed: 55);
      final ok = await tx.sendBytes(
        fileName: 'fallback_v1.bin',
        bytes: payload,
      );
      await _waitUntil(() => rx.phase == AcousticReceivePhase.completed);

      expect(ok, isTrue);
      expect(tx.activeModulation, OfdmModulation.qpsk);
      expect(tx.selectedChunkSize, 256);
      expect(tx.activeAckWindow, 1);
      expect(tx.activeTransferMode, TransferMode.stopAndWait);
      expect(
        await File(rx.savedFilePath!).readAsBytes(),
        equals(payload),
      );

      await rx.stopListening();
      rx.dispose();
      tx.dispose();
    });

    test('Receiver rejects unnegotiated chunk size disagreement with hashMismatchReject', () async {
      final bus = _DuplexAirChannel();
      final outDir = Directory('${tempRoot.path}${Platform.pathSeparator}rx5');
      final resumeDir = Directory('${tempRoot.path}${Platform.pathSeparator}res5');

      final rx = AcousticReceiveController(
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => outDir,
        resumeStore: TransferResumeStore(directory: resumeDir),
        transferPolicy: TransferPolicy.conservative, // max 256 B
        requireEncryption: false,
        ackPreSilenceSeconds: 0.05,
        ackPostSilenceSeconds: 0.08,
        ackEchoGuardSeconds: 0.0,
      );

      // Craft a raw 512-byte-chunk META frame bypassing capability negotiation.
      final payload = _deterministicBytes(600, seed: 12);
      final rawSender = FileTransferSenderSession.fromFileBytes(
        fileName: 'oversize_chunk.bin',
        fileBytes: payload,
        chunkSize: 512,
        allowLegacyPlaintext: true,
      );
      final metaWire = await rawSender.nextOutgoingWirePacketAsync();
      final metaFrame = FileTransferCodec.encodeWirePacketToOfdmFrame(metaWire!);

      final captureForAck = bus.createEndpoint(isA: true);
      final ackCap = await captureForAck.startCapture();
      final ackCoord = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: null,
        maxBlindPayloadLength: 1024,
      );
      final acks = <TransferAck>[];
      final ackSub = ackCoord.events.listen((e) {
        if (e is OfdmFrameDecodedEvent) {
          final pdu = FileTransferCodec.decodeTransferWirePacket(
            e.result.wireBytes,
            allowLegacyPlaintext: true,
          );
          if (pdu is AckTransferPdu) {
            acks.add(pdu.ack);
          }
        }
      });
      await ackCoord.start(ackCap);
      await rx.startListening();

      await captureForAck.play(_padWithSilence(metaFrame.waveform));
      await _waitUntil(() => acks.isNotEmpty);

      expect(acks.first.kind, AckKind.hashMismatchReject);

      await ackSub.cancel();
      await ackCoord.stop(stopCaptureSession: true);
      await rx.stopListening();
      await captureForAck.dispose();
      rx.dispose();
      await rawSender.close();
    });

    test('Negotiates 960 B chunks + Selective-Repeat W=8 + 16-QAM cleanly end-to-end', () async {
      final bus = _DuplexAirChannel();
      final outDir = Directory('${tempRoot.path}${Platform.pathSeparator}rx6');
      final resumeDir = Directory('${tempRoot.path}${Platform.pathSeparator}res6');
      final policy = TransferPolicy.negotiable(
        supportedModulations: const [
          OfdmModulation.bpsk,
          OfdmModulation.qpsk,
          OfdmModulation.qam16,
        ],
        preferredModulation: OfdmModulation.qam16,
        supportedChunkSizes: TransferPolicy.allSupportedChunkSizes,
        maxChunkSize: 960,
        preferredChunkSize: 960,
        supportedAckWindows: const [1, 4, 8],
        preferredAckWindow: 8,
        enableSelectiveRepeat: true,
      );

      final rx = AcousticReceiveController(
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => outDir,
        resumeStore: TransferResumeStore(directory: resumeDir),
        transferPolicy: policy,
        requireEncryption: false,
        ackPreSilenceSeconds: 0.05,
        ackPostSilenceSeconds: 0.08,
        ackEchoGuardSeconds: 0.0,
      );
      final tx = AcousticSendController(
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        transferPolicy: policy,
        requireEncryption: false,
        useAdaptiveChunkSize: false,
        chunkSize: 960,
        preSilenceSeconds: 0.08,
        chunkLeadSilenceSeconds: 0.08,
        interFrameSilenceSeconds: 0.16,
        postSilenceSeconds: 0.10,
        echoGuardSeconds: 0.02,
        ackTimeout: const Duration(seconds: 10),
        capabilityTimeout: const Duration(seconds: 4),
      );

      await rx.startListening();
      final payload = _deterministicBytes(2500, seed: 123); // 3 chunks (960, 960, 580)
      final ok = await tx.sendBytes(
        fileName: 'max_960_w8.bin',
        bytes: payload,
      );
      await _waitUntil(() => rx.phase == AcousticReceivePhase.completed);

      expect(ok, isTrue);
      expect(tx.activeModulation, OfdmModulation.qam16);
      expect(tx.selectedChunkSize, 960);
      expect(tx.activeAckWindow, 8);
      expect(tx.activeTransferMode, TransferMode.selectiveRepeat);
      expect(
        await File(rx.savedFilePath!).readAsBytes(),
        equals(payload),
      );

      await rx.stopListening();
      rx.dispose();
      tx.dispose();
    });
  });
}
