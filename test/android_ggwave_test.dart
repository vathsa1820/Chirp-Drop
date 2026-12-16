import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/android_audio_service.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/ggwave/ggwave.dart';
import 'package:chirpdrop/services/src/android_audio_backend.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _LoopbackAndroidAudioHost {
  _LoopbackAndroidAudioHost() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methodChannel, _onMethodCall);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
          eventChannel,
          MockStreamHandler.inline(
            onListen: (arguments, events) {
              streamEvents = events;
            },
            onCancel: (arguments) {
              streamEvents = null;
            },
          ),
        );
  }

  final MethodChannel methodChannel = const MethodChannel(
    'chirpdrop/android_audio',
  );
  final EventChannel eventChannel = const EventChannel(
    'chirpdrop/android_audio_stream',
  );

  MockStreamHandlerEventSink? streamEvents;
  int disposeCalls = 0;
  bool capturing = false;
  final List<Float32List> playedWaveforms = <Float32List>[];

  Future<Object?> _onMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'hasMicrophonePermission':
        return true;

      case 'listInputDevices':
        return const <Map<String, Object?>>[
          <String, Object?>{
            'id': '7',
            'name': 'Built-in Mic',
            'isInput': true,
            'isOutput': false,
            'maxChannels': 1,
            'supportsTargetFormat': true,
            'isDefault': true,
          },
        ];

      case 'listOutputDevices':
        return const <Map<String, Object?>>[
          <String, Object?>{
            'id': '3',
            'name': 'Phone Speaker',
            'isInput': false,
            'isOutput': true,
            'maxChannels': 2,
            'supportsTargetFormat': true,
            'isDefault': true,
          },
        ];

      case 'startCapture':
        capturing = true;
        return null;

      case 'stopCapture':
        capturing = false;
        streamEvents?.endOfStream();
        return null;

      case 'play':
        final args = Map<Object?, Object?>.from(call.arguments as Map);
        final raw = args['pcmFloatBytes'] as Uint8List;
        playedWaveforms.add(littleEndianBytesToFloat32(raw));
        return null;

      case 'dispose':
        // Matches updated AndroidAudioPlugin: transient Dart service dispose
        // keeps the Activity channel alive for subsequent TX/RX operations.
        disposeCalls++;
        return null;

      default:
        throw MissingPluginException(call.method);
    }
  }

  void pushCapturedSamples(Float32List samples) {
    streamEvents?.success(float32ToLittleEndianBytes(samples));
  }

  void tearDown() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methodChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(eventChannel, null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('GGWave platform library selection', () {
    test('resolves platform-specific candidate lists accurately', () {
      final androidCandidates = GgwaveNativeBindings.libraryCandidatesFor(
        operatingSystem: 'android',
        executablePath: '/data/app/chirpdrop/lib/arm64/app_process64',
        currentDirectory: '/',
      );
      expect(androidCandidates.first, 'libggwave.so');
      expect(androidCandidates, contains('/data/app/chirpdrop/lib/arm64/libggwave.so'));

      final windowsCandidates = GgwaveNativeBindings.libraryCandidatesFor(
        operatingSystem: 'windows',
        executablePath: r'C:\app\chirpdrop.exe',
        currentDirectory: r'C:\src\ChirpDrop2',
      );
      expect(windowsCandidates.first, r'C:\app\ggwave.dll');
      expect(windowsCandidates.last, 'ggwave.dll');
      expect(
        windowsCandidates.any((c) => c.endsWith(r'Release\ggwave.dll')),
        isTrue,
      );

      final linuxCandidates = GgwaveNativeBindings.libraryCandidatesFor(
        operatingSystem: 'linux',
        executablePath: '/opt/chirpdrop/chirpdrop',
        currentDirectory: '/opt/chirpdrop',
      );
      expect(linuxCandidates, contains('/opt/chirpdrop/lib/libggwave.so'));
      expect(linuxCandidates.last, 'libggwave.so');

      expect(
        GgwaveNativeBindings.libraryCandidatesFor(operatingSystem: 'macos'),
        contains('libggwave.dylib'),
      );
      expect(
        GgwaveNativeBindings.libraryCandidatesFor(operatingSystem: 'ios'),
        contains('libggwave.dylib'),
      );
      expect(
        GgwaveNativeBindings.libraryCandidatesFor(operatingSystem: 'fuchsia'),
        isEmpty,
      );
    });

    test('openDynamicLibraryForPlatform selects first loadable candidate and fails cleanly when missing', () {
      final attempted = <String>[];
      final dummyLib = DynamicLibrary.process();

      // Android skips non-existent path candidate and loads libggwave.so.
      final androidLib = GgwaveNativeBindings.openDynamicLibraryForPlatform(
        operatingSystem: 'android',
        executablePath: '/data/local/tmp/runner',
        currentDirectory: '/data/local/tmp',
        fileExists: (_) => false,
        openByPath: (path) {
          attempted.add(path);
          if (path == 'libggwave.so') {
            return dummyLib;
          }
          throw ArgumentError('Unexpected library path: $path');
        },
      );
      expect(identical(androidLib, dummyLib), isTrue);
      expect(attempted, equals(const <String>['libggwave.so']));

      // Unsupported OS throws GgwaveUnavailableException cleanly.
      expect(
        () => GgwaveNativeBindings.openDynamicLibraryForPlatform(
          operatingSystem: 'fuchsia',
          openByPath: (_) => dummyLib,
        ),
        throwsA(isA<GgwaveUnavailableException>()),
      );

      // Invalid explicit library path throws GgwaveUnavailableException.
      expect(
        () => GgwaveNativeBindings.openDynamicLibraryForPlatform(
          explicitPath: '/missing/libggwave.so',
          openByPath: (_) => throw ArgumentError('not found'),
        ),
        throwsA(isA<GgwaveUnavailableException>()),
      );
    });
  });

  group('GGWave native initialization, encode/decode & cleanup', () {
    final codec = NativeGgwaveCodec();

    test('frees TX instances cleanly across repeated encodes beyond GGWAVE_MAX_INSTANCES', () {
      // Upstream GGWAVE_MAX_INSTANCES is 4; encoding 10 consecutive messages proves
      // native TX instances and heap buffers are freed reliably every call.
      for (int i = 0; i < 10; i++) {
        final text = 'Seq #$i • UTF-8 Ω 🚀';
        final pcm = codec.encodeText(text);
        expect(pcm.isNotEmpty, isTrue);

        final rx = codec.createReceiver();
        try {
          final silence = Float32List(GgwaveConfig.samplesPerFrame * 6);
          final combined = Float32List(pcm.length + silence.length)
            ..setAll(0, pcm);
          expect(rx.feedFloat32(combined), equals(<String>[text]));
        } finally {
          rx.close();
          rx.close(); // idempotent close
          expect(rx.isClosed, isTrue);
          expect(() => rx.feedFloat32(Float32List(16)), throwsA(isA<GgwaveException>()));
        }
      }
    });

    test('respects 140-byte UTF-8 boundary identically (140 passes, 141 throws)', () {
      final exact140 = 'a' * 136 + '🚀'; // 136 + 4 = 140 UTF-8 bytes
      expect(utf8.encode(exact140).length, 140);
      final pcm = codec.encodeText(exact140);

      final rx = codec.createReceiver();
      try {
        final padded = Float32List(pcm.length + GgwaveConfig.samplesPerFrame * 6)
          ..setAll(0, pcm);
        expect(rx.feedFloat32(padded), equals(<String>[exact140]));
      } finally {
        rx.close();
      }

      expect(
        () => codec.encodeText('${exact140}b'),
        throwsA(isA<GgwavePayloadTooLargeException>()),
      );
    });
  });

  group('AndroidAudioService + AcousticTextController GGWave integration', () {
    test('transmits & receives UTF-8 text via AndroidAudioService across dispose cycles', () async {
      final host = _LoopbackAndroidAudioHost();
      addTearDown(host.tearDown);

      final codec = NativeGgwaveCodec();
      final controller = AcousticTextController(
        codec: codec,
        audioServiceFactory: () => AndroidAudioService(format: AudioFormat.ofdmDefault),
        preSilenceSeconds: 0.0,
        postSilenceSeconds: 0.25,
        captureChunkFrames: 2048,
      );
      addTearDown(controller.dispose);

      // 1. Transmit two messages sequentially; transient AndroidAudioService.dispose()
      // after the first message must not prevent the second send or RX listen.
      const msg1 = 'ChirpDrop Android GGWave 🚀';
      const msg2 = 'Second UTF-8 Café €';
      final res1 = await controller.sendText(msg1);
      final res2 = await controller.sendText(msg2);

      expect(res1.succeeded, isTrue);
      expect(res2.succeeded, isTrue);
      expect(host.playedWaveforms.length, 2);
      expect(host.disposeCalls, 2);

      // 2. Start continuous Android listening & loop back the played float32 waveforms.
      final received = <String>[];
      final doneCompleter = Completer<void>();
      final sub = controller.receivedMessages.listen((evt) {
        received.add(evt.text);
        if (received.length == 2 && !doneCompleter.isCompleted) {
          doneCompleter.complete();
        }
      });
      addTearDown(sub.cancel);

      final started = await controller.startListening();
      expect(started, isTrue);
      expect(controller.isListening, isTrue);
      expect(controller.inputDeviceName, 'Built-in Mic');

      for (final waveform in host.playedWaveforms) {
        for (int off = 0; off < waveform.length; off += 2048) {
          final end = math.min(off + 2048, waveform.length);
          host.pushCapturedSamples(
            Float32List.sublistView(waveform, off, end),
          );
          await Future<void>.delayed(Duration.zero);
        }
      }
      await doneCompleter.future.timeout(const Duration(seconds: 3));

      expect(received, equals(<String>[msg1, msg2]));
      expect(controller.corruptedFrameCount, 0);

      await controller.stopListening();
      expect(controller.isListening, isFalse);
      expect(host.capturing, isFalse);
    });
  });
}
