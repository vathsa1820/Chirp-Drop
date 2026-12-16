import 'dart:io' show Platform;
import 'dart:typed_data';

import 'android_audio_service.dart';
import 'audio_models.dart';
import 'platform/apple_platform_adapters.dart';
import 'platform/platform_interfaces.dart';
import 'windows_winmm_audio_service.dart';

/// Platform-agnostic asynchronous PCM audio I/O contract for ChirpDrop 2.0.
///
/// Implementations targeting Windows, Android, iOS, or mock backends share this
/// contract so future OFDM and GGWave pipelines remain independent of OS audio APIs.
abstract interface class AudioIoService {
  /// Target PCM stream format used by this service instance.
  AudioFormat get format;

  /// True while a capture operation is actively recording.
  bool get isCapturing;

  /// True while a playback operation is actively streaming audio.
  bool get isPlaying;

  /// True once [dispose] has been called.
  bool get isDisposed;

  /// Enumerate available microphone input devices.
  Future<List<AudioDeviceInfo>> listInputDevices();

  /// Enumerate available speaker/output devices.
  Future<List<AudioDeviceInfo>> listOutputDevices();

  /// Verify OS microphone privacy/access permission and input availability.
  Future<bool> hasMicrophonePermission();

  /// Asynchronously capture [duration] of mono PCM audio as float32 samples.
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  });

  /// Starts continuous asynchronous microphone capture, returning a session handle
  /// whose [AudioCaptureSession.stream] emits normalized PCM chunks until
  /// [AudioCaptureSession.stop] is called.
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  });

  /// Asynchronously play [samples] (normalized float32 PCM) through speaker.
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  });

  /// Release resources and prevent any subsequent audio operations.
  Future<void> dispose();
}

/// Creates the platform-specific [AudioIoService] for the current host OS
/// (or an explicit [hostOverride] for cross-platform adapter testing).
AudioIoService createPlatformAudioService({
  AudioFormat format = AudioFormat.ofdmDefault,
  ChirpHostPlatform? hostOverride,
}) {
  final host = hostOverride ?? detectHostPlatform();
  return switch (host) {
    ChirpHostPlatform.windows => WindowsWinmmAudioService(format: format),
    ChirpHostPlatform.android => AndroidAudioService(format: format),
    ChirpHostPlatform.macos => AppleAudioIoService(format: format, isIos: false),
    ChirpHostPlatform.ios => AppleAudioIoService(format: format, isIos: true),
    _ => throw UnsupportedError(
      'No native audio I/O backend is implemented yet for '
      '${host.name} (${Platform.operatingSystem}).',
    ),
  };
}
