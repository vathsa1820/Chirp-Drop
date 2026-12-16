import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/android_audio_service.dart';
import 'package:chirpdrop/services/audio_models.dart';
import 'package:chirpdrop/services/live_ofdm_receiver_coordinator.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:chirpdrop/services/src/android_audio_backend.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _MockAndroidPlatformChannelHost {
  _MockAndroidPlatformChannelHost() {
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
  bool micPermission = true;
  bool capturing = false;
  bool playing = false;
  Completer<void>? playGate;
  final List<MethodCall> calls = <MethodCall>[];
  Float32List? lastPlayedSamples;
  List<Map<String, Object?>> inputDevices = <Map<String, Object?>>[
    <String, Object?>{
      'id': '7',
      'name': 'Built-in Mic',
      'isInput': true,
      'isOutput': false,
      'maxChannels': 1,
      'supportsTargetFormat': true,
      'isDefault': true,
    },
    <String, Object?>{
      'id': '12',
      'name': 'USB Mic (USB Audio)',
      'isInput': true,
      'isOutput': false,
      'maxChannels': 2,
      'supportsTargetFormat': true,
      'isDefault': false,
    },
  ];
  List<Map<String, Object?>> outputDevices = <Map<String, Object?>>[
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

  void emitCaptureChunk(Float32List samples) {
    streamEvents?.success(float32ToLittleEndianBytes(samples));
  }

  Future<Object?> _onMethodCall(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'hasMicrophonePermission':
        return micPermission;

      case 'listInputDevices':
        return inputDevices;

      case 'listOutputDevices':
        return outputDevices;

      case 'recordFixed':
        if (!micPermission) {
          throw PlatformException(
            code: 'PERMISSION_DENIED',
            message: 'Microphone permission denied.',
          );
        }
        final args = Map<Object?, Object?>.from(call.arguments as Map);
        final count = args['sampleCount'] as int;
        final buf = Float32List(count);
        for (int i = 0; i < count; i++) {
          buf[i] = 0.25 * math.sin(2.0 * math.pi * 1500.0 * i / 48000.0);
        }
        return float32ToLittleEndianBytes(buf);

      case 'startCapture':
        if (!micPermission) {
          throw PlatformException(
            code: 'PERMISSION_DENIED',
            message: 'Microphone permission denied.',
          );
        }
        if (capturing) {
          throw PlatformException(
            code: 'STREAM_BUSY',
            message: 'Capture already running.',
          );
        }
        capturing = true;
        return null;

      case 'stopCapture':
        capturing = false;
        streamEvents?.endOfStream();
        return null;

      case 'play':
        if (playing) {
          throw PlatformException(
            code: 'STREAM_BUSY',
            message: 'Playback already running.',
          );
        }
        playing = true;
        try {
          final args = Map<Object?, Object?>.from(call.arguments as Map);
          final raw = args['pcmFloatBytes'] as Uint8List;
          lastPlayedSamples = littleEndianBytesToFloat32(raw);
          if (playGate != null) {
            await playGate!.future;
          }
          return null;
        } finally {
          playing = false;
        }

      case 'dispose':
        capturing = false;
        playing = false;
        return null;

      default:
        throw MissingPluginException(call.method);
    }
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

  group('Android PCM Byte Conversion & Exception Mapping', () {
    test('round-trips Float32List <-> little-endian bytes cleanly including unaligned offsets', () {
      final src = Float32List.fromList([0.0, 0.5, -0.5, 0.999, -0.999]);
      final bytes = float32ToLittleEndianBytes(src);
      expect(bytes.length, src.length * 4);
      final recovered = littleEndianBytesToFloat32(bytes);
      expect(recovered.length, src.length);
      for (int i = 0; i < src.length; i++) {
        expect(recovered[i], closeTo(src[i], 1e-6));
      }

      // Unaligned byte view (offset 1) + trailing partial bytes
      final padded = Uint8List(bytes.length + 3);
      padded.setRange(1, 1 + bytes.length, bytes);
      final unalignedView = Uint8List.sublistView(padded, 1, 1 + bytes.length + 1);
      final unalignedRecovered = littleEndianBytesToFloat32(unalignedView);
      expect(unalignedRecovered.length, src.length);
      for (int i = 0; i < src.length; i++) {
        expect(unalignedRecovered[i], closeTo(src[i], 1e-6));
      }
    });

    test('maps Android PlatformException codes cleanly to AudioException subtypes', () {
      expect(
        mapAndroidPlatformException(
          PlatformException(code: 'PERMISSION_DENIED', message: 'denied'),
        ),
        isA<AudioPermissionException>(),
      );
      expect(
        mapAndroidPlatformException(
          PlatformException(code: 'STREAM_BUSY', message: 'busy'),
        ),
        isA<AudioStreamBusyException>(),
      );
      expect(
        mapAndroidPlatformException(
          PlatformException(code: 'DISPOSED', message: 'disposed'),
        ),
        isA<AudioDisposedException>(),
      );
      expect(
        mapAndroidPlatformException(
          PlatformException(code: 'DEVICE_NOT_FOUND', message: 'missing'),
        ),
        isA<AudioDeviceException>(),
      );
    });
  });

  group('AndroidAudioService over MethodChannel + EventChannel', () {
    test('enumerates input/output devices, verifies permissions, records and plays 48kHz mono PCM', () async {
      final host = _MockAndroidPlatformChannelHost();
      addTearDown(host.tearDown);

      final service = AndroidAudioService(format: AudioFormat.ofdmDefault);
      addTearDown(() async {
        if (!service.isDisposed) await service.dispose();
      });

      expect(await service.hasMicrophonePermission(), isTrue);
      final inputs = await service.listInputDevices();
      final outputs = await service.listOutputDevices();
      expect(inputs.length, 2);
      expect(inputs.first.name, 'Built-in Mic');
      expect(inputs.first.isDefault, isTrue);
      expect(outputs.single.name, 'Phone Speaker');

      // Fixed 48 kHz mono record
      final cap = await service.record(
        const Duration(milliseconds: 50),
        inputDeviceId: '12',
      );
      expect(cap.sampleRate, 48000);
      expect(cap.channels, 1);
      expect(cap.samples.length, 2400);
      expect(cap.device?.id, '12');
      expect(cap.hasNonZeroAudio, isTrue);

      // Playback (Float32) & validation
      final tx = Float32List.fromList(
        List<double>.generate(1200, (i) => 0.3 * math.sin(2.0 * math.pi * 1000 * i / 48000)),
      );
      final playRes = await service.play(tx);
      expect(playRes.samplesPlayed, 1200);
      expect(playRes.sampleRate, 48000);
      expect(host.lastPlayedSamples!.length, 1200);
      expect(host.lastPlayedSamples![100], closeTo(tx[100], 1e-6));

      // Supports Int16 format configuration as well
      final int16Service = AndroidAudioService(
        format: const AudioFormat(
          sampleRate: 48000,
          channels: 1,
          encoding: AudioSampleEncoding.int16,
        ),
      );
      await int16Service.play(tx);
      final lastPlayCall = host.calls.lastWhere((c) => c.method == 'play');
      expect((lastPlayCall.arguments as Map)['encoding'], 'int16');
      await int16Service.dispose();

      // Rejects invalid arguments & unknown devices
      await expectLater(
        () => service.play(Float32List(0)),
        throwsArgumentError,
      );
      await expectLater(
        () => service.play(Float32List.fromList([double.nan])),
        throwsArgumentError,
      );
      await expectLater(
        () => service.play(tx, outputDeviceId: '999'),
        throwsA(isA<AudioDeviceException>()),
      );
      await expectLater(
        () => service.record(
          const Duration(milliseconds: 10),
          inputDeviceId: '999',
        ),
        throwsA(isA<AudioDeviceException>()),
      );
    });

    test('supports full-duplex continuous capture + simultaneous playback, OFDM decoding, and clean cleanup', () async {
      final host = _MockAndroidPlatformChannelHost();
      addTearDown(host.tearDown);

      final service = AndroidAudioService(format: AudioFormat.ofdmDefault);
      final coordinator = LiveOfdmReceiverCoordinator(
        expectedPayloadLength: null,
      );

      final session = await service.startCapture(chunkFrames: 2048);
      expect(service.isCapturing, isTrue);
      expect(host.capturing, isTrue);

      // Concurrent startCapture must be rejected cleanly
      await expectLater(
        () => service.startCapture(),
        throwsA(isA<AudioStreamBusyException>()),
      );

      // Simultaneous playback while capture is active (full-duplex) succeeds cleanly!
      host.playGate = Completer<void>();
      final playFut = service.play(Float32List.fromList([0.1, 0.2, 0.3]));
      await Future<void>.delayed(Duration.zero);
      expect(service.isCapturing, isTrue);
      expect(service.isPlaying, isTrue);

      // Cannot dispose while active
      await expectLater(
        () => service.dispose(),
        throwsA(isA<AudioStreamBusyException>()),
      );

      host.playGate!.complete();
      await playFut;
      expect(service.isPlaying, isFalse);

      // Feed an encoded OFDM frame through EventChannel capture chunks -> decode!
      final modem = OfdmIntegratedModem();
      final encoded = modem.encodeFrame(
        utf8.encode('Android Audio Test'),
        packetId: 5001,
      );
      final decodedCompleter = Completer<IntegratedFrameDecodeResult>();
      final sub = coordinator.events.listen((e) {
        if (e is OfdmFrameDecodedEvent && !decodedCompleter.isCompleted) {
          decodedCompleter.complete(e.result);
        }
      });
      await coordinator.start(session);

      final frameWithSilence = Float32List(encoded.waveform.length + 7000);
      frameWithSilence.setRange(0, encoded.waveform.length, encoded.waveform);
      for (int off = 0; off < frameWithSilence.length; off += 2048) {
        final end = math.min(off + 2048, frameWithSilence.length);
        host.emitCaptureChunk(
          Float32List.sublistView(frameWithSilence, off, end),
        );
        await Future<void>.delayed(Duration.zero);
      }

      final decoded = await decodedCompleter.future.timeout(
        const Duration(seconds: 3),
      );
      expect(utf8.decode(decoded.payload), 'Android Audio Test');
      expect(decoded.packetId, 5001);

      await sub.cancel();
      await coordinator.stop(stopCaptureSession: true);
      expect(session.isClosed, isTrue);
      expect(service.isCapturing, isFalse);
      expect(host.capturing, isFalse);

      await service.dispose();
      expect(service.isDisposed, isTrue);
      await expectLater(
        () => service.listInputDevices(),
        throwsA(isA<AudioDisposedException>()),
      );
    });

    test('surfaces AudioPermissionException when Android permission is denied', () async {
      final host = _MockAndroidPlatformChannelHost()..micPermission = false;
      addTearDown(host.tearDown);

      final service = AndroidAudioService(format: AudioFormat.ofdmDefault);
      addTearDown(service.dispose);

      expect(await service.hasMicrophonePermission(), isFalse);
      await expectLater(
        () => service.startCapture(),
        throwsA(isA<AudioPermissionException>()),
      );
      expect(service.isCapturing, isFalse);
    });
  });
}
