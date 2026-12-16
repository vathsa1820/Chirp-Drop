import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/acoustic_receive_card.dart';
import 'package:chirpdrop/widgets/chat/acoustic_send_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _TestCaptureSession implements AudioCaptureSession {
  _TestCaptureSession(this.device, this.onStopped);

  @override
  final AudioDeviceInfo? device;

  final VoidCallback onStopped;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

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
    int chunkFrames = 2048,
  }) async {
    for (int off = 0; off < samples.length && !_closed; off += chunkFrames) {
      final end = math.min(off + chunkFrames, samples.length);
      if (!_controller.isClosed) {
        _controller.add(Float32List.fromList(samples.sublist(off, end)));
      }
      await Future<void>.delayed(Duration.zero);
    }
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

class _DuplexBus {
  final List<_TestCaptureSession> _aCaps = <_TestCaptureSession>[];
  final List<_TestCaptureSession> _bCaps = <_TestCaptureSession>[];
  int aTxCount = 0;
  int bTxCount = 0;
  Float32List? Function(Float32List samples, int txIndex)? transformAToB;
  Float32List? Function(Float32List samples, int txIndex)? transformBToA;

  AudioIoService createEndpoint({required bool isA}) =>
      _EndpointAudio(bus: this, isA: isA);

  Future<void> dispatch({
    required bool fromA,
    required Float32List samples,
  }) async {
    final idx = fromA ? aTxCount++ : bTxCount++;
    final fn = fromA ? transformAToB : transformBToA;
    final out = fn != null ? fn(samples, idx) : samples;
    if (out == null) return;
    final targets = List<_TestCaptureSession>.from(fromA ? _bCaps : _aCaps);
    for (final cap in targets) {
      if (!cap.isClosed) {
        unawaited(cap.deliverWaveform(out));
      }
    }
  }
}

class _EndpointAudio implements AudioIoService {
  _EndpointAudio({required this.bus, required this.isA});

  final _DuplexBus bus;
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
      id: '0',
      name: isA ? 'PC-A Mic' : 'PC-B Mic',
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
      id: '0',
      name: isA ? 'PC-A Speaker' : 'PC-B Speaker',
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
      await bus.dispatch(fromA: isA, samples: samples);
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
    int chunkFrames = 2048,
  }) async {
    if (_disposed) throw const AudioDisposedException('Disposed');
    _capturing = true;
    final dev = (await listInputDevices()).first;
    late final _TestCaptureSession cap;
    cap = _TestCaptureSession(dev, () {
      _capturing = false;
      (isA ? bus._aCaps : bus._bCaps).remove(cap);
    });
    (isA ? bus._aCaps : bus._bCaps).add(cap);
    return cap;
  }

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
  }
}

void main() {
  final modem = OfdmIntegratedModem();

  group('AdaptiveChunkSelector', () {
    test('defaults to 32 bytes and supports configurable min/max bounds', () {
      expect(TransferProtocolConstants.defaultChunkSize, 32);

      final defaultSelector = AdaptiveChunkSelector();
      expect(defaultSelector.minChunkSize, 32);
      expect(defaultSelector.maxChunkSize, 256);
      expect(defaultSelector.currentChunkSize, 32);
      expect(defaultSelector.selectChunkSizeForTransfer(), 32);

      final boundedSelector = AdaptiveChunkSelector(
        minChunkSize: 64,
        maxChunkSize: 128,
        initialChunkSize: 32,
      );
      expect(boundedSelector.minChunkSize, 64);
      expect(boundedSelector.maxChunkSize, 128);
      expect(boundedSelector.currentChunkSize, 64);

      for (int i = 0; i < 20; i++) {
        boundedSelector.recordSuccess(estimatedSnrDb: 26.0, evmDb: -18.0);
      }
      expect(boundedSelector.currentChunkSize, 128);

      for (int i = 0; i < 5; i++) {
        boundedSelector.recordCrcFailure(estimatedSnrDb: 7.0);
      }
      expect(boundedSelector.currentChunkSize, 64);
    });

    test('steps up 32->64->128->256 on good quality and steps down on degradation, CRC failures, and retries', () {
      final selector = AdaptiveChunkSelector(stepUpCleanStreak: 3);
      expect(selector.currentChunkSize, 32);

      // Marginal SNR holds tier without promotion
      for (int i = 0; i < 5; i++) {
        selector.recordSuccess(estimatedSnrDb: 13.5, evmDb: -10.0);
      }
      expect(selector.currentChunkSize, 32);

      // Strong SNR promotes cleanly across all 4 tiers
      for (int i = 0; i < 3; i++) {
        selector.recordSuccess(estimatedSnrDb: 22.0, evmDb: -16.0);
      }
      expect(selector.currentChunkSize, 64);

      for (int i = 0; i < 3; i++) {
        selector.recordSuccess(estimatedSnrDb: 23.0, evmDb: -17.0);
      }
      expect(selector.currentChunkSize, 128);

      for (int i = 0; i < 3; i++) {
        selector.recordSuccess(estimatedSnrDb: 24.0, evmDb: -18.0);
      }
      expect(selector.currentChunkSize, 256);

      // Single ARQ retransmission steps down 256 -> 128
      selector.recordRetransmission();
      expect(selector.retransmissions, 1);
      expect(selector.currentChunkSize, 128);

      // Single CRC failure steps down 128 -> 64
      selector.recordCrcFailure(estimatedSnrDb: 9.0, evmDb: -4.0);
      expect(selector.crcFailures, 1);
      expect(selector.currentChunkSize, 64);

      // Degraded PHY SNR/EVM over consecutive samples drives EWMA below threshold and steps down 64 -> 32
      for (int i = 0; i < 4; i++) {
        selector.recordSuccess(estimatedSnrDb: 8.5, evmDb: -4.2);
      }
      expect(selector.currentChunkSize, 32);
      expect(selector.channelQualityScore, lessThan(0.6));
    });
  });

  group('All Chunk Sizes (32/64/128/256), META, Out-of-Order & ARQ E2E', () {
    for (final size in const [32, 64, 128, 256]) {
      test('completes bidirectional ARQ & blind OFDM decode with $size-byte chunks', () async {
        final bus = _DuplexBus();
        final saveDir = Directory.systemTemp.createTempSync(
          'chirpdrop_sz_${size}_',
        );
        addTearDown(() {
          if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
        });

        final receiver = AcousticReceiveController(
          modem: modem,
          audioServiceFactory: () => bus.createEndpoint(isA: false),
          saveDirectoryResolver: () async => saveDir,
          ackPreSilenceSeconds: 0.01,
          ackPostSilenceSeconds: 0.16,
          ackEchoGuardSeconds: 0.0,
        );
        addTearDown(receiver.dispose);

        final sender = AcousticSendController(
          modem: modem,
          audioServiceFactory: () => bus.createEndpoint(isA: true),
          chunkSize: size,
          requireAck: true,
          ackTimeout: const Duration(seconds: 4),
          preSilenceSeconds: 0.01,
          chunkLeadSilenceSeconds: 0.01,
          postSilenceSeconds: 0.16,
          echoGuardSeconds: 0.0,
        );
        addTearDown(sender.dispose);

        await receiver.startListening();

        final payload = Uint8List.fromList(
          List<int>.generate(300, (i) => (i * 53 + 7) & 0xFF),
        );
        final ok = await sender.sendBytes(
          fileName: 'size_$size.bin',
          bytes: payload,
          fileId: 6000 + size,
        );
        expect(ok, isTrue, reason: sender.errorMessage);
        expect(sender.selectedChunkSize, size);
        expect(sender.receiverSha256Confirmed, isTrue);
        expect(sender.bytesConfirmed, 300);
        expect(sender.encodingDurationMs, greaterThanOrEqualTo(0.0));
        expect(sender.confirmedGoodputBytesPerSecond, greaterThan(0.0));

        for (
          int i = 0;
          i < 50 && receiver.phase != AcousticReceivePhase.completed;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(receiver.phase, AcousticReceivePhase.completed);
        expect(receiver.negotiatedChunkSize, size);
        expect(
          File(receiver.savedFilePath!).readAsBytesSync(),
          equals(payload),
        );
      });
    }

    test('preserves out-of-order chunk handling and early chunks before META for 128-byte chunks', () {
      final payload = Uint8List.fromList(
        List<int>.generate(300, (i) => (i * 19 + 11) & 0xFF),
      );
      final prepared = FileTransferCodec.prepareTransfer(
        fileName: 'ooo_128.bin',
        fileBytes: payload,
        fileId: 7771,
        chunkSize: 128,
      );
      expect(prepared.metadata.chunkSize, 128);
      expect(prepared.metadata.chunkCount, 3); // 128 + 128 + 44

      final metaWire = FileTransferCodec.encodeMetaWirePacket(prepared.metadata);
      final parsedMeta =
          FileTransferCodec.decodeTransferWirePacket(metaWire)
              as MetaTransferPdu;
      expect(parsedMeta.metadata.chunkSize, 128);

      final rx = FileTransferReceiverSession();
      // Feed chunk 2, then chunk 0, then META, then chunk 1
      final c2 = rx.ingestWirePacket(
        FileTransferCodec.encodeChunkWirePacket(prepared.chunks[2]),
      );
      expect(c2.status, PacketIngestStatus.accepted);
      final c0 = rx.ingestWirePacket(
        FileTransferCodec.encodeChunkWirePacket(prepared.chunks[0]),
      );
      expect(c0.status, PacketIngestStatus.accepted);

      final m = rx.ingestWirePacket(metaWire);
      expect(m.status, PacketIngestStatus.accepted);
      expect(rx.receivedChunkCount, 2);
      expect(rx.missingChunkSequences, [1]);

      final c1 = rx.ingestWirePacket(
        FileTransferCodec.encodeChunkWirePacket(prepared.chunks[1]),
      );
      expect(c1.isCompleteAndVerified, isTrue);
      expect(rx.completedTransfer!.bytes, equals(payload));
      expect(rx.completedTransfer!.verifiedSha256, isTrue);
    });

    test('adapts upward across transfers then adapts downward on loss/corruption and tracks overhead', () async {
      final selector = AdaptiveChunkSelector(
        minChunkSize: 32,
        maxChunkSize: 128,
      );
      final bus = _DuplexBus();
      final saveDir1 = Directory.systemTemp.createTempSync('chirpdrop_adp1_');
      final saveDir2 = Directory.systemTemp.createTempSync('chirpdrop_adp2_');
      final saveDir3 = Directory.systemTemp.createTempSync('chirpdrop_adp3_');
      addTearDown(() {
        for (final d in [saveDir1, saveDir2, saveDir3]) {
          if (d.existsSync()) d.deleteSync(recursive: true);
        }
      });

      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        chunkSelector: selector,
        useAdaptiveChunkSize: true,
        requireAck: true,
        maxRetries: 4,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );
      addTearDown(sender.dispose);

      // Transfer 1: starts at default 32 B, succeeds cleanly over 4 chunks -> promotes to 64 B!
      final rx1 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir1,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx1.dispose);
      await rx1.startListening();

      final p1 = Uint8List.fromList(List<int>.generate(110, (i) => i & 0xFF));
      expect(
        await sender.sendBytes(fileName: 't1.bin', bytes: p1, fileId: 7101),
        isTrue,
      );
      expect(sender.selectedChunkSize, 32); // Conservative default on transfer 1
      for (int i = 0; i < 40 && rx1.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx1.negotiatedChunkSize, 32);
      expect(selector.currentChunkSize, 64);

      // Transfer 2: uses adapted 64 B (communicated in META), injects packet loss + corruption -> recovers and steps back down to 32 B!
      final rx2 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir2,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx2.dispose);
      await rx2.startListening();

      int dropTrigger = 0;
      bus.transformAToB = (samples, txIdx) {
        // Corrupt the first chunk of transfer 2 once so CRC fails & ARQ retransmits
        dropTrigger++;
        if (dropTrigger == 2) {
          final bad = Float32List.fromList(samples);
          for (int i = OfdmPreamble.preambleSamples; i < bad.length; i++) {
            bad[i] = 0.0;
          }
          return bad;
        }
        return samples;
      };

      final p2 = Uint8List.fromList(List<int>.generate(120, (i) => (i * 3) & 0xFF));
      expect(
        await sender.sendBytes(fileName: 't2.bin', bytes: p2, fileId: 7102),
        isTrue,
      );
      expect(sender.selectedChunkSize, 64);
      expect(sender.retransmissionCount, greaterThanOrEqualTo(1));
      expect(sender.retransmissionOverheadBytes, greaterThan(0));
      expect(sender.retransmissionOverheadSeconds, greaterThanOrEqualTo(0.0));
      expect(selector.currentChunkSize, 32);

      for (int i = 0; i < 40 && rx2.phase != AcousticReceivePhase.completed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rx2.negotiatedChunkSize, 64);
      expect(File(rx2.savedFilePath!).readAsBytesSync(), equals(p2));

      // Transfer 3 after degradation reverts cleanly to 32 B
      bus.transformAToB = null;
      final rx3 = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir3,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      addTearDown(rx3.dispose);
      await rx3.startListening();
      expect(
        await sender.sendBytes(
          fileName: 't3.bin',
          bytes: Uint8List.fromList([10, 20, 30]),
          fileId: 7103,
        ),
        isTrue,
      );
      expect(sender.selectedChunkSize, 32);
    });

    test('safe reduced silence intervals yield higher benchmark goodput than baseline with zero retries cleanly', () {
      final payload = Uint8List.fromList(
        List<int>.generate(256, (i) => (i * 17 + 1) & 0xFF),
      );
      final baseline = ChunkSizeBenchmark.baselineSilence(modem: modem).run(
        payload: payload,
        chunkSizes: const [32, 64, 128, 256],
      );
      final reduced = ChunkSizeBenchmark(modem: modem).run(
        payload: payload,
        chunkSizes: const [32, 64, 128, 256],
      );

      for (int i = 0; i < 4; i++) {
        expect(reduced[i].sha256Verified, isTrue);
        expect(reduced[i].decodingSuccessRate, 1.0);
        expect(reduced[i].ackWaitDurationMs, greaterThan(0.0));
        expect(
          reduced[i].effectiveGoodputBytesPerSecond,
          greaterThan(baseline[i].effectiveGoodputBytesPerSecond),
        );
      }
    });

    test('interrupted adaptive transfer cancels cleanly and disposes capture resources', () async {
      final bus = _DuplexBus();
      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        useAdaptiveChunkSize: true,
        minChunkSize: 32,
        maxChunkSize: 256,
        ackTimeout: const Duration(seconds: 5),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.01,
        echoGuardSeconds: 0.0,
      );
      addTearDown(sender.dispose);

      final fut = sender.sendBytes(
        fileName: 'abort.bin',
        bytes: Uint8List.fromList(List<int>.filled(64, 0xAB)),
        fileId: 7201,
      );
      for (int i = 0; i < 40 && sender.phase != AcousticSendPhase.waitingForAck; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await sender.cancel();
      expect(await fut, isFalse);
      expect(sender.phase, AcousticSendPhase.cancelled);
      expect(sender.isListeningForAck, isFalse);
    });
  });

  group('UI Telemetry Exposure', () {
    testWidgets('AcousticSendCard and AcousticReceiveCard expose selected chunk size and goodput', (
      tester,
    ) async {
      final bus = _DuplexBus();
      final saveDir = Directory.systemTemp.createTempSync('chirpdrop_ui_chunk_');
      addTearDown(() {
        if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
      });

      final receiver = AcousticReceiveController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: false),
        saveDirectoryResolver: () async => saveDir,
        ackPreSilenceSeconds: 0.01,
        ackPostSilenceSeconds: 0.16,
        ackEchoGuardSeconds: 0.0,
      );
      final sender = AcousticSendController(
        modem: modem,
        audioServiceFactory: () => bus.createEndpoint(isA: true),
        chunkSize: 64,
        requireAck: true,
        ackTimeout: const Duration(seconds: 2),
        preSilenceSeconds: 0.01,
        chunkLeadSilenceSeconds: 0.01,
        postSilenceSeconds: 0.16,
        echoGuardSeconds: 0.0,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 480,
                child: Column(
                  children: [
                    AcousticSendCard(controller: sender),
                    AcousticReceiveCard(controller: receiver),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      await tester.runAsync(() async {
        await receiver.startListening();
        final ok = await sender.sendBytes(
          fileName: 'ui_chunk64.bin',
          bytes: Uint8List.fromList(List<int>.generate(96, (i) => i)),
          fileId: 7301,
        );
        expect(ok, isTrue, reason: sender.errorMessage);
        for (int i = 0; i < 40 && receiver.phase != AcousticReceivePhase.completed; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();

      expect(find.textContaining('Chunk: 64 B'), findsOneWidget);
      expect(find.textContaining('Goodput:'), findsOneWidget);
      expect(find.textContaining('(64B)'), findsOneWidget);
      expect(find.textContaining('B/s'), findsWidgets);

      await tester.runAsync(() => receiver.stopListening());
      await tester.pumpWidget(const SizedBox.shrink());
      sender.dispose();
      receiver.dispose();
    });
  });
}
