import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/live_ofdm_receiver_coordinator.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:chirpdrop/widgets/acoustic_receive_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _DiagCaptureSession implements AudioCaptureSession {
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  @override
  AudioDeviceInfo? get device => const AudioDeviceInfo(
    id: '0',
    name: 'Diagnostic Mic (AMD)',
    isInput: true,
    isOutput: false,
    maxChannels: 1,
    supportsTargetFormat: true,
    isDefault: true,
  );

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  void emitChunk(Float32List samples) {
    if (!_closed && !_controller.isClosed) {
      _controller.add(samples);
    }
  }

  @override
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    await _controller.close();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

class _DiagAudioService implements AudioIoService {
  final _DiagCaptureSession session = _DiagCaptureSession();
  bool _disposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => !session.isClosed;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => [session.device!];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async => session;

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) => throw UnimplementedError();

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

void main() {
  group('OFDM Receiver Structured Diagnostics', () {
    final modem = OfdmIntegratedModem();

    test('OfdmStageDecodeException tags ltfChannel and fecOrCrc failures accurately', () {
      final frame = modem.encodeFrame(
        Uint8List.fromList('diag'.codeUnits),
        packetId: 77,
      );

      // 1. Out-of-band 250 Hz hum corrupting LTF inband ratio (< 0.45)
      final hummed = Float32List.fromList(frame.waveform);
      for (int i = OfdmPreamble.chirpSamples; i < OfdmPreamble.preambleSamples; i++) {
        hummed[i] = (hummed[i] + 0.70 * math.sin(2.0 * math.pi * 250.0 * i / 48000.0))
            .clamp(-1.0, 1.0);
      }

      OfdmStageDecodeException? ltfEx;
      try {
        modem.decodeFrame(hummed, enableRobustNoiseFallback: false);
      } on OfdmStageDecodeException catch (e) {
        ltfEx = e;
      }
      expect(ltfEx, isNotNull);
      expect(ltfEx!.stage, equals(OfdmDecodeFailureStage.ltfChannel));
      expect(ltfEx.chirpConfidence, isNotNull);
      expect(ltfEx.cfoHz, isNotNull);
      expect(ltfEx.isCrcFailure, isFalse);

      // With robust bandpass fallback enabled (default), the 250 Hz hum is rejected and packet decodes cleanly.
      final rescued = modem.decodeFrame(hummed);
      expect(rescued.usedRobustNoiseFallback, isTrue);
      expect(rescued.packetId, equals(77));
      expect(String.fromCharCodes(rescued.payload), equals('diag'));

      // 2. Heavy in-band jamming over payload symbols (passes inband ratio -> triggers fecOrCrc stage)
      final noisyPayload = Float32List.fromList(frame.waveform);
      for (int i = OfdmPreamble.preambleSamples; i < noisyPayload.length; i++) {
        final t = i / 48000.0;
        final inbandJam =
            0.35 * math.sin(2.0 * math.pi * 1650.0 * t) +
            0.35 * math.cos(2.0 * math.pi * 2250.0 * t) +
            0.35 * math.sin(2.0 * math.pi * 2850.0 * t);
        noisyPayload[i] = (noisyPayload[i] * 0.20 + inbandJam).clamp(-1.0, 1.0);
      }

      OfdmStageDecodeException? crcEx;
      try {
        modem.decodeFrame(noisyPayload, expectedPayloadLength: 4);
      } on OfdmStageDecodeException catch (e) {
        crcEx = e;
      }
      expect(crcEx, isNotNull);
      expect(crcEx!.stage, equals(OfdmDecodeFailureStage.fecOrCrc));
      expect(crcEx.isCrcFailure, isTrue);
      expect(crcEx.chirpConfidence, isNotNull);
      expect(crcEx.estimatedSnrDb, isNotNull);
      expect(crcEx.ltfInbandRatio, isNotNull);
    });

    test('LiveOfdmReceiverCoordinator counts sub-threshold rejected chirps, RMS/peak, and stages', () async {
      final capture = _DiagCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator();
      final failedEvents = <OfdmFrameDecodeFailedEvent>[];
      final sub = coordinator.events.listen((e) {
        if (e is OfdmFrameDecodeFailedEvent) failedEvents.add(e);
      });
      await coordinator.start(capture);

      // Build a weak sub-threshold chirp buried in out-of-band noise (~0.18 conf < 0.28).
      final chirp = OfdmPreamble.generateSyncChirp();
      final weakBuf = Float32List(16000);
      final rng = math.Random(9);
      for (int i = 0; i < weakBuf.length; i++) {
        weakBuf[i] = 0.015 * (rng.nextDouble() * 2.0 - 1.0);
      }
      for (int i = 0; i < chirp.length; i++) {
        weakBuf[1000 + i] +=
            0.05 * chirp[i] +
            0.12 * math.sin(2.0 * math.pi * 220.0 * i / 48000.0);
      }
      // Inject a clipped sample (+1.0) cleanly outside chirp region
      weakBuf[15000] = 1.0;

      for (int off = 0; off < weakBuf.length; off += 2048) {
        final end = math.min(off + 2048, weakBuf.length);
        capture.emitChunk(weakBuf.sublist(off, end));
        await Future<void>.delayed(Duration.zero);
      }

      final diagAfterWeak = coordinator.diagnosticsSnapshot;
      expect(diagAfterWeak.detectedChirpCount, equals(0));
      expect(diagAfterWeak.rejectedChirpCount, greaterThanOrEqualTo(1));
      expect(diagAfterWeak.maxRejectedChirpConfidence, isNotNull);
      expect(diagAfterWeak.inputRms, greaterThan(0.0));
      expect(diagAfterWeak.inputPeak, equals(1.0));
      expect(diagAfterWeak.clippedSampleCount, greaterThanOrEqualTo(1));

      // Now inject one in-band-corrupted OFDM frame so chirp triggers fecOrCrc failure.
      final validFrame = modem.encodeFrame(
        Uint8List.fromList('hello'.codeUnits),
        packetId: 88,
      ).waveform;
      final badPayloadFrame = Float32List.fromList(validFrame);
      for (int i = OfdmPreamble.preambleSamples; i < badPayloadFrame.length; i++) {
        final t = i / 48000.0;
        final inbandJam =
            0.35 * math.sin(2.0 * math.pi * 1650.0 * t) +
            0.35 * math.cos(2.0 * math.pi * 2250.0 * t) +
            0.35 * math.sin(2.0 * math.pi * 2850.0 * t);
        badPayloadFrame[i] = (badPayloadFrame[i] * 0.20 + inbandJam).clamp(-1.0, 1.0);
      }
      final silenceTail = Float32List(OfdmConfig.symbolSamples * 4);
      final burst = Float32List(badPayloadFrame.length + silenceTail.length)
        ..setAll(0, badPayloadFrame);

      for (int off = 0; off < burst.length; off += 2048) {
        final end = math.min(off + 2048, burst.length);
        capture.emitChunk(burst.sublist(off, end));
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final diagAfterBad = coordinator.diagnosticsSnapshot;
      expect(diagAfterBad.detectedChirpCount, equals(1));
      expect(diagAfterBad.minChirpConfidence, isNotNull);
      expect(diagAfterBad.avgChirpConfidence, isNotNull);
      expect(diagAfterBad.framesFailed, equals(1));
      expect(diagAfterBad.crcFailureCount, equals(1));
      expect(diagAfterBad.lastFailureStage, equals(OfdmDecodeFailureStage.fecOrCrc));
      expect(failedEvents.single.isCrcFailure, isTrue);

      await sub.cancel();
      await coordinator.stop(stopCaptureSession: true);
    });

    testWidgets('AcousticReceiveController & Card track META/CHUNK/failure diagnostics in UI', (
      tester,
    ) async {
      final audio = _DiagAudioService();
      final tempDir = Directory.systemTemp.createTempSync('chirpdrop_diag_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final controller = AcousticReceiveController(
        audioServiceFactory: () => audio,
        saveDirectoryResolver: () async => tempDir,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 480,
                child: AcousticReceiveCard(controller: controller),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Start Listening'));
      await tester.pumpAndSettle();

      // Send META packet cleanly
      final payload = Uint8List.fromList([10, 20, 30, 40]);
      final sender = FileTransferSenderSession.fromFileBytes(
        fileName: 'diag.bin',
        fileBytes: payload,
        fileId: 901,
      );
      final metaWave = FileTransferCodec.encodeWirePacketToOfdmFrame(
        sender.drainOutgoingWirePackets().first,
        modem: modem,
      ).waveform;
      final metaPadded = Float32List(metaWave.length + OfdmConfig.symbolSamples * 4)
        ..setAll(0, metaWave);
      for (int off = 0; off < metaPadded.length; off += 2048) {
        final end = math.min(off + 2048, metaPadded.length);
        audio.session.emitChunk(metaPadded.sublist(off, end));
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(controller.diagnostics.decodedMetaCount, equals(1));
      expect(controller.diagnostics.decodedChunkCount, equals(0));
      expect(controller.diagnostics.detectedChirpCount, equals(1));
      expect(find.byKey(const ValueKey('rx_diagnostics_summary')), findsOneWidget);
      expect(find.byKey(const ValueKey('copy_rx_diagnostics_button')), findsOneWidget);
      expect(controller.formatDiagnosticsReport(), contains('META=1, CHUNK=0'));

      await tester.tap(find.text('Stop Listening'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      controller.dispose();
    });
  });
}
