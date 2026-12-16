import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'audio_models.dart';
import 'audio_service.dart';
import 'src/android_audio_backend.dart';

/// Android implementation of [AudioIoService] backed by Kotlin
/// `AudioRecord` (capture) and `AudioTrack` (playback) over platform channels.
class AndroidAudioService implements AudioIoService {
  AndroidAudioService({
    this.format = AudioFormat.ofdmDefault,
    AndroidAudioTransport? transport,
  }) : _transport = transport ?? MethodChannelAndroidAudioTransport();

  @override
  final AudioFormat format;
  final AndroidAudioTransport _transport;

  bool _isCapturing = false;
  bool _isPlaying = false;
  bool _isDisposed = false;

  @override
  bool get isCapturing => _isCapturing;

  @override
  bool get isPlaying => _isPlaying;

  @override
  bool get isDisposed => _isDisposed;

  void _ensureNotDisposed() {
    if (_isDisposed) {
      throw const AudioDisposedException(
        'Cannot use AndroidAudioService after dispose().',
      );
    }
  }

  AudioDeviceInfo? _findDeviceById(
    List<AudioDeviceInfo> devices,
    String? deviceId,
  ) {
    if (devices.isEmpty) return null;
    if (deviceId == null || deviceId.trim().isEmpty) {
      for (final d in devices) {
        if (d.isDefault) return d;
      }
      return devices.first;
    }
    final trimmed = deviceId.trim();
    for (final d in devices) {
      if (d.id == trimmed) return d;
    }
    return null;
  }

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async {
    _ensureNotDisposed();
    return _transport.listInputDevices(format);
  }

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async {
    _ensureNotDisposed();
    return _transport.listOutputDevices(format);
  }

  @override
  Future<bool> hasMicrophonePermission() async {
    _ensureNotDisposed();
    return _transport.hasMicrophonePermission();
  }

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) async {
    _ensureNotDisposed();
    if (duration <= Duration.zero) {
      throw ArgumentError.value(duration, 'duration', 'Must be positive.');
    }
    final sampleCount = (duration.inMicroseconds * format.sampleRate / 1e6).round();
    if (sampleCount <= 0) {
      throw ArgumentError.value(
        duration,
        'duration',
        'Too short to capture at least 1 sample at ${format.sampleRate} Hz.',
      );
    }
    if (_isCapturing) {
      throw const AudioStreamBusyException(
        'An audio capture operation is already in progress.',
      );
    }

    _isCapturing = true;
    try {
      final hasPerm = await _transport.hasMicrophonePermission();
      if (!hasPerm) {
        throw const AudioPermissionException(
          'Microphone permission is denied or no capture device is available.',
        );
      }

      final devices = await _transport.listInputDevices(format);
      if (devices.isEmpty) {
        throw const AudioDeviceException('No audio input devices available.');
      }
      final selected = _findDeviceById(devices, inputDeviceId);
      if (inputDeviceId != null && selected == null) {
        throw AudioDeviceException('Unknown input device ID "$inputDeviceId".');
      }

      final samples = await _transport.recordSamples(
        format: format,
        sampleCount: sampleCount,
        deviceId: selected?.id ?? inputDeviceId,
      );

      var peak = 0.0;
      var sumSq = 0.0;
      for (var i = 0; i < samples.length; i++) {
        final v = samples[i].toDouble();
        final absV = v < 0 ? -v : v;
        if (absV > peak) peak = absV;
        sumSq += v * v;
      }
      final rms = samples.isEmpty ? 0.0 : math.sqrt(sumSq / samples.length);

      return AudioCaptureResult(
        samples: samples,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: Duration(
          microseconds: (samples.length * 1e6 / format.sampleRate).round(),
        ),
        peak: peak,
        rms: rms,
        device: selected,
      );
    } finally {
      _isCapturing = false;
    }
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    _ensureNotDisposed();
    if (chunkFrames <= 0) {
      throw ArgumentError.value(chunkFrames, 'chunkFrames', 'Must be positive.');
    }
    if (_isCapturing) {
      throw const AudioStreamBusyException(
        'An audio capture operation is already in progress.',
      );
    }

    _isCapturing = true;
    try {
      final hasPerm = await _transport.hasMicrophonePermission();
      if (!hasPerm) {
        throw const AudioPermissionException(
          'Microphone permission is denied or no capture device is available.',
        );
      }

      final devices = await _transport.listInputDevices(format);
      if (devices.isEmpty) {
        throw const AudioDeviceException('No audio input devices available.');
      }
      final selected = _findDeviceById(devices, inputDeviceId);
      if (inputDeviceId != null && selected == null) {
        throw AudioDeviceException('Unknown input device ID "$inputDeviceId".');
      }

      final handle = await _transport.startContinuousCapture(
        format: format,
        deviceId: selected?.id ?? inputDeviceId,
        chunkFrames: chunkFrames,
      );

      return _AndroidAudioCaptureSession(
        format: format,
        device: selected,
        handle: handle,
        onEnded: () {
          _isCapturing = false;
        },
      );
    } catch (_) {
      _isCapturing = false;
      rethrow;
    }
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    _ensureNotDisposed();
    if (samples.isEmpty) {
      throw ArgumentError.value(samples, 'samples', 'Must not be empty.');
    }
    for (var i = 0; i < samples.length; i++) {
      if (!samples[i].isFinite) {
        throw ArgumentError.value(
          samples[i],
          'samples[$i]',
          'PCM playback buffer contains NaN or Infinity.',
        );
      }
    }
    if (_isPlaying) {
      throw const AudioStreamBusyException(
        'An audio playback operation is already in progress.',
      );
    }

    _isPlaying = true;
    try {
      final devices = await _transport.listOutputDevices(format);
      if (devices.isEmpty) {
        throw const AudioDeviceException('No audio output devices available.');
      }
      final selected = _findDeviceById(devices, outputDeviceId);
      if (outputDeviceId != null && selected == null) {
        throw AudioDeviceException(
          'Unknown output device ID "$outputDeviceId".',
        );
      }

      await _transport.playSamples(
        format: format,
        samples: samples,
        deviceId: selected?.id ?? outputDeviceId,
      );

      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: Duration(
          microseconds: (samples.length * 1e6 / format.sampleRate).round(),
        ),
        device: selected,
      );
    } finally {
      _isPlaying = false;
    }
  }

  @override
  Future<void> dispose() async {
    if (_isCapturing || _isPlaying) {
      throw const AudioStreamBusyException(
        'Cannot dispose audio service while capture or playback is still active.',
      );
    }
    if (_isDisposed) return;
    _isDisposed = true;
    await _transport.dispose();
  }
}

class _AndroidAudioCaptureSession implements AudioCaptureSession {
  _AndroidAudioCaptureSession({
    required this.format,
    required this.device,
    required this._handle,
    required void Function() onEnded,
  }) : _doneCompleter = Completer<void>() {
    _handle.done.whenComplete(() {
      onEnded();
      if (!_doneCompleter.isCompleted) {
        _doneCompleter.complete();
      }
    });
  }

  @override
  final AudioFormat format;

  @override
  final AudioDeviceInfo? device;

  final AndroidCaptureTransportHandle _handle;
  final Completer<void> _doneCompleter;

  @override
  Stream<Float32List> get stream => _handle.chunks;

  @override
  bool get isClosed => _doneCompleter.isCompleted;

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  Future<void> stop() async {
    await _handle.stop();
    await _doneCompleter.future;
  }
}
