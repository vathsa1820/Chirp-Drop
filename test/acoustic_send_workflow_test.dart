import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/models/home_models.dart';
import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeTxAudioService implements AudioIoService {
  _FakeTxAudioService({this.playError});

  final Object? playError;
  final List<Float32List> playedBuffers = <Float32List>[];
  final List<Completer<void>> playGates = <Completer<void>>[];
  bool gateEachPlay = false;

  bool _isPlaying = false;
  bool _disposed = false;
  int disposeCalls = 0;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => false;

  @override
  bool get isPlaying => _isPlaying;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    if (_disposed) {
      throw const AudioDisposedException('Already disposed.');
    }
    if (playError != null) {
      throw playError!;
    }
    _isPlaying = true;
    try {
      playedBuffers.add(Float32List.fromList(samples));
      if (gateEachPlay) {
        final c = Completer<void>();
        playGates.add(c);
        await c.future;
      }
      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: Duration(
          microseconds: (samples.length * 1e6 / format.sampleRate).round(),
        ),
      );
    } finally {
      _isPlaying = false;
    }
  }

  @override
  Future<void> dispose() async {
    if (_isPlaying) {
      throw const AudioStreamBusyException('Dispose called while still playing!');
    }
    disposeCalls++;
    _disposed = true;
  }

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => const [];

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => const [];

  @override
  Future<AudioCaptureResult> record(Duration duration, {String? inputDeviceId}) {
    throw UnimplementedError();
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) {
    throw UnimplementedError();
  }
}

void main() {
  final modem = OfdmIntegratedModem();

  group('AcousticSendController packetization, ordering & edge cases', () {
    test('transmits empty 0-byte, small <=32B, and multi-chunk binary files with META first', () async {
      final sizes = <int>[0, 17, 80];

      for (final size in sizes) {
        final audio = _FakeTxAudioService();
        final data = Uint8List.fromList(
          List<int>.generate(size, (i) => (i * 59 + 7) & 0xFF),
        );
        if (size > 0) {
          data[0] = 0x00;
          data[size - 1] = 0xFF;
        }

        final ctrl = AcousticSendController(
          modem: modem,
          requireAck: false,
          audioServiceFactory: () => audio,
          preSilenceSeconds: 0.05,
          interFrameSilenceSeconds: 0.10,
          postSilenceSeconds: 0.10,
        );
        addTearDown(ctrl.dispose);

        final ok = await ctrl.sendBytes(
          fileName: 'sample_$size.bin',
          bytes: data,
          fileId: 1000 + size,
        );

        expect(ok, isTrue, reason: 'size=$size error=${ctrl.errorMessage}');
        expect(ctrl.phase, AcousticSendPhase.completed);
        expect(ctrl.progress, 1.0);
        expect(ctrl.bytesSent, size);
        expect(ctrl.totalBytes, size);
        expect(audio.disposeCalls, 1);

        final expectedChunks = size == 0 ? 0 : (size + 31) ~/ 32;
        expect(ctrl.totalChunks, expectedChunks);
        expect(audio.playedBuffers.length, 1 + expectedChunks);

        // Verify non-clipping, finite samples & decode every played buffer in exact order!
        final rxSession = FileTransferReceiverSession(expectedFileId: 1000 + size);
        for (int idx = 0; idx < audio.playedBuffers.length; idx++) {
          final buf = audio.playedBuffers[idx];
          for (final s in buf) {
            expect(s.isFinite, isTrue);
            expect(s.abs(), lessThanOrEqualTo(0.50001));
          }
          final decoded = modem.decodeFrame(buf);
          final pdu = FileTransferCodec.decodeTransferWirePacket(decoded.wireBytes);
          if (idx == 0) {
            expect(pdu, isA<MetaTransferPdu>());
          } else {
            expect(pdu, isA<ChunkTransferPdu>());
            expect((pdu as ChunkTransferPdu).chunk.sequenceNumber, idx - 1);
          }
          rxSession.ingestValidatedPdu(pdu);
        }

        expect(rxSession.isCompleteAndVerified, isTrue);
        expect(rxSession.completedTransfer!.bytes, data);
      }
    });

    test('prevents overlapping transmissions and handles cancellation/errors safely', () async {
      final gatedAudio = _FakeTxAudioService()..gateEachPlay = true;
      final ctrl = AcousticSendController(
        modem: modem,
        requireAck: false,
        audioServiceFactory: () => gatedAudio,
      );
      addTearDown(ctrl.dispose);

      final sendFut = ctrl.sendBytes(
        fileName: 'multi.bin',
        bytes: Uint8List(64),
        fileId: 333,
      );
      // Let send reach first audio.play() gate (META frame)
      for (int i = 0; i < 10 && gatedAudio.playGates.isEmpty; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(ctrl.isBusy, isTrue);
      expect(gatedAudio.playGates.length, 1);

      // Concurrent send must be rejected cleanly
      final secondOk = await ctrl.sendBytes(
        fileName: 'overlap.bin',
        bytes: Uint8List(16),
      );
      expect(secondOk, isFalse);

      // Cancel mid-transmission, then release active play gate
      final cancelFut = ctrl.cancel();
      expect(ctrl.phase, AcousticSendPhase.cancelled);
      gatedAudio.playGates.first.complete();
      await cancelFut;
      expect(await sendFut, isFalse);
      // Only META was played; remaining 2 CHUNKs must NOT play after cancellation!
      expect(gatedAudio.playedBuffers.length, 1);
      expect(gatedAudio.disposeCalls, 1);

      // Audio playback failure reports error cleanly
      final badAudio = _FakeTxAudioService(
        playError: const AudioDeviceException('Speaker disconnected'),
      );
      final errCtrl = AcousticSendController(
        modem: modem,
        requireAck: false,
        audioServiceFactory: () => badAudio,
      );
      addTearDown(errCtrl.dispose);
      final errOk = await errCtrl.sendBytes(
        fileName: 'fail.bin',
        bytes: Uint8List(10),
      );
      expect(errOk, isFalse);
      expect(errCtrl.phase, AcousticSendPhase.error);
      expect(errCtrl.errorMessage, contains('Speaker disconnected'));
      expect(badAudio.disposeCalls, 1);
    });
  });

  group('ChatScreen Acoustic File Send UI Integration', () {
    testWidgets(
      'selects real file from ChatScreen tray, shows progressive send status, and allows cancellation',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final tempDir = Directory.systemTemp.createTempSync('chirpdrop_ui_tx_');
        addTearDown(() {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        });
        final testFile = File('${tempDir.path}${Platform.pathSeparator}payload_80b.bin');
        final data = Uint8List.fromList(List<int>.generate(80, (i) => i & 0xFF));
        testFile.writeAsBytesSync(data);

        final audioServices = <_FakeTxAudioService>[];
        final sendCtrl = AcousticSendController(
          modem: modem,
          requireAck: false,
          filePicker: () async => testFile.path,
          preSilenceSeconds: 0.05,
          interFrameSilenceSeconds: 0.05,
          postSilenceSeconds: 0.05,
          audioServiceFactory: () {
            final svc = _FakeTxAudioService()..gateEachPlay = true;
            audioServices.add(svc);
            return svc;
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: ChirpDropTheme.dark,
            home: ChatScreen(
              conversation: const ConversationPreview(
                id: 'test_peer',
                senderName: 'Test Peer',
                deviceName: 'Offline Acoustic',
                initials: 'TP',
                timeLabel: 'Now',
                lastMessage: '',
                isOutgoing: false,
                unreadCount: 0,
                isOnline: true,
                deviceKind: DeviceKind.laptop,
                gradientColors: [Color(0xFF7FA6DC), Color(0xFF4F66A3)],
              ),
              onBack: () {},
              sendController: sendCtrl,
            ),
          ),
        );

        await tester.tap(find.byIcon(Icons.attach_file_rounded));
        await tester.pumpAndSettle();
        expect(find.text('Send File'), findsOneWidget);

        await tester.tap(find.text('Send File'));
        await tester.pump();

        for (int i = 0; i < 15 && audioServices.isEmpty; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        expect(audioServices.length, 1);
        final audio = audioServices.single;
        for (int i = 0; i < 15 && audio.playGates.isEmpty; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }

        // Frame 0: META in flight -> 0 / 80 B (0%)
        await tester.pump();
        expect(
          sendCtrl.phase,
          AcousticSendPhase.transmitting,
          reason:
              'file=${sendCtrl.fileName}, err=${sendCtrl.errorMessage}, status=${sendCtrl.statusMessage}',
        );
        expect(find.text('payload_80b.bin'), findsOneWidget);
        expect(find.text('0 / 80 B'), findsOneWidget);
        expect(find.text('0%'), findsOneWidget);
        expect(find.text('Cancel Send'), findsOneWidget);

        // Complete META, pause on CHUNK 0
        audio.playGates[0].complete();
        for (int i = 0; i < 15 && audio.playGates.length < 2; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        expect(find.text('Chunks: 0/3 • META: sent'), findsOneWidget);

        // Complete CHUNK 0 -> 32 / 80 B (40%), pause on CHUNK 1
        audio.playGates[1].complete();
        for (int i = 0; i < 15 && audio.playGates.length < 3; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        expect(find.text('32 / 80 B'), findsOneWidget);
        expect(find.text('40%'), findsOneWidget);
        expect(find.text('Chunks: 1/3 • META: sent'), findsOneWidget);

        // Complete CHUNK 1 & CHUNK 2 -> 80 / 80 B (100%, Sent)
        audio.playGates[2].complete();
        for (int i = 0; i < 15 && audio.playGates.length < 4; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        audio.playGates[3].complete();
        for (int i = 0; i < 15 && sendCtrl.phase != AcousticSendPhase.completed; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(sendCtrl.phase, AcousticSendPhase.completed);
        expect(find.text('Sent'), findsOneWidget);
        expect(find.text('100%'), findsOneWidget);
        expect(find.text('80 / 80 B'), findsOneWidget);
        expect(find.textContaining('OFDM Audio • 3 chunk(s)'), findsOneWidget);
        expect(audio.disposeCalls, 1);

        // Now start another send and test UI Cancel button
        await tester.tap(find.byIcon(Icons.attach_file_rounded));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Send File'));
        await tester.pump();
        for (int i = 0; i < 15 && audioServices.length < 2; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        final audio2 = audioServices[1];
        for (int i = 0; i < 15 && audio2.playGates.isEmpty; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }

        await tester.tap(find.text('Cancel Send'));
        audio2.playGates[0].complete();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pumpAndSettle();

        expect(sendCtrl.phase, AcousticSendPhase.cancelled);
        expect(find.text('Cancelled'), findsOneWidget);
        expect(audio2.playedBuffers.length, 1);
        expect(audio2.disposeCalls, 1);
      },
    );
  });
}
