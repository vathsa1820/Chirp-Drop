import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../audio_models.dart';

/// Handle representing an active continuous Android `AudioRecord` stream.
abstract interface class AndroidCaptureTransportHandle {
  Stream<Float32List> get chunks;
  Future<void> get done;
  Future<void> stop();
}

/// Abstract low-level Android audio transport implemented via Flutter platform
/// channels in production and mockable cleanly in Dart unit tests.
abstract interface class AndroidAudioTransport {
  Future<List<AudioDeviceInfo>> listInputDevices(AudioFormat format);
  Future<List<AudioDeviceInfo>> listOutputDevices(AudioFormat format);
  Future<bool> hasMicrophonePermission();
  Future<Float32List> recordSamples({
    required AudioFormat format,
    required int sampleCount,
    String? deviceId,
  });
  Future<AndroidCaptureTransportHandle> startContinuousCapture({
    required AudioFormat format,
    String? deviceId,
    int chunkFrames = 2048,
  });
  Future<void> playSamples({
    required AudioFormat format,
    required Float32List samples,
    String? deviceId,
  });
  Future<void> dispose();
}

/// Production [AndroidAudioTransport] communicating with `AndroidAudioPlugin.kt`
/// over Flutter [MethodChannel] and [EventChannel].
class MethodChannelAndroidAudioTransport implements AndroidAudioTransport {
  MethodChannelAndroidAudioTransport({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel =
           methodChannel ?? const MethodChannel('chirpdrop/android_audio'),
       _eventChannel =
           eventChannel ?? const EventChannel('chirpdrop/android_audio_stream');

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;

  @override
  Future<bool> hasMicrophonePermission() async {
    try {
      final granted = await _methodChannel.invokeMethod<bool>(
        'hasMicrophonePermission',
        const <String, Object?>{'promptIfDenied': true},
      );
      return granted ?? false;
    } on PlatformException catch (e) {
      throw mapAndroidPlatformException(e);
    } on MissingPluginException catch (e) {
      throw AudioDeviceException(
        'Android audio plugin is not registered on this platform.',
        e,
      );
    }
  }

  /// Queries Android runtime permission details without prompting.
  Future<({bool granted, bool shouldShowRationale, bool canOpenSettings})>
  getMicrophonePermissionState() async {
    try {
      final raw = await _methodChannel.invokeMapMethod<String, Object?>(
        'getMicrophonePermissionState',
      );
      return (
        granted: raw?['granted'] as bool? ?? false,
        shouldShowRationale: raw?['shouldShowRationale'] as bool? ?? false,
        canOpenSettings: raw?['canOpenSettings'] as bool? ?? false,
      );
    } on PlatformException catch (e) {
      throw mapAndroidPlatformException(e);
    } on MissingPluginException catch (e) {
      throw AudioDeviceException(
        'Android audio plugin is not registered on this platform.',
        e,
      );
    }
  }

  /// Launches OS Application Settings when runtime microphone permission was denied.
  Future<bool> openAppSettings() async {
    try {
      final opened = await _methodChannel.invokeMethod<bool>('openAppSettings');
      return opened ?? false;
    } on PlatformException catch (e) {
      throw mapAndroidPlatformException(e);
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<List<AudioDeviceInfo>> listInputDevices(AudioFormat format) async {
    return _listDevices('listInputDevices', format);
  }

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices(AudioFormat format) async {
    return _listDevices('listOutputDevices', format);
  }

  Future<List<AudioDeviceInfo>> _listDevices(
    String method,
    AudioFormat format,
  ) async {
    try {
      final raw = await _methodChannel.invokeMethod<List<Object?>>(
        method,
        <String, Object?>{
          'sampleRate': format.sampleRate,
          'channels': format.channels,
          'encoding': format.encoding.name,
        },
      );
      if (raw == null) return const <AudioDeviceInfo>[];
      return raw
          .whereType<Map<Object?, Object?>>()
          .map(_decodeDeviceInfo)
          .toList(growable: false);
    } on PlatformException catch (e) {
      throw mapAndroidPlatformException(e);
    } on MissingPluginException catch (e) {
      throw AudioDeviceException(
        'Android audio plugin is not registered on this platform.',
        e,
      );
    }
  }

  AudioDeviceInfo _decodeDeviceInfo(Map<Object?, Object?> map) {
    return AudioDeviceInfo(
      id: map['id']?.toString() ?? 'default',
      name: map['name']?.toString() ?? 'Android Audio Device',
      isInput: map['isInput'] as bool? ?? false,
      isOutput: map['isOutput'] as bool? ?? false,
      maxChannels: (map['maxChannels'] as num?)?.toInt() ?? 1,
      supportsTargetFormat: map['supportsTargetFormat'] as bool? ?? true,
      isDefault: map['isDefault'] as bool? ?? false,
    );
  }

  @override
  Future<Float32List> recordSamples({
    required AudioFormat format,
    required int sampleCount,
    String? deviceId,
  }) async {
    try {
      final rawBytes = await _methodChannel.invokeMethod<Uint8List>(
        'recordFixed',
        <String, Object?>{
          'sampleRate': format.sampleRate,
          'channels': format.channels,
          'encoding': format.encoding.name,
          'sampleCount': sampleCount,
          'deviceId': deviceId,
        },
      );
      if (rawBytes == null) {
        throw const AudioDeviceException(
          'Android AudioRecord returned empty capture payload.',
        );
      }
      return littleEndianBytesToFloat32(rawBytes);
    } on PlatformException catch (e) {
      throw mapAndroidPlatformException(e);
    } on MissingPluginException catch (e) {
      throw AudioDeviceException(
        'Android audio plugin is not registered on this platform.',
        e,
      );
    }
  }

  @override
  Future<AndroidCaptureTransportHandle> startContinuousCapture({
    required AudioFormat format,
    String? deviceId,
    int chunkFrames = 2048,
  }) async {
    final chunkController = StreamController<Float32List>.broadcast();
    final doneCompleter = Completer<void>();
    StreamSubscription<dynamic>? streamSub;
    var stopInitiated = false;
    var closed = false;

    Future<void> finish({Object? error}) async {
      if (closed) return;
      closed = true;
      await streamSub?.cancel();
      streamSub = null;
      if (error != null && !chunkController.isClosed) {
        chunkController.addError(error);
      }
      if (!chunkController.isClosed) {
        await chunkController.close();
      }
      if (!doneCompleter.isCompleted) {
        doneCompleter.complete();
      }
    }

    streamSub = _eventChannel.receiveBroadcastStream().listen(
      (dynamic event) {
        if (closed || stopInitiated) return;
        if (event is Uint8List) {
          final floats = littleEndianBytesToFloat32(event);
          if (floats.isNotEmpty && !chunkController.isClosed) {
            chunkController.add(floats);
          }
        }
      },
      onError: (Object err) {
        final mapped = err is PlatformException
            ? mapAndroidPlatformException(err)
            : AudioDeviceException('Android audio capture stream error.', err);
        unawaited(finish(error: mapped));
      },
      onDone: () {
        unawaited(finish());
      },
      cancelOnError: false,
    );

    try {
      await _methodChannel.invokeMethod<void>(
        'startCapture',
        <String, Object?>{
          'sampleRate': format.sampleRate,
          'channels': format.channels,
          'encoding': format.encoding.name,
          'chunkFrames': chunkFrames,
          'deviceId': deviceId,
        },
      );
    } on PlatformException catch (e) {
      await streamSub?.cancel();
      await chunkController.close();
      if (!doneCompleter.isCompleted) {
        doneCompleter.complete();
      }
      throw mapAndroidPlatformException(e);
    } on MissingPluginException catch (e) {
      await streamSub?.cancel();
      await chunkController.close();
      if (!doneCompleter.isCompleted) {
        doneCompleter.complete();
      }
      throw AudioDeviceException(
        'Android audio plugin is not registered on this platform.',
        e,
      );
    }

    return _MethodChannelCaptureHandle(
      chunks: chunkController.stream,
      done: doneCompleter.future,
      onStop: () async {
        if (closed) return;
        stopInitiated = true;
        try {
          await _methodChannel.invokeMethod<void>('stopCapture');
        } on PlatformException catch (_) {
        } on MissingPluginException catch (_) {
        } finally {
          await finish();
        }
      },
    );
  }

  @override
  Future<void> playSamples({
    required AudioFormat format,
    required Float32List samples,
    String? deviceId,
  }) async {
    try {
      final bytes = float32ToLittleEndianBytes(samples);
      await _methodChannel.invokeMethod<void>(
        'play',
        <String, Object?>{
          'pcmFloatBytes': bytes,
          'sampleRate': format.sampleRate,
          'channels': format.channels,
          'encoding': format.encoding.name,
          'deviceId': deviceId,
        },
      );
    } on PlatformException catch (e) {
      throw mapAndroidPlatformException(e);
    } on MissingPluginException catch (e) {
      throw AudioDeviceException(
        'Android audio plugin is not registered on this platform.',
        e,
      );
    }
  }

  @override
  Future<void> dispose() async {
    try {
      await _methodChannel.invokeMethod<void>('dispose');
    } catch (_) {}
  }
}

class _MethodChannelCaptureHandle implements AndroidCaptureTransportHandle {
  const _MethodChannelCaptureHandle({
    required this.chunks,
    required this.done,
    required this.onStop,
  });

  @override
  final Stream<Float32List> chunks;

  @override
  final Future<void> done;

  final Future<void> Function() onStop;

  @override
  Future<void> stop() => onStop();
}

/// Converts [Float32List] to a raw little-endian IEEE 754 float32 byte array.
Uint8List float32ToLittleEndianBytes(Float32List samples) {
  if (Endian.host == Endian.little &&
      samples.offsetInBytes == 0 &&
      samples.lengthInBytes == samples.buffer.lengthInBytes) {
    return samples.buffer.asUint8List();
  }
  final out = Uint8List(samples.length * 4);
  final view = ByteData.sublistView(out);
  for (int i = 0; i < samples.length; i++) {
    view.setFloat32(i * 4, samples[i], Endian.little);
  }
  return out;
}

/// Converts raw little-endian IEEE 754 float32 PCM bytes back into aligned [Float32List].
Float32List littleEndianBytesToFloat32(Uint8List bytes) {
  final validBytes = bytes.length - (bytes.length % 4);
  final count = validBytes ~/ 4;
  if (count == 0) return Float32List(0);
  if (Endian.host == Endian.little && (bytes.offsetInBytes % 4 == 0)) {
    return Float32List.fromList(
      bytes.buffer.asFloat32List(bytes.offsetInBytes, count),
    );
  }
  final out = Float32List(count);
  final view = ByteData.sublistView(bytes);
  for (int i = 0; i < count; i++) {
    out[i] = view.getFloat32(i * 4, Endian.little);
  }
  return out;
}

/// Maps Android native [PlatformException] error codes onto ChirpDrop's [AudioException] types.
AudioException mapAndroidPlatformException(PlatformException error) {
  final msg = error.message ?? 'Android audio operation failed.';
  return switch (error.code) {
    'PERMISSION_DENIED' || 'PERMISSION_BUSY' => AudioPermissionException(msg, error),
    'STREAM_BUSY' => AudioStreamBusyException(msg, error),
    'DISPOSED' => AudioDisposedException(msg, error),
    _ => AudioDeviceException(msg, error),
  };
}
