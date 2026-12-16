import 'package:flutter/foundation.dart';

import 'audio_models.dart';
import 'audio_service.dart';

/// Holds the user's selected Windows audio input (microphone) and output
/// (speaker) endpoints for 48 kHz mono float32 acoustic operations.
class AudioDeviceSelection extends ChangeNotifier {
  AudioDeviceSelection({
    AudioIoService Function()? audioServiceFactory,
    String? initialInputDeviceId,
    String? initialOutputDeviceId,
  }) : _audioServiceFactory =
           audioServiceFactory ??
           (() => createPlatformAudioService(format: AudioFormat.ofdmDefault)),
       _inputDeviceId = initialInputDeviceId,
       _outputDeviceId = initialOutputDeviceId;

  final AudioIoService Function() _audioServiceFactory;

  String? _inputDeviceId;
  String? _outputDeviceId;
  List<AudioDeviceInfo> _inputDevices = const [];
  List<AudioDeviceInfo> _outputDevices = const [];
  bool? _micPermissionGranted;
  bool _isRefreshing = false;
  String? _lastError;

  String? get inputDeviceId => _inputDeviceId;
  String? get outputDeviceId => _outputDeviceId;
  List<AudioDeviceInfo> get inputDevices => _inputDevices;
  List<AudioDeviceInfo> get outputDevices => _outputDevices;
  bool? get micPermissionGranted => _micPermissionGranted;
  bool get isRefreshing => _isRefreshing;
  String? get lastError => _lastError;

  String get inputDeviceLabel {
    if (_inputDeviceId == null) return 'System Default Microphone';
    for (final d in _inputDevices) {
      if (d.id == _inputDeviceId) return '${d.name} (#${d.id})';
    }
    return 'Microphone #$_inputDeviceId';
  }

  String get outputDeviceLabel {
    if (_outputDeviceId == null) return 'System Default Speaker';
    for (final d in _outputDevices) {
      if (d.id == _outputDeviceId) return '${d.name} (#${d.id})';
    }
    return 'Speaker #$_outputDeviceId';
  }

  void setInputDeviceId(String? id) {
    final normalized = (id == null || id.trim().isEmpty) ? null : id.trim();
    if (normalized == _inputDeviceId) return;
    _inputDeviceId = normalized;
    notifyListeners();
  }

  void setOutputDeviceId(String? id) {
    final normalized = (id == null || id.trim().isEmpty) ? null : id.trim();
    if (normalized == _outputDeviceId) return;
    _outputDeviceId = normalized;
    notifyListeners();
  }

  /// Queries OS audio input/output devices and microphone permission status.
  Future<void> refreshDevices() async {
    if (_isRefreshing) return;
    _isRefreshing = true;
    _lastError = null;
    notifyListeners();

    final audio = _audioServiceFactory();
    try {
      final perm = await audio.hasMicrophonePermission();
      final inputs = await audio.listInputDevices();
      final outputs = await audio.listOutputDevices();
      _micPermissionGranted = perm;
      _inputDevices = List<AudioDeviceInfo>.unmodifiable(inputs);
      _outputDevices = List<AudioDeviceInfo>.unmodifiable(outputs);
    } catch (e) {
      _lastError = e is AudioException ? e.message : e.toString();
    } finally {
      if (!audio.isDisposed) {
        try {
          await audio.dispose();
        } catch (_) {}
      }
      _isRefreshing = false;
      notifyListeners();
    }
  }
}
