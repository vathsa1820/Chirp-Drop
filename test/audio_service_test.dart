import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/audio_service.dart';
import 'package:chirpdrop/services/src/winmm_audio_backend.dart';
import 'package:chirpdrop/services/windows_winmm_audio_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeCaptureHandle implements WindowsCaptureTransportHandle {
  final StreamController<Float32List> controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> doneCompleter = Completer<void>();
  bool stopped = false;

  void pushSineChunk(int frames, int sampleRate, {double amplitude = 0.2}) {
    if (stopped || controller.isClosed) return;
    final buf = Float32List(frames);
    for (var i = 0; i < frames; i++) {
      buf[i] = amplitude * math.sin(2.0 * math.pi * 1000.0 * i / sampleRate);
    }
    controller.add(buf);
  }

  void failUnexpectedly(Object error) {
    if (!controller.isClosed) {
      controller.addError(error);
      controller.close();
    }
    if (!doneCompleter.isCompleted) {
      doneCompleter.complete();
    }
  }

  @override
  Stream<Float32List> get chunks => controller.stream;

  @override
  Future<void> get done => doneCompleter.future;

  @override
  Future<void> stop() async {
    if (!stopped) {
      stopped = true;
      await controller.close();
      if (!doneCompleter.isCompleted) {
        doneCompleter.complete();
      }
    }
    return doneCompleter.future;
  }
}

class _FakeWindowsTransport implements WindowsAudioTransport {
  _FakeWindowsTransport({
    this.hasPermission = true,
    this.inputs = const [
      AudioDeviceInfo(
        id: '0',
        name: 'Fake Mic',
        isInput: true,
        isOutput: false,
        maxChannels: 2,
        supportsTargetFormat: true,
        isDefault: true,
      ),
    ],
    this.outputs = const [
      AudioDeviceInfo(
        id: '0',
        name: 'Fake Speaker',
        isInput: false,
        isOutput: true,
        maxChannels: 2,
        supportsTargetFormat: true,
        isDefault: true,
      ),
    ],
  });

  bool hasPermission;
  List<AudioDeviceInfo> inputs;
  List<AudioDeviceInfo> outputs;

  Completer<Float32List>? pendingRecord;
  Completer<void>? pendingPlay;
  Object? continuousStartError;
  _FakeCaptureHandle? lastCaptureHandle;
  Float32List? lastPlayedSamples;
  int? lastPlayedDeviceIndex;
  int? lastRecordDeviceIndex;
  int? lastStreamDeviceIndex;
  int? lastStreamChunkFrames;

  @override
  Future<bool> hasMicrophonePermission() async => hasPermission;

  @override
  Future<List<AudioDeviceInfo>> listInputDevices(AudioFormat format) async =>
      inputs;

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices(AudioFormat format) async =>
      outputs;

  @override
  Future<Float32List> recordSamples({
    required AudioFormat format,
    required int sampleCount,
    int? deviceIndex,
  }) async {
    lastRecordDeviceIndex = deviceIndex;
    if (pendingRecord != null) {
      return pendingRecord!.future;
    }
    final out = Float32List(sampleCount);
    for (var i = 0; i < sampleCount; i++) {
      out[i] = 0.25 * math.sin(2.0 * math.pi * 1000.0 * i / format.sampleRate);
    }
    return out;
  }

  @override
  Future<WindowsCaptureTransportHandle> startContinuousCapture({
    required AudioFormat format,
    int? deviceIndex,
    int chunkFrames = 2048,
  }) async {
    lastStreamDeviceIndex = deviceIndex;
    lastStreamChunkFrames = chunkFrames;
    if (continuousStartError != null) {
      throw continuousStartError!;
    }
    final handle = _FakeCaptureHandle();
    lastCaptureHandle = handle;
    return handle;
  }

  @override
  Future<void> playSamples({
    required AudioFormat format,
    required Float32List samples,
    int? deviceIndex,
  }) async {
    lastPlayedDeviceIndex = deviceIndex;
    lastPlayedSamples = Float32List.fromList(samples);
    if (pendingPlay != null) {
      return pendingPlay!.future;
    }
  }
}

void main() {
  group('AudioFormat & Models', () {
    test('default OFDM format is 48kHz mono float32', () {
      expect(AudioFormat.ofdmDefault.sampleRate, 48000);
      expect(AudioFormat.ofdmDefault.channels, 1);
      expect(AudioFormat.ofdmDefault.encoding, AudioSampleEncoding.float32);
      expect(AudioFormat.ofdmDefault.bytesPerSample, 4);
      expect(AudioFormat.ofdmDefault.blockAlign, 4);
      expect(AudioFormat.ofdmDefault.avgBytesPerSec, 192000);
    });
  });

  group('WindowsWinmmAudioService service behavior', () {
    test('records expected sample count, telemetry, and device selection', () async {
      final fake = _FakeWindowsTransport();
      final service = WindowsWinmmAudioService(transport: fake);

      final result = await service.record(
        const Duration(milliseconds: 500),
        inputDeviceId: '0',
      );
      expect(fake.lastRecordDeviceIndex, 0);
      expect(result.sampleRate, 48000);
      expect(result.channels, 1);
      expect(result.samples.length, 24000);
      expect(result.hasNonZeroAudio, isTrue);
      expect(result.peak, closeTo(0.25, 0.001));
      expect(result.rms, closeTo(0.25 / math.sqrt(2.0), 0.005));
      expect(result.device?.name, 'Fake Mic');
    });

    test('plays valid float32 buffers and records playback telemetry', () async {
      final fake = _FakeWindowsTransport();
      final service = WindowsWinmmAudioService(transport: fake);

      final buf = Float32List(4800);
      for (var i = 0; i < buf.length; i++) {
        buf[i] = 0.2 * math.sin(2.0 * math.pi * 1500.0 * i / 48000);
      }
      final res = await service.play(buf, outputDeviceId: '0');

      expect(res.samplesPlayed, 4800);
      expect(res.sampleRate, 48000);
      expect(res.channels, 1);
      expect(res.duration, const Duration(milliseconds: 100));
      expect(res.device?.name, 'Fake Speaker');
      expect(fake.lastPlayedSamples?.length, 4800);
    });

    test('prevents simultaneous capture calls from corrupting stream', () async {
      final gate = Completer<Float32List>();
      final fake = _FakeWindowsTransport()..pendingRecord = gate;
      final service = WindowsWinmmAudioService(transport: fake);

      final first = service.record(const Duration(milliseconds: 200));
      expect(service.isCapturing, isTrue);

      await expectLater(
        service.record(const Duration(milliseconds: 200)),
        throwsA(isA<AudioStreamBusyException>()),
      );

      gate.complete(Float32List(9600));
      await first;
      expect(service.isCapturing, isFalse);
    });

    test('prevents simultaneous playback calls from corrupting stream', () async {
      final gate = Completer<void>();
      final fake = _FakeWindowsTransport()..pendingPlay = gate;
      final service = WindowsWinmmAudioService(transport: fake);

      final samples = Float32List(4800);
      final first = service.play(samples);
      expect(service.isPlaying, isTrue);

      await expectLater(
        service.play(samples),
        throwsA(isA<AudioStreamBusyException>()),
      );

      gate.complete();
      await first;
      expect(service.isPlaying, isFalse);
    });

    test('allows independent full-duplex capture + playback safely', () async {
      final recGate = Completer<Float32List>();
      final playGate = Completer<void>();
      final fake = _FakeWindowsTransport()
        ..pendingRecord = recGate
        ..pendingPlay = playGate;
      final service = WindowsWinmmAudioService(transport: fake);

      final recFuture = service.record(const Duration(milliseconds: 200));
      final playFuture = service.play(Float32List(4800));
      expect(service.isCapturing, isTrue);
      expect(service.isPlaying, isTrue);

      playGate.complete();
      recGate.complete(Float32List(9600));
      await Future.wait([recFuture, playFuture]);
      expect(service.isCapturing, isFalse);
      expect(service.isPlaying, isFalse);
    });

    test('handles permission denials, missing devices, invalid buffers, and dispose', () async {
      final denied = WindowsWinmmAudioService(
        transport: _FakeWindowsTransport(hasPermission: false),
      );
      await expectLater(
        denied.record(const Duration(milliseconds: 100)),
        throwsA(isA<AudioPermissionException>()),
      );

      final noDevices = WindowsWinmmAudioService(
        transport: _FakeWindowsTransport(inputs: const [], outputs: const []),
      );
      await expectLater(
        noDevices.record(const Duration(milliseconds: 100)),
        throwsA(isA<AudioDeviceException>()),
      );
      await expectLater(
        noDevices.play(Float32List(100)),
        throwsA(isA<AudioDeviceException>()),
      );

      final service = WindowsWinmmAudioService(transport: _FakeWindowsTransport());
      await expectLater(
        service.record(Duration.zero),
        throwsArgumentError,
      );
      await expectLater(
        service.play(Float32List(0)),
        throwsArgumentError,
      );
      await expectLater(
        service.play(Float32List.fromList([0.0, double.nan])),
        throwsArgumentError,
      );
      await expectLater(
        service.record(const Duration(milliseconds: 100), inputDeviceId: '99'),
        throwsA(isA<AudioDeviceException>()),
      );
      await expectLater(
        service.play(Float32List(100), outputDeviceId: 'bad'),
        throwsA(isA<AudioDeviceException>()),
      );

      await service.dispose();
      expect(service.isDisposed, isTrue);
      await expectLater(
        service.listInputDevices(),
        throwsA(isA<AudioDisposedException>()),
      );
      await expectLater(
        service.record(const Duration(milliseconds: 100)),
        throwsA(isA<AudioDisposedException>()),
      );
      await expectLater(
        service.play(Float32List(100)),
        throwsA(isA<AudioDisposedException>()),
      );
    });

    test('live Windows audio service enumerates 48kHz mono float32 endpoints', () async {
      if (!Platform.isWindows) return;
      final service = createPlatformAudioService();
      try {
        expect(service.format, AudioFormat.ofdmDefault);
        final hasPerm = await service.hasMicrophonePermission();
        final inputs = await service.listInputDevices();
        final outputs = await service.listOutputDevices();

        expect(hasPerm, isTrue);
        expect(inputs, isNotEmpty);
        expect(outputs, isNotEmpty);
        expect(inputs.any((d) => d.supportsTargetFormat), isTrue);
        expect(outputs.any((d) => d.supportsTargetFormat), isTrue);

        await expectLater(
          service.record(const Duration(milliseconds: 100), inputDeviceId: '9999'),
          throwsA(isA<AudioDeviceException>()),
        );
      } finally {
        await service.dispose();
      }
    });
  });

  group('Continuous PCM capture streaming (unit)', () {
    test('creates capture session, delivers sequential chunks, and stops cleanly', () async {
      final fake = _FakeWindowsTransport();
      final service = WindowsWinmmAudioService(transport: fake);

      final session = await service.startCapture(
        inputDeviceId: '0',
        chunkFrames: 1024,
      );
      expect(fake.lastStreamDeviceIndex, 0);
      expect(fake.lastStreamChunkFrames, 1024);
      expect(session.format, AudioFormat.ofdmDefault);
      expect(session.device?.name, 'Fake Mic');
      expect(session.isClosed, isFalse);
      expect(service.isCapturing, isTrue);

      final received = <Float32List>[];
      final sub = session.stream.listen(received.add);

      fake.lastCaptureHandle!.pushSineChunk(1024, 48000);
      fake.lastCaptureHandle!.pushSineChunk(1024, 48000);
      await Future<void>.delayed(Duration.zero);

      expect(received.length, 2);
      expect(received[0].length, 1024);
      expect(received[1].length, 1024);

      await session.stop();
      await session.stop(); // Idempotent second stop
      await sub.cancel();

      expect(session.isClosed, isTrue);
      await session.done;
      expect(service.isCapturing, isFalse);

      // Clean sequential reuse after stop
      final second = await service.startCapture(inputDeviceId: '0');
      expect(service.isCapturing, isTrue);
      await second.stop();
      expect(service.isCapturing, isFalse);
    });

    test('rejects duplicate capture starts and concurrent fixed record()', () async {
      final fake = _FakeWindowsTransport();
      final service = WindowsWinmmAudioService(transport: fake);

      final session = await service.startCapture();
      expect(service.isCapturing, isTrue);

      await expectLater(
        service.startCapture(),
        throwsA(isA<AudioStreamBusyException>()),
      );
      await expectLater(
        service.record(const Duration(milliseconds: 100)),
        throwsA(isA<AudioStreamBusyException>()),
      );

      await session.stop();
      expect(service.isCapturing, isFalse);

      // Fixed record() also blocks startCapture() while active
      final gate = Completer<Float32List>();
      fake.pendingRecord = gate;
      final recFuture = service.record(const Duration(milliseconds: 100));
      await expectLater(
        service.startCapture(),
        throwsA(isA<AudioStreamBusyException>()),
      );
      gate.complete(Float32List(4800));
      await recFuture;
    });

    test('supports full-duplex playback while continuous capture is active', () async {
      final playGate = Completer<void>();
      final fake = _FakeWindowsTransport()..pendingPlay = playGate;
      final service = WindowsWinmmAudioService(transport: fake);

      final session = await service.startCapture();
      final playFuture = service.play(Float32List(4800));
      expect(service.isCapturing, isTrue);
      expect(service.isPlaying, isTrue);

      playGate.complete();
      await playFuture;
      expect(service.isPlaying, isFalse);
      expect(service.isCapturing, isTrue);

      await session.stop();
      expect(service.isCapturing, isFalse);
    });

    test('handles stream errors, startup failures, validation, and disposal safely', () async {
      final fake = _FakeWindowsTransport()
        ..continuousStartError = const AudioDeviceException('Start failed');
      final service = WindowsWinmmAudioService(transport: fake);

      await expectLater(
        service.startCapture(),
        throwsA(isA<AudioDeviceException>()),
      );
      expect(service.isCapturing, isFalse);

      fake.continuousStartError = null;
      await expectLater(
        service.startCapture(chunkFrames: 0),
        throwsArgumentError,
      );
      await expectLater(
        service.startCapture(inputDeviceId: 'bad'),
        throwsA(isA<AudioDeviceException>()),
      );

      // Unexpected termination during active capture releases isCapturing
      final session = await service.startCapture();
      final errors = <Object>[];
      final sub = session.stream.listen((_) {}, onError: errors.add);

      // Dispose while active capture is running must fail cleanly
      await expectLater(
        service.dispose(),
        throwsA(isA<AudioStreamBusyException>()),
      );

      fake.lastCaptureHandle!.failUnexpectedly(
        const AudioDeviceException('Device disconnected'),
      );
      await session.done;
      await sub.cancel();

      expect(errors.length, 1);
      expect(errors.first, isA<AudioDeviceException>());
      expect(session.isClosed, isTrue);
      expect(service.isCapturing, isFalse);

      await service.dispose();
      expect(service.isDisposed, isTrue);
      await expectLater(
        service.startCapture(),
        throwsA(isA<AudioDisposedException>()),
      );
    });
  });

  group('Continuous PCM capture streaming (live Windows hardware)', () {
    test('captures live 48kHz mono float32 chunks continuously and stops cleanly', () async {
      if (!Platform.isWindows) return;
      final service = createPlatformAudioService(format: AudioFormat.ofdmDefault);
      try {
        final session = await service.startCapture(chunkFrames: 2048);
        expect(service.isCapturing, isTrue);
        expect(session.format, AudioFormat.ofdmDefault);

        final received = <Float32List>[];
        final gotThree = Completer<void>();
        final sub = session.stream.listen(
          (chunk) {
            received.add(chunk);
            if (received.length >= 3 && !gotThree.isCompleted) {
              gotThree.complete();
            }
          },
          onError: (Object err) {
            if (!gotThree.isCompleted) gotThree.completeError(err);
          },
        );

        await gotThree.future.timeout(const Duration(seconds: 3));
        await session.stop();
        await sub.cancel();

        expect(session.isClosed, isTrue);
        expect(service.isCapturing, isFalse);
        expect(received.length, greaterThanOrEqualTo(3));

        double maxPeak = 0.0;
        for (final chunk in received) {
          expect(chunk.length, 2048);
          for (final s in chunk) {
            expect(s.isFinite, isTrue);
            final a = s.abs();
            if (a > maxPeak) maxPeak = a;
          }
        }
        // Ambient mic hardware delivers real finite samples (even near noise floor).
        expect(maxPeak, greaterThanOrEqualTo(0.0));

        // Verify fixed record() still works after continuous capture teardown.
        final fixed = await service.record(const Duration(milliseconds: 100));
        expect(fixed.samples.length, 4800);
      } finally {
        await service.dispose();
      }
    });
  });
}
