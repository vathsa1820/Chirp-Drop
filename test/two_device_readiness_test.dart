import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/models/home_models.dart';
import 'package:chirpdrop/screens/chat_screen.dart';
import 'package:chirpdrop/screens/home_screen.dart';
import 'package:chirpdrop/services/audio_device_selection.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/live_ofdm_receiver_coordinator.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/transfer/acoustic_receive_controller.dart';
import 'package:chirpdrop/services/transfer/acoustic_send_controller.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:chirpdrop/theme/chirpdrop_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _StubCaptureSession implements AudioCaptureSession {
  _StubCaptureSession({this.device});

  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  @override
  final AudioDeviceInfo? device;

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

class _StubAudioService implements AudioIoService {
  final List<AudioDeviceInfo> inputs = const [
    AudioDeviceInfo(
      id: '0',
      name: 'Microphone Array (AMD)',
      isInput: true,
      isOutput: false,
      maxChannels: 1,
      supportsTargetFormat: true,
      isDefault: true,
    ),
    AudioDeviceInfo(
      id: '1',
      name: 'USB Studio Mic',
      isInput: true,
      isOutput: false,
      maxChannels: 1,
      supportsTargetFormat: true,
      isDefault: false,
    ),
  ];

  final List<AudioDeviceInfo> outputs = const [
    AudioDeviceInfo(
      id: '0',
      name: 'Speaker (Realtek(R) Audio)',
      isInput: false,
      isOutput: true,
      maxChannels: 2,
      supportsTargetFormat: true,
      isDefault: true,
    ),
    AudioDeviceInfo(
      id: '1',
      name: 'External Desk Speaker',
      isInput: false,
      isOutput: true,
      maxChannels: 2,
      supportsTargetFormat: true,
      isDefault: false,
    ),
  ];
  final List<Float32List> playedBuffers = <Float32List>[];
  int startCaptureCalls = 0;
  int disposeCalls = 0;
  bool _isDisposed = false;

  @override
  AudioFormat get format => AudioFormat.ofdmDefault;

  @override
  bool get isCapturing => false;

  @override
  bool get isPlaying => false;

  @override
  bool get isDisposed => _isDisposed;

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async => inputs;

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async => outputs;

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    playedBuffers.add(Float32List.fromList(samples));
    return AudioPlaybackResult(
      samplesPlayed: samples.length,
      sampleRate: format.sampleRate,
      channels: format.channels,
      duration: Duration(
        microseconds: (samples.length * 1e6 / format.sampleRate).round(),
      ),
    );
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    startCaptureCalls++;
    AudioDeviceInfo selected = inputs.first;
    for (final dev in inputs) {
      if (dev.id == inputDeviceId) {
        selected = dev;
        break;
      }
    }
    return _StubCaptureSession(device: selected);
  }

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) {
    throw UnimplementedError();
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    _isDisposed = true;
  }
}

/// Simulates a realistic second-computer wireless acoustic channel:
/// frequency shift (independent oscillators) + 2-tap multipath + attenuation + AWGN.
Float32List _simulateTwoPcAcousticChannel(
  Float32List clean, {
  required double cfoHz,
  double gain = 0.55,
  int echoDelaySamples = 180,
  double echoGain = 0.25,
  int seed = 42,
}) {
  final shifted = const OfdmCfoEstimator().correctCfo(clean, -cfoHz);
  final out = Float32List(shifted.length);
  final rng = math.Random(seed);
  for (int i = 0; i < shifted.length; i++) {
    final direct = gain * shifted[i];
    final echo =
        i >= echoDelaySamples ? gain * echoGain * shifted[i - echoDelaySamples] : 0.0;
    // Box-Muller additive white Gaussian noise (~28 dB SNR relative to burst)
    final u1 = math.max(1e-12, rng.nextDouble());
    final u2 = rng.nextDouble();
    final gauss = math.sqrt(-2.0 * math.log(u1)) * math.cos(2.0 * math.pi * u2);
    out[i] = (direct + echo + 0.008 * gauss).clamp(-1.0, 1.0);
  }
  return out;
}

void main() {
  group('Two-Computer Compatibility & Resource Coexistence', () {
    test('AudioDeviceSelection refreshes endpoints cleanly and disposes probe service', () async {
      final created = <_StubAudioService>[];
      final sel = AudioDeviceSelection(
        audioServiceFactory: () {
          final svc = _StubAudioService();
          created.add(svc);
          return svc;
        },
      );
      addTearDown(sel.dispose);

      await sel.refreshDevices();
      expect(sel.micPermissionGranted, isTrue);
      expect(sel.inputDevices.length, 2);
      expect(sel.outputDevices.length, 2);
      expect(created.single.disposeCalls, 1);

      sel.setInputDeviceId('1');
      sel.setOutputDeviceId('1');
      expect(sel.inputDeviceLabel, contains('USB Studio Mic'));
      expect(sel.outputDeviceLabel, contains('External Desk Speaker'));
    });

    test('AcousticSendController and AcousticReceiveController enforce mutual exclusion', () async {
      final sendAudio = _StubAudioService();
      final sendCtrl = AcousticSendController(
        audioServiceFactory: () => sendAudio,
        isExternalTxBusy: () => true,
      );
      addTearDown(sendCtrl.dispose);

      final txAllowed = await sendCtrl.sendBytes(
        fileName: 'blocked.bin',
        bytes: Uint8List.fromList([1, 2, 3]),
      );
      expect(txAllowed, isFalse);
      expect(sendCtrl.phase, AcousticSendPhase.error);
      expect(sendCtrl.errorMessage, contains('GGWave'));
      expect(sendAudio.playedBuffers, isEmpty);

      final rxAudio = _StubAudioService();
      final rxCtrl = AcousticReceiveController(
        audioServiceFactory: () => rxAudio,
        isExternalRxBusy: () => true,
      );
      addTearDown(rxCtrl.dispose);

      await rxCtrl.startListening();
      expect(rxCtrl.phase, AcousticReceivePhase.error);
      expect(rxCtrl.lastErrorMessage, contains('GGWave'));
      expect(rxAudio.startCaptureCalls, 0);
    });

    testWidgets('AudioDeviceDialog propagates mic/speaker choice to ChatScreen controllers', (
      tester,
    ) async {
      final stubAudio = _StubAudioService();
      final selection = AudioDeviceSelection(
        audioServiceFactory: () => stubAudio,
      );
      final sendCtrl = AcousticSendController(
        audioServiceFactory: () => _StubAudioService(),
        filePicker: () async => null,
      );
      final textCtrl = AcousticTextController(
        codec: NativeGgwaveCodec(),
        audioServiceFactory: () => _StubAudioService(),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: ChatScreen(
            conversation: const ConversationPreview(
              id: 'test_two_device_peer',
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
            deviceSelection: selection,
            sendController: sendCtrl,
            textController: textCtrl,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey('chat_audio_device_settings_button')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Acoustic Audio Devices (48 kHz)'), findsOneWidget);
      await tester.ensureVisible(find.text('[1] External Desk Speaker'));
      await tester.tap(find.text('[1] External Desk Speaker'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('[1] USB Studio Mic'));
      await tester.tap(find.text('[1] USB Studio Mic'));
      await tester.pumpAndSettle();

      expect(sendCtrl.outputDeviceId, equals('1'));
      expect(textCtrl.outputDeviceId, equals('1'));
      expect(textCtrl.inputDeviceId, equals('1'));

      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      selection.dispose();
      sendCtrl.dispose();
      textCtrl.dispose();
    });

    test('Multi-chunk OFDM transfer survives two-PC crystal CFO (+4.2 Hz) & multipath', () async {
      final payload = Uint8List.fromList(
        List<int>.generate(96, (i) => (i * 19 + 7) & 0xFF), // META + 3 chunks
      );
      final expectedSha = computeSha256Hex(payload);
      final txAudio = _StubAudioService();
      final sender = AcousticSendController(
        requireAck: false,
        audioServiceFactory: () => txAudio,
      );
      addTearDown(sender.dispose);

      expect(sender.preSilenceSeconds, greaterThanOrEqualTo(0.60));
      expect(sender.chunkLeadSilenceSeconds, greaterThanOrEqualTo(0.30));

      final sentOk = await sender.sendBytes(
        fileName: 'two_pc_test.bin',
        bytes: payload,
        fileId: 5050,
      );
      expect(sentOk, isTrue);
      // 1 META + 3 CHUNK waveforms played cleanly with chunk wake-up silence.
      expect(txAudio.playedBuffers.length, 4);

      final capture = _StubCaptureSession();
      final coordinator = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: null, // full blind receiver mode
      );
      final rxSession = FileTransferReceiverSession();

      final completer = Completer<CompletedFileTransfer>();
      final sub = coordinator.events.listen((evt) {
        if (evt is OfdmFrameDecodedEvent) {
          final pdu = FileTransferCodec.decodeTransferWirePacket(
            evt.result.wireBytes,
          );
          final res = rxSession.ingestValidatedPdu(pdu);
          if (res.isCompleteAndVerified &&
              rxSession.completedTransfer != null &&
              !completer.isCompleted) {
            completer.complete(rxSession.completedTransfer!);
          }
        }
      });

      await coordinator.start(capture);

      // Stream each transmitted frame through an independent +4.2 Hz CFO + multipath channel.
      for (int idx = 0; idx < txAudio.playedBuffers.length; idx++) {
        final impaired = _simulateTwoPcAcousticChannel(
          txAudio.playedBuffers[idx],
          cfoHz: 4.2,
          seed: 100 + idx,
        );
        for (int off = 0; off < impaired.length; off += 2048) {
          final end = math.min(off + 2048, impaired.length);
          capture.emitChunk(impaired.sublist(off, end));
          await Future<void>.delayed(Duration.zero);
        }
      }
      // Post-burst quiet flush for final chunk tail.
      capture.emitChunk(Float32List(OfdmConfig.symbolSamples * 3));
      final completed = await completer.future.timeout(
        const Duration(seconds: 10),
      );

      expect(completed.bytes, equals(payload));
      expect(completed.metadata.fileName, equals('two_pc_test.bin'));
      expect(computeSha256Hex(completed.bytes), equals(expectedSha));

      await sub.cancel();
      await coordinator.stop(stopCaptureSession: true);
    });

    testWidgets('HomeScreen blocks File Listen when embedded ChatScreen is listening for Text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // HomeScreen builds cleanly and accepts external receiveController for test verification.
      final rxCtrl = AcousticReceiveController(
        audioServiceFactory: () => _StubAudioService(),
        isExternalRxBusy: () => true,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ChirpDropTheme.dark,
          home: HomeScreen(receiveController: rxCtrl),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('nav_rail_transfers')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start Listening'));
      await tester.pumpAndSettle();

      expect(rxCtrl.phase, AcousticReceivePhase.error);
      expect(rxCtrl.lastErrorMessage, contains('GGWave'));

      await tester.pumpWidget(const SizedBox.shrink());
      rxCtrl.dispose();
    });
  });
}
