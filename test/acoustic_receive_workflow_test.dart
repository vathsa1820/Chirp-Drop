import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/screens/home_screen.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _TestCaptureSession implements AudioCaptureSession {
  _TestCaptureSession(this.device);

  @override
  final AudioFormat format = AudioFormat.ofdmDefault;

  @override
  final AudioDeviceInfo? device;

  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;
  int stopCalls = 0;

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  Future<void> pushWaveformInChunks(
    WidgetTester tester,
    List<double> waveform, {
    int chunkSize = 2048,
  }) async {
    for (int start = 0; start < waveform.length; start += chunkSize) {
      if (_closed || _controller.isClosed) return;
      final end = (start + chunkSize <= waveform.length)
          ? start + chunkSize
          : waveform.length;
      _controller.add(Float32List.fromList(waveform.sublist(start, end)));
      await tester.pump();
    }
  }

  Future<void> closeUnexpectedly() async {
    if (!_closed) {
      _closed = true;
      await _controller.close();
      if (!_done.isCompleted) {
        _done.complete();
      }
    }
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    if (!_closed) {
      _closed = true;
      await _controller.close();
      if (!_done.isCompleted) {
        _done.complete();
      }
    }
    return _done.future;
  }
}

class _FakeUiAudioService implements AudioIoService {
  _FakeUiAudioService({
    this.grantPermission = true,
  });

  final bool grantPermission;

  _TestCaptureSession? activeSession;
  int startCaptureCalls = 0;
  int disposeCalls = 0;
  bool _disposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing =>
      activeSession != null && !(activeSession?.isClosed ?? true);

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<bool> hasMicrophonePermission() async => grantPermission;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [
    AudioDeviceInfo(
      id: '0',
      name: 'Mock Acoustic Mic',
      isInput: true,
      isOutput: false,
      maxChannels: 1,
      supportsTargetFormat: true,
      isDefault: true,
    ),
  ];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    startCaptureCalls++;
    final dev = (await listInputDevices()).first;
    final session = _TestCaptureSession(dev);
    activeSession = session;
    return session;
  }

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    _disposed = true;
  }
}

Widget _wrapHome(AcousticReceiveController controller) {
  return MaterialApp(
    theme: ChirpDropTheme.dark,
    home: HomeScreen(receiveController: controller),
  );
}

void main() {
  final modem = OfdmIntegratedModem();

  group('UI Acoustic File Receive Workflow', () {
    testWidgets(
      'receives META + multiple CHUNK frames via Start Listening, shows live progress, verifies SHA-256, and saves file',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final tempDir = Directory.systemTemp.createTempSync('chirpdrop_ui_rx_');
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });

        final audioServices = <_FakeUiAudioService>[];
        final controller = AcousticReceiveController(
          modem: modem,
          saveDirectoryResolver: () async => tempDir,
          audioServiceFactory: () {
            final svc = _FakeUiAudioService();
            audioServices.add(svc);
            return svc;
          },
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(_wrapHome(controller));
        final railFinder = find.byKey(const ValueKey('nav_rail_transfers'));
        await tester.tap(
          railFinder.evaluate().isNotEmpty
              ? railFinder
              : find.byKey(const ValueKey('bottom_nav_transfers')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Start Listening'), findsOneWidget);

        await tester.tap(find.text('Start Listening'));
        await tester.pumpAndSettle();

        expect(audioServices.length, 1);
        final audio = audioServices.single;
        expect(audio.startCaptureCalls, 1);
        expect(find.text('Stop Listening'), findsOneWidget);

        // Build multi-chunk file (80 B -> META + 3 CHUNKs at chunkSize=32: 32, 32, 16)
        final original = Uint8List.fromList(
          List<int>.generate(80, (i) => (i * 47 + 13) & 0xFF),
        );
        original[0] = 0x00;
        original[79] = 0xFF;
        final expectedShaHex = computeSha256Hex(original);

        final sender = FileTransferSenderSession.fromFileBytes(
          fileName: 'multi_chunk_demo.bin',
          fileBytes: original,
          fileId: 9001,
          chunkSize: 32,
        );
        final wires = sender.drainOutgoingWirePackets();
        expect(wires.length, 4);

        final frames = <Float32List>[
          for (final w in wires)
            FileTransferCodec.encodeWirePacketToOfdmFrame(w, modem: modem).waveform,
        ];
        final tailSilence = Float32List(6000);

        // 1. Deliver META frame + trailing silence
        await audio.activeSession!.pushWaveformInChunks(tester, frames[0]);
        await audio.activeSession!.pushWaveformInChunks(tester, tailSilence);
        await tester.pumpAndSettle();

        expect(
          controller.incomingFileName,
          'multi_chunk_demo.bin',
          reason:
              'phase=${controller.phase}, decoded=${controller.framesDecoded}, '
              'failed=${controller.framesFailed}, err=${controller.lastFrameDecodeError}, '
              'status=${controller.statusMessage}',
        );
        expect(find.text('multi_chunk_demo.bin'), findsOneWidget);
        expect(find.text('0 / 80 B'), findsOneWidget);
        expect(find.text('0%'), findsOneWidget);
        expect(find.text('Chunks: 0/3'), findsOneWidget);

        // 2. Deliver CHUNK 0 -> 32 / 80 B = 40%
        await audio.activeSession!.pushWaveformInChunks(tester, frames[1]);
        await audio.activeSession!.pushWaveformInChunks(tester, tailSilence);
        await tester.pumpAndSettle();

        expect(find.text('32 / 80 B'), findsOneWidget);
        expect(find.text('40%'), findsOneWidget);
        expect(find.text('Chunks: 1/3'), findsOneWidget);

        // 3. Deliver duplicate CHUNK 0 + corrupted frame -> must NOT advance or abort
        await audio.activeSession!.pushWaveformInChunks(tester, frames[1]);
        await audio.activeSession!.pushWaveformInChunks(tester, tailSilence);
        await tester.pumpAndSettle();
        expect(find.text('32 / 80 B'), findsOneWidget);
        expect(controller.duplicatePacketsCount, 1);

        final badFrame = Float32List.fromList(frames[2]);
        for (int i = OfdmPreamble.preambleSamples; i < badFrame.length; i++) {
          badFrame[i] = 0.0;
        }
        await audio.activeSession!.pushWaveformInChunks(tester, badFrame);
        await audio.activeSession!.pushWaveformInChunks(tester, tailSilence);
        await tester.pumpAndSettle();
        expect(controller.framesFailed, 1);
        expect(controller.isListening, isTrue);

        // 4. Deliver valid CHUNK 1 (64 / 80 B = 80%) and CHUNK 2 (complete & save)
        await audio.activeSession!.pushWaveformInChunks(tester, frames[2]);
        await audio.activeSession!.pushWaveformInChunks(tester, tailSilence);
        await tester.pumpAndSettle();
        expect(find.text('64 / 80 B'), findsOneWidget);
        expect(find.text('80%'), findsOneWidget);

        await audio.activeSession!.pushWaveformInChunks(tester, frames[3]);
        await audio.activeSession!.pushWaveformInChunks(tester, tailSilence);
        // Allow async dart:io File write & session teardown to settle across zones.
        for (int i = 0; i < 40; i++) {
          if (controller.phase == AcousticReceivePhase.completed) break;
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(controller.phase, AcousticReceivePhase.completed);
        expect(controller.isListening, isFalse);
        expect(find.text('Verified'), findsOneWidget);
        expect(find.text('100%'), findsOneWidget);
        expect(find.text('80 / 80 B'), findsOneWidget);
        expect(find.text('SHA-256: $expectedShaHex'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('copy_saved_file_path_button')),
          findsOneWidget,
        );
        expect(audio.disposeCalls, 1);

        final savedPath = controller.savedFilePath!;
        expect(File(savedPath).existsSync(), isTrue);
        expect(File(savedPath).readAsBytesSync(), original);
        expect(find.text('Start Listening'), findsOneWidget);
      },
    );

    testWidgets(
      'handles incomplete Stop Listening and disposes capture cleanly when leaving HomeScreen',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final tempDir = Directory.systemTemp.createTempSync('chirpdrop_ui_stop_');
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });

        final audioServices = <_FakeUiAudioService>[];
        final controller = AcousticReceiveController(
          modem: modem,
          saveDirectoryResolver: () async => tempDir,
          audioServiceFactory: () {
            final svc = _FakeUiAudioService();
            audioServices.add(svc);
            return svc;
          },
        );

        await tester.pumpWidget(_wrapHome(controller));

        // Mobile requires switching bottom dock to File Transfer to reveal AcousticReceiveCard.
        await tester.tap(find.byKey(const ValueKey('bottom_nav_transfers')));
        await tester.pumpAndSettle();
        expect(find.text('Start Listening'), findsOneWidget);

        await tester.tap(find.text('Start Listening'));
        await tester.pumpAndSettle();
        final audio = audioServices.single;
        expect(audio.isCapturing, isTrue);

        // Send only META -> incomplete transfer
        final sender = FileTransferSenderSession.fromFileBytes(
          fileName: 'partial.bin',
          fileBytes: Uint8List(32),
          fileId: 404,
        );
        final metaWave = FileTransferCodec.encodeWirePacketToOfdmFrame(
          sender.drainOutgoingWirePackets().first,
          modem: modem,
        ).waveform;
        await audio.activeSession!.pushWaveformInChunks(tester, metaWave);
        await audio.activeSession!.pushWaveformInChunks(
          tester,
          Float32List(6000),
        );
        await tester.pumpAndSettle();

        expect(find.text('partial.bin'), findsOneWidget);
        await tester.tap(find.text('Stop Listening'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();

        expect(controller.phase, AcousticReceivePhase.idle);
        expect(controller.statusMessage, contains('incomplete transfer'));
        expect(audio.activeSession!.stopCalls, greaterThanOrEqualTo(1));
        expect(audio.disposeCalls, 1);
        expect(controller.savedFilePath, isNull);
        expect(tempDir.listSync(), isEmpty);

        // Start listening again, then unmount HomeScreen -> must clean up active capture
        await tester.tap(find.text('Start Listening'));
        await tester.pumpAndSettle();
        expect(audioServices.length, 2);
        expect(audioServices[1].isCapturing, isTrue);

        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();

        expect(audioServices[1].activeSession!.stopCalls, greaterThanOrEqualTo(1));
        expect(audioServices[1].disposeCalls, 1);
        controller.dispose();
      },
    );

    testWidgets(
      'displays microphone permission denial and SHA-256 verification failures cleanly',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final deniedController = AcousticReceiveController(
          modem: modem,
          audioServiceFactory: () => _FakeUiAudioService(grantPermission: false),
        );
        addTearDown(deniedController.dispose);

        await tester.pumpWidget(_wrapHome(deniedController));
        await tester.tap(find.byKey(const ValueKey('nav_rail_transfers')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Start Listening'));
        await tester.pumpAndSettle();

        expect(deniedController.phase, AcousticReceivePhase.error);
        expect(find.text('Failed'), findsOneWidget);
        expect(
          find.textContaining('Microphone permission is denied'),
          findsWidgets,
        );

        // Also verify SHA-256 mismatch rejection via forged META digest in UI
        final tempDir = Directory.systemTemp.createTempSync('chirpdrop_ui_badsha_');
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });
        final badShaServices = <_FakeUiAudioService>[];
        final shaController = AcousticReceiveController(
          modem: modem,
          saveDirectoryResolver: () async => tempDir,
          audioServiceFactory: () {
            final svc = _FakeUiAudioService();
            badShaServices.add(svc);
            return svc;
          },
        );
        addTearDown(shaController.dispose);

        await tester.pumpWidget(_wrapHome(shaController));
        await tester.tap(find.byKey(const ValueKey('nav_rail_transfers')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Start Listening'));
        await tester.pumpAndSettle();

        final payload = Uint8List.fromList(utf8.encode('1234567890123456'));
        final wrongHash = Uint8List.fromList(computeSha256(payload));
        wrongHash[0] ^= 0xFF;
        final forgedMeta = FileTransferMetadata(
          fileId: 555,
          fileName: 'forged.bin',
          totalSize: payload.length,
          chunkSize: 32,
          chunkCount: 1,
          sha256Digest: wrongHash,
        );
        final chunk = FileChunk(fileId: 555, sequenceNumber: 0, data: payload);

        final metaWave = FileTransferCodec.encodeWirePacketToOfdmFrame(
          FileTransferCodec.encodeMetaWirePacket(forgedMeta),
          modem: modem,
        ).waveform;
        final chunkWave = FileTransferCodec.encodeWirePacketToOfdmFrame(
          FileTransferCodec.encodeChunkWirePacket(chunk),
          modem: modem,
        ).waveform;
        final gap = Float32List(6000);

        await badShaServices.single.activeSession!.pushWaveformInChunks(
          tester,
          metaWave,
        );
        await badShaServices.single.activeSession!.pushWaveformInChunks(
          tester,
          gap,
        );
        await badShaServices.single.activeSession!.pushWaveformInChunks(
          tester,
          chunkWave,
        );
        await badShaServices.single.activeSession!.pushWaveformInChunks(
          tester,
          gap,
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();

        expect(
          shaController.phase,
          AcousticReceivePhase.error,
          reason:
              'decoded=${shaController.framesDecoded}, failed=${shaController.framesFailed}, '
              'err=${shaController.lastFrameDecodeError}, status=${shaController.statusMessage}',
        );
        expect(find.text('Failed'), findsOneWidget);
        expect(find.textContaining('SHA-256 verification failed'), findsWidgets);
        expect(tempDir.listSync(), isEmpty);
      },
    );

    testWidgets(
      'unexpected capture stream end preserves persisted resume state and caps progress until verified',
      (tester) async {
        final saveDir = Directory.systemTemp.createTempSync('chirpdrop_rx_drop_s_');
        final ckptDir = Directory.systemTemp.createTempSync('chirpdrop_rx_drop_c_');
        addTearDown(() {
          if (saveDir.existsSync()) saveDir.deleteSync(recursive: true);
          if (ckptDir.existsSync()) ckptDir.deleteSync(recursive: true);
        });

        final services = <_FakeUiAudioService>[];
        final store = TransferResumeStore(directory: ckptDir);
        final controller = AcousticReceiveController(
          modem: modem,
          saveDirectoryResolver: () async => saveDir,
          resumeStore: store,
          audioServiceFactory: () {
            final svc = _FakeUiAudioService();
            services.add(svc);
            return svc;
          },
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(_wrapHome(controller));
        final railFinder = find.byKey(const ValueKey('nav_rail_transfers'));
        await tester.tap(
          railFinder.evaluate().isNotEmpty
              ? railFinder
              : find.byKey(const ValueKey('bottom_nav_transfers')),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Start Listening'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Start Listening'));
        await tester.pumpAndSettle();

        final payload = Uint8List.fromList(List<int>.generate(60, (i) => i + 3));
        final sender = FileTransferSenderSession.fromFileBytes(
          fileName: 'stream_drop.bin',
          fileBytes: payload,
          fileId: 909,
          chunkSize: 32,
        );
        final wires = sender.drainOutgoingWirePackets();
        expect(wires.length, 3);
        final gap = Float32List(6000);

        await services.single.activeSession!.pushWaveformInChunks(
          tester,
          FileTransferCodec.encodeWirePacketToOfdmFrame(
            wires[0],
            modem: modem,
          ).waveform,
        );
        await services.single.activeSession!.pushWaveformInChunks(tester, gap);
        await services.single.activeSession!.pushWaveformInChunks(
          tester,
          FileTransferCodec.encodeWirePacketToOfdmFrame(
            wires[1],
            modem: modem,
          ).waveform,
        );
        await services.single.activeSession!.pushWaveformInChunks(tester, gap);
        await tester.pumpAndSettle();

        expect(controller.receivedChunks, 1);
        expect(controller.progress, lessThanOrEqualTo(0.95));

        await services.single.activeSession!.closeUnexpectedly();
        for (int i = 0; i < 30 && controller.isListening; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(controller.isListening, isFalse);
        expect(controller.phase, AcousticReceivePhase.interrupted);
        expect(controller.hasResumableTransfer, isTrue);
        expect(controller.canDiscardPartialTransfer, isTrue);
        expect(controller.remainingChunksCount, 1);
        expect(find.text('Interrupted'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('discard_partial_transfer_button')),
          findsOneWidget,
        );
      },
    );
  });
}
