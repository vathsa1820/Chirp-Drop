import 'dart:typed_data';

/// Supported linear PCM sample encodings for ChirpDrop 2.0 audio transport.
enum AudioSampleEncoding {
  float32,
  int16,
}

/// Immutable PCM stream format configuration.
class AudioFormat {
  const AudioFormat({
    this.sampleRate = 48000,
    this.channels = 1,
    this.encoding = AudioSampleEncoding.float32,
  }) : assert(sampleRate > 0, 'sampleRate must be positive'),
       assert(channels > 0, 'channels must be positive');

  /// Standard OFDM/GGWave acoustic target: 48,000 Hz, mono, 32-bit float PCM.
  static const AudioFormat ofdmDefault = AudioFormat(
    sampleRate: 48000,
    channels: 1,
    encoding: AudioSampleEncoding.float32,
  );

  final int sampleRate;
  final int channels;
  final AudioSampleEncoding encoding;

  int get bytesPerSample => switch (encoding) {
    AudioSampleEncoding.float32 => 4,
    AudioSampleEncoding.int16 => 2,
  };

  int get bitsPerSample => bytesPerSample * 8;

  int get blockAlign => channels * bytesPerSample;

  int get avgBytesPerSec => sampleRate * blockAlign;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is AudioFormat &&
            other.sampleRate == sampleRate &&
            other.channels == channels &&
            other.encoding == encoding;
  }

  @override
  int get hashCode => Object.hash(sampleRate, channels, encoding);

  @override
  String toString() =>
      'AudioFormat(${sampleRate}Hz, ch=$channels, ${encoding.name})';
}

/// Metadata describing an OS audio input or output endpoint.
class AudioDeviceInfo {
  const AudioDeviceInfo({
    required this.id,
    required this.name,
    required this.isInput,
    required this.isOutput,
    required this.maxChannels,
    required this.supportsTargetFormat,
    this.isDefault = false,
  });

  final String id;
  final String name;
  final bool isInput;
  final bool isOutput;
  final int maxChannels;
  final bool supportsTargetFormat;
  final bool isDefault;

  @override
  String toString() =>
      'AudioDeviceInfo(id=$id, name="$name", in=$isInput, out=$isOutput, '
      'maxCh=$maxChannels, supported=$supportsTargetFormat, default=$isDefault)';
}

/// Result returned from asynchronous microphone capture.
class AudioCaptureResult {
  const AudioCaptureResult({
    required this.samples,
    required this.sampleRate,
    required this.channels,
    required this.duration,
    required this.peak,
    required this.rms,
    this.device,
  });

  /// Mono normalized float32 PCM samples suitable for OFDM/DSP processing.
  final Float32List samples;
  final int sampleRate;
  final int channels;
  final Duration duration;
  final double peak;
  final double rms;
  final AudioDeviceInfo? device;

  bool get hasNonZeroAudio => peak > 0.0 && rms > 0.0;
}

/// Result returned from asynchronous speaker playback.
class AudioPlaybackResult {
  const AudioPlaybackResult({
    required this.samplesPlayed,
    required this.sampleRate,
    required this.channels,
    required this.duration,
    this.device,
  });

  final int samplesPlayed;
  final int sampleRate;
  final int channels;
  final Duration duration;
  final AudioDeviceInfo? device;
}

/// Handle controlling a continuous asynchronous microphone PCM capture session.
abstract interface class AudioCaptureSession {
  /// PCM format emitted by [stream].
  AudioFormat get format;

  /// Input device selected for this capture session, if known.
  AudioDeviceInfo? get device;

  /// Continuous stream of normalized mono PCM [Float32List] chunks.
  Stream<Float32List> get stream;

  /// True once capture has stopped and all native/isolate resources are freed.
  bool get isClosed;

  /// Future completing when the session ends and cleanup has finished.
  Future<void> get done;

  /// Stops capture cleanly and waits for native handles and isolate teardown.
  Future<void> stop();
}

/// Base exception for audio I/O backend errors.
class AudioException implements Exception {
  const AudioException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() =>
      cause == null ? '$runtimeType: $message' : '$runtimeType: $message ($cause)';
}

/// Thrown when OS microphone privacy permission is denied or unavailable.
class AudioPermissionException extends AudioException {
  const AudioPermissionException(super.message, [super.cause]);
}

/// Thrown when a requested device is missing, unsupported, or fails I/O.
class AudioDeviceException extends AudioException {
  const AudioDeviceException(super.message, [super.cause]);
}

/// Thrown when attempting overlapping capture or overlapping playback operations.
class AudioStreamBusyException extends AudioException {
  const AudioStreamBusyException(super.message, [super.cause]);
}

/// Thrown when calling an audio service after [AudioIoService.dispose].
class AudioDisposedException extends AudioException {
  const AudioDisposedException(super.message, [super.cause]);
}
