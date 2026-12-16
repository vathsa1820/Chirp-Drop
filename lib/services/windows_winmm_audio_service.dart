import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'audio_models.dart';
import 'audio_service.dart';
import 'src/winmm_audio_backend.dart';

/// Windows implementation of [AudioIoService] backed by Win32 WinMM (`winmm.dll`)
/// executing capture and playback asynchronously in background isolates.
class WindowsWinmmAudioService implements AudioIoService {
  WindowsWinmmAudioService({
    this.format = AudioFormat.ofdmDefault,
    WindowsAudioTransport? transport,
  }) : _transport = transport ?? const WinmmAudioTransport();

  @override
  final AudioFormat format;
  final WindowsAudioTransport _transport;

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
        'Cannot use WindowsWinmmAudioService after dispose().',
      );
    }
  }

  int? _parseDeviceIndex(String? deviceId, {required String kind}) {
    if (deviceId == null) return null;
    final parsed = int.tryParse(deviceId.trim());
    if (parsed == null || parsed < 0) {
      throw AudioDeviceException(
        'Invalid $kind device ID "$deviceId": expected a non-negative integer.',
      );
    }
    return parsed;
  }

  AudioDeviceInfo? _findDeviceById(List<AudioDeviceInfo> devices, int? index) {
    if (devices.isEmpty) return null;
    if (index == null) {
      for (final dev in devices) {
        if (dev.isDefault) return dev;
      }
      return devices.first;
    }
    final targetId = '$index';
    for (final dev in devices) {
      if (dev.id == targetId) return dev;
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
    final deviceIdx = _parseDeviceIndex(inputDeviceId, kind: 'input');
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
      final selectedDevice = _findDeviceById(devices, deviceIdx);
      if (deviceIdx != null && selectedDevice == null) {
        throw AudioDeviceException('Unknown input device ID "$inputDeviceId".');
      }

      final samples = await _transport.recordSamples(
        format: format,
        sampleCount: sampleCount,
        deviceIndex: deviceIdx,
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
        device: selectedDevice,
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
    final deviceIdx = _parseDeviceIndex(inputDeviceId, kind: 'input');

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
      final selectedDevice = _findDeviceById(devices, deviceIdx);
      if (deviceIdx != null && selectedDevice == null) {
        throw AudioDeviceException('Unknown input device ID "$inputDeviceId".');
      }

      final handle = await _transport.startContinuousCapture(
        format: format,
        deviceIndex: deviceIdx,
        chunkFrames: chunkFrames,
      );

      late final _WindowsAudioCaptureSession session;
      session = _WindowsAudioCaptureSession(
        format: format,
        device: selectedDevice,
        handle: handle,
        onEnded: () {
          _isCapturing = false;
        },
      );
      return session;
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
    final deviceIdx = _parseDeviceIndex(outputDeviceId, kind: 'output');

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
      final selectedDevice = _findDeviceById(devices, deviceIdx);
      if (deviceIdx != null && selectedDevice == null) {
        throw AudioDeviceException('Unknown output device ID "$outputDeviceId".');
      }

      await _transport.playSamples(
        format: format,
        samples: samples,
        deviceIndex: deviceIdx,
      );

      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: Duration(
          microseconds: (samples.length * 1e6 / format.sampleRate).round(),
        ),
        device: selectedDevice,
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
    _isDisposed = true;
  }
}

class _WindowsAudioCaptureSession implements AudioCaptureSession {
  _WindowsAudioCaptureSession({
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

  final WindowsCaptureTransportHandle _handle;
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
