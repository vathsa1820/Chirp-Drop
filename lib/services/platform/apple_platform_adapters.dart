import 'dart:async';
import 'dart:io' show Directory, File, Platform;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../audio_models.dart';
import '../audio_service.dart';
import '../security/chirp_crypto.dart';
import '../security/secure_key_storage.dart';
import 'platform_interfaces.dart';

/// Prepared macOS / iOS [AudioIoService] adapter over `MethodChannel` +
/// `EventChannel` (`chirpdrop/apple_audio`, `chirpdrop/apple_audio_stream`).
///
/// Native Swift implementation (`AVAudioEngine` / `AVAudioSession` on iOS,
/// `AVAudioEngine` / `CoreAudio` on macOS) MUST be compiled inside a macOS
/// Xcode Runner project (`macos/` & `ios/` directories do not exist yet).
/// Any invocation without an attached Swift plugin fails cleanly with an
/// explicit [AudioDeviceException] and never fakes hardware success.
class AppleAudioIoService implements AudioIoService {
  AppleAudioIoService({
    this.format = AudioFormat.ofdmDefault,
    bool? isIos,
    MethodChannel? methodChannel,
    EventChannel? streamChannel,
  }) : _isIos = isIos ?? Platform.isIOS,
       _methodChannel = methodChannel ?? const MethodChannel(methodChannelName),
       _streamChannel = streamChannel ?? const EventChannel(streamChannelName) {
    if (format != AudioFormat.ofdmDefault) {
      throw ArgumentError.value(
        format,
        'format',
        'AppleAudioIoService requires AudioFormat.ofdmDefault (48 kHz mono float32).',
      );
    }
  }

  static const String methodChannelName = 'chirpdrop/apple_audio';
  static const String streamChannelName = 'chirpdrop/apple_audio_stream';

  @override
  final AudioFormat format;
  final bool _isIos;
  final MethodChannel _methodChannel;
  final EventChannel _streamChannel;

  bool _isCapturing = false;
  bool _isPlaying = false;
  bool _isDisposed = false;
  _AppleCaptureSession? _activeCaptureSession;

  String get _platformLabel => _isIos ? 'iOS' : 'macOS';

  @override
  bool get isCapturing => _isCapturing;

  @override
  bool get isPlaying => _isPlaying;

  @override
  bool get isDisposed => _isDisposed;

  void _ensureActive() {
    if (_isDisposed) {
      throw const AudioDisposedException(
        'Cannot use AppleAudioIoService after dispose().',
      );
    }
  }

  Never _wrapPlatformError(String operation, Object error) {
    if (error is AudioException) throw error;
    if (error is MissingPluginException) {
      throw AudioDeviceException(
        '$_platformLabel native Swift audio plugin ($methodChannelName) is not '
        'linked for "$operation". Create macos/ios Xcode runners with '
        'AppleAudioPlugin.swift (AVAudioEngine / AVAudioSession) on macOS.',
        error,
      );
    }
    if (error is PlatformException) {
      if (error.code == 'PERMISSION_DENIED') {
        throw AudioPermissionException(error.message ?? 'Microphone denied.');
      }
      if (error.code == 'STREAM_BUSY') {
        throw AudioStreamBusyException(error.message ?? 'Audio stream busy.');
      }
      throw AudioDeviceException(
        error.message ?? '$_platformLabel audio failure during $operation.',
        error,
      );
    }
    throw AudioDeviceException(
      '$_platformLabel audio error during $operation: $error',
      error,
    );
  }

  List<AudioDeviceInfo> _parseDevices(
    List<dynamic>? raw, {
    required bool isInput,
  }) {
    if (raw == null) return const <AudioDeviceInfo>[];
    final out = <AudioDeviceInfo>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final id = entry['id']?.toString() ?? 'default';
      final name = entry['name']?.toString() ?? '$_platformLabel Audio Device';
      out.add(
        AudioDeviceInfo(
          id: id,
          name: name,
          isInput: isInput,
          isOutput: !isInput,
          maxChannels: (entry['maxChannels'] as num?)?.toInt() ?? 1,
          supportsTargetFormat: entry['supportsTargetFormat'] as bool? ?? true,
          isDefault: entry['isDefault'] as bool? ?? out.isEmpty,
        ),
      );
    }
    return out;
  }

  @override
  Future<List<AudioDeviceInfo>> listInputDevices() async {
    _ensureActive();
    try {
      final raw = await _methodChannel.invokeListMethod<dynamic>(
        'listInputDevices',
        {'sampleRate': format.sampleRate, 'channels': format.channels},
      );
      return _parseDevices(raw, isInput: true);
    } catch (e) {
      _wrapPlatformError('listInputDevices', e);
    }
  }

  @override
  Future<List<AudioDeviceInfo>> listOutputDevices() async {
    _ensureActive();
    try {
      final raw = await _methodChannel.invokeListMethod<dynamic>(
        'listOutputDevices',
        {'sampleRate': format.sampleRate, 'channels': format.channels},
      );
      return _parseDevices(raw, isInput: false);
    } catch (e) {
      _wrapPlatformError('listOutputDevices', e);
    }
  }

  @override
  Future<bool> hasMicrophonePermission() async {
    _ensureActive();
    try {
      final granted = await _methodChannel.invokeMethod<bool>(
        'hasMicrophonePermission',
        const <String, Object?>{'promptIfDenied': true},
      );
      return granted ?? false;
    } catch (e) {
      _wrapPlatformError('hasMicrophonePermission', e);
    }
  }

  @override
  Future<AudioCaptureResult> record(
    Duration duration, {
    String? inputDeviceId,
  }) async {
    _ensureActive();
    if (duration <= Duration.zero) {
      throw ArgumentError.value(duration, 'duration', 'Must be positive.');
    }
    if (_isCapturing) {
      throw const AudioStreamBusyException('Capture already active.');
    }
    _isCapturing = true;
    try {
      final map = await _methodChannel.invokeMapMethod<String, dynamic>(
        'record',
        {
          'durationMs': duration.inMilliseconds,
          'sampleRate': format.sampleRate,
          'channels': format.channels,
          'inputDeviceId': inputDeviceId,
        },
      );
      if (map == null) {
        throw AudioDeviceException(
          '$_platformLabel record returned null payload.',
        );
      }
      final rawSamples = map['samples'];
      if (rawSamples is! Float32List && rawSamples is! List) {
        throw AudioDeviceException(
          '$_platformLabel record returned invalid PCM sample type.',
        );
      }
      final samples = rawSamples is Float32List
          ? Float32List.fromList(rawSamples)
          : Float32List.fromList(
              (rawSamples as List)
                  .map((e) => (e as num).toDouble())
                  .toList(growable: false),
            );
      final sr = (map['sampleRate'] as num?)?.toInt() ?? format.sampleRate;
      final ch = (map['channels'] as num?)?.toInt() ?? format.channels;
      double peak = 0.0;
      double sumSq = 0.0;
      for (int i = 0; i < samples.length; i++) {
        final v = samples[i];
        final a = v < 0 ? -v : v;
        if (a > peak) peak = a;
        sumSq += v * v;
      }
      final rms = samples.isEmpty ? 0.0 : math.sqrt(sumSq / samples.length);
      return AudioCaptureResult(
        samples: samples,
        sampleRate: sr,
        channels: ch,
        duration: duration,
        peak: peak,
        rms: rms,
      );
    } catch (e) {
      _wrapPlatformError('record', e);
    } finally {
      _isCapturing = false;
    }
  }

  @override
  Future<AudioCaptureSession> startCapture({
    String? inputDeviceId,
    int chunkFrames = 2048,
  }) async {
    _ensureActive();
    if (_isCapturing) {
      throw const AudioStreamBusyException('Capture session already active.');
    }
    _isCapturing = true;
    final devices = await listInputDevices();
    final selected = inputDeviceId == null
        ? (devices.isEmpty ? null : devices.first)
        : devices.where((d) => d.id == inputDeviceId).firstOrNull;

    final session = _AppleCaptureSession(
      format: format,
      device: selected,
      streamChannel: _streamChannel,
      onStop: () async {
        try {
          await _methodChannel.invokeMethod<void>('stopCapture');
        } catch (_) {}
        _isCapturing = false;
        _activeCaptureSession = null;
      },
    );
    _activeCaptureSession = session;

    try {
      await _methodChannel.invokeMethod<void>('startCapture', {
        'sampleRate': format.sampleRate,
        'channels': format.channels,
        'chunkFrames': chunkFrames,
        'inputDeviceId': inputDeviceId,
      });
      session.attach();
      return session;
    } catch (e) {
      await session.stop();
      _wrapPlatformError('startCapture', e);
    }
  }

  @override
  Future<AudioPlaybackResult> play(
    Float32List samples, {
    String? outputDeviceId,
  }) async {
    _ensureActive();
    if (_isPlaying) {
      throw const AudioStreamBusyException('Playback already active.');
    }
    _isPlaying = true;
    try {
      await _methodChannel.invokeMethod<void>('play', {
        'samples': samples,
        'sampleRate': format.sampleRate,
        'channels': format.channels,
        'outputDeviceId': outputDeviceId,
      });
      return AudioPlaybackResult(
        samplesPlayed: samples.length,
        sampleRate: format.sampleRate,
        channels: format.channels,
        duration: Duration(
          microseconds: (samples.length * 1e6 / format.sampleRate).round(),
        ),
      );
    } catch (e) {
      _wrapPlatformError('play', e);
    } finally {
      _isPlaying = false;
    }
  }

  @override
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;
    final active = _activeCaptureSession;
    if (active != null) {
      await active.stop();
    }
    _isCapturing = false;
    _isPlaying = false;
  }
}

class _AppleCaptureSession implements AudioCaptureSession {
  _AppleCaptureSession({
    required this.format,
    required this.device,
    required this._streamChannel,
    required this._onStop,
  });

  @override
  final AudioFormat format;
  @override
  final AudioDeviceInfo? device;

  final EventChannel _streamChannel;
  final Future<void> Function() _onStop;
  final StreamController<Float32List> _controller =
      StreamController<Float32List>.broadcast();
  final Completer<void> _done = Completer<void>();
  StreamSubscription<dynamic>? _nativeSub;
  bool _closed = false;

  @override
  Stream<Float32List> get stream => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  void attach() {
    if (_closed) return;
    _nativeSub = _streamChannel.receiveBroadcastStream().listen(
      (event) {
        if (_closed || _controller.isClosed) return;
        if (event is Float32List) {
          _controller.add(event);
        } else if (event is Uint8List) {
          final bytes = Uint8List.fromList(event);
          final aligned = bytes.buffer.asFloat32List(
            0,
            bytes.lengthInBytes ~/ Float32List.bytesPerElement,
          );
          _controller.add(Float32List.fromList(aligned));
        } else if (event is List) {
          _controller.add(
            Float32List.fromList(
              event.map((e) => (e as num).toDouble()).toList(growable: false),
            ),
          );
        }
      },
      onError: (Object error, StackTrace st) {
        if (!_controller.isClosed) {
          _controller.addError(error, st);
        }
      },
      onDone: () => unawaited(stop()),
    );
  }

  @override
  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    await _nativeSub?.cancel();
    _nativeSub = null;
    await _onStop();
    if (!_controller.isClosed) {
      await _controller.close();
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

/// Prepared macOS / iOS [SecureKeyStorage] adapter over `MethodChannel`
/// (`chirpdrop/apple_keychain`) backed on Apple hosts by `Security.framework`
/// (`SecItemAdd` / `SecItemCopyMatching` / `SecItemUpdate` / `SecItemDelete`).
class AppleKeychainKeyStorage implements SecureKeyStorage {
  AppleKeychainKeyStorage({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(methodChannelName);

  static const String methodChannelName = 'chirpdrop/apple_keychain';

  final MethodChannel _channel;

  @override
  String get backendName =>
      'Apple Keychain (Security.framework, methodChannel adapter)';

  @override
  bool get isHardwareOrOsProtected => true;

  Never _wrapMissingPlugin(String op, MissingPluginException e) {
    throw ChirpSecurityException(
      'Apple Keychain plugin ($methodChannelName) unavailable during "$op". '
      'Build macOS/iOS target in Xcode with AppleKeychainPlugin.swift attached.',
      e,
    );
  }

  @override
  Future<Uint8List?> readSecret(String key) async {
    try {
      final res = await _channel.invokeMethod<Uint8List>('readSecret', {
        'key': key,
      });
      return res == null ? null : Uint8List.fromList(res);
    } on MissingPluginException catch (e) {
      _wrapMissingPlugin('readSecret', e);
    }
  }

  @override
  Future<void> writeSecret(String key, Uint8List value) async {
    final copy = Uint8List.fromList(value);
    try {
      await _channel.invokeMethod<void>('writeSecret', {
        'key': key,
        'value': copy,
      });
    } on MissingPluginException catch (e) {
      _wrapMissingPlugin('writeSecret', e);
    } finally {
      ChirpCryptoUtils.zeroBytes(copy);
    }
  }

  @override
  Future<void> deleteSecret(String key) async {
    try {
      await _channel.invokeMethod<void>('deleteSecret', {'key': key});
    } on MissingPluginException catch (e) {
      _wrapMissingPlugin('deleteSecret', e);
    }
  }

  @override
  Future<List<String>> listKeys({String prefix = ''}) async {
    try {
      final keys = await _channel.invokeListMethod<String>('listKeys', {
        'prefix': prefix,
      });
      return (keys ?? const <String>[])..sort();
    } on MissingPluginException catch (e) {
      _wrapMissingPlugin('listKeys', e);
    }
  }

  @override
  Future<void> clearAll() async {
    try {
      await _channel.invokeMethod<void>('clearAll');
    } on MissingPluginException catch (e) {
      _wrapMissingPlugin('clearAll', e);
    }
  }
}

/// Prepared macOS / iOS file-access & sandbox-storage adapter over
/// `MethodChannel('chirpdrop/apple_files')`.
class AppleFileStorageAdapter implements PlatformFileAccessService {
  AppleFileStorageAdapter({
    bool? isIos,
    MethodChannel? channel,
  }) : _isIos = isIos ?? Platform.isIOS,
       _channel = channel ?? const MethodChannel(methodChannelName);

  static const String methodChannelName = 'chirpdrop/apple_files';

  final bool _isIos;
  final MethodChannel _channel;
  String? _cachedDocumentsDir;
  String? _cachedAppSupportDir;

  @override
  ChirpHostPlatform get hostPlatform =>
      _isIos ? ChirpHostPlatform.ios : ChirpHostPlatform.macos;

  @override
  bool get hasNativeFilePicker => false; // Swift plugin not compiled yet in repo.

  Future<void> ensureDirectoriesInitialized() async {
    if (_cachedDocumentsDir != null && _cachedAppSupportDir != null) return;
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'getStorageDirectories',
      );
      final docs = raw?['documentsDir'];
      final support = raw?['appSupportDir'];
      if (docs is String && docs.trim().isNotEmpty) {
        _cachedDocumentsDir = docs.trim();
      }
      if (support is String && support.trim().isNotEmpty) {
        _cachedAppSupportDir = support.trim();
      }
    } catch (_) {
      // Safe fallback to Directory.systemTemp when Swift plugin isn't attached.
    }
  }

  @override
  Future<PickedAttachment?> pickAttachment({
    AttachmentPickSource source = AttachmentPickSource.document,
  }) async {
    final method =
        source == AttachmentPickSource.gallery ? 'pickImage' : 'pickDocument';
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(method);
      if (result == null) return null;
      final path = result['path'];
      if (path is! String || path.trim().isEmpty) return null;
      final file = File(path);
      if (!await file.exists()) {
        throw StateError('Staged Apple attachment file is missing: $path');
      }
      final rawName = result['fileName'];
      final fileName = (rawName is String && rawName.trim().isNotEmpty)
          ? rawName.trim()
          : _baseName(path);
      final rawSize = result['sizeBytes'];
      final sizeBytes = rawSize is int ? rawSize : await file.length();
      final mime = result['mimeType'];
      return PickedAttachment(
        path: path,
        fileName: fileName,
        sizeBytes: sizeBytes,
        mimeType: mime is String ? mime : null,
        isTemporary: result['isTemporary'] == true,
      );
    } on MissingPluginException catch (e) {
      throw UnsupportedError(
        'Native ${_isIos ? "iOS" : "macOS"} file picker ($methodChannelName) '
        'requires Xcode Runner with AppleFilesPlugin.swift ($e).',
      );
    }
  }

  @override
  Future<Directory> resolveReceiveDirectory() async {
    await ensureDirectoriesInitialized();
    final base =
        _cachedDocumentsDir ??
        '${Directory.systemTemp.path}${Platform.pathSeparator}ChirpDrop';
    final dir = Directory(base);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  @override
  Directory resolveResumeStagingDirectory() {
    final base =
        _cachedAppSupportDir ??
        '${Directory.systemTemp.path}${Platform.pathSeparator}ChirpDrop';
    return Directory('$base${Platform.pathSeparator}partial_transfers');
  }

  @override
  Directory resolveSenderResumeDirectory() {
    final base =
        _cachedAppSupportDir ??
        '${Directory.systemTemp.path}${Platform.pathSeparator}ChirpDrop';
    return Directory('$base${Platform.pathSeparator}sender_transfers');
  }

  @override
  Future<void> cleanupTemporaryPath(String path) async {
    try {
      final deleted = await _channel.invokeMethod<bool>('cleanupTempFile', {
        'path': path,
      });
      if (deleted == true) return;
    } catch (_) {}
    final f = File(path);
    if (await f.exists()) {
      await f.delete();
    }
  }

  static String _baseName(String path) {
    final idx = path.lastIndexOf('/');
    return idx >= 0 ? path.substring(idx + 1) : path;
  }
}

/// Prepared macOS / iOS permission inspection adapter.
class AppleDevicePermissionService implements PlatformDevicePermissionService {
  AppleDevicePermissionService({
    bool? isIos,
    MethodChannel? audioChannel,
    MethodChannel? filesChannel,
  }) : _isIos = isIos ?? Platform.isIOS,
       _audioChannel =
           audioChannel ??
           const MethodChannel(AppleAudioIoService.methodChannelName),
       _filesChannel =
           filesChannel ??
           const MethodChannel(AppleFileStorageAdapter.methodChannelName);

  final bool _isIos;
  final MethodChannel _audioChannel;
  final MethodChannel _filesChannel;

  @override
  ChirpHostPlatform get hostPlatform =>
      _isIos ? ChirpHostPlatform.ios : ChirpHostPlatform.macos;

  @override
  List<String> get requiredPlatformPermissionKeys => _isIos
      ? const <String>[
          'NSMicrophoneUsageDescription',
          'NSPhotoLibraryUsageDescription',
          'LSSupportsOpeningDocumentsInPlace',
        ]
      : const <String>[
          'NSMicrophoneUsageDescription',
          'com.apple.security.device.audio-input',
          'com.apple.security.files.user-selected.read-write',
        ];

  @override
  Future<bool> hasMicrophonePermission() async {
    try {
      return (await _audioChannel.invokeMethod<bool>(
            'hasMicrophonePermission',
          )) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<bool> requestMicrophonePermission() async {
    try {
      return (await _audioChannel.invokeMethod<bool>(
            'requestMicrophonePermission',
          )) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<bool> hasAttachmentLibraryPermission() async {
    try {
      return (await _filesChannel.invokeMethod<bool>(
            'hasPhotoPermission',
          )) ??
          false;
    } on MissingPluginException {
      return false;
    }
  }
}

/// Programmatic readiness matrix reporting exact implemented vs missing
/// native components across Windows, Android, macOS, and iOS.
abstract final class ChirpPlatformReadiness {
  static PlatformReadinessReport forPlatform(ChirpHostPlatform platform) {
    return switch (platform) {
      ChirpHostPlatform.windows => const PlatformReadinessReport(
        platform: ChirpHostPlatform.windows,
        audioBackendReady: true,
        keystoreBackendReady: true,
        filePickerReady: true,
        ggwaveNativeReady: true,
        audioImplementationSummary: 'Win32 WinMM (winmm.dll FFI isolate)',
        keystoreImplementationSummary: 'Win32 DPAPI (crypt32.dll CryptProtectData)',
        fileAccessSummary: 'Win32 comdlg32 GetOpenFileNameW + %LOCALAPPDATA%',
        requiredNativeComponents: <String>[],
        requiredEntitlementsAndKeys: <String>[],
      ),
      ChirpHostPlatform.android => const PlatformReadinessReport(
        platform: ChirpHostPlatform.android,
        audioBackendReady: true,
        keystoreBackendReady: true,
        filePickerReady: true,
        ggwaveNativeReady: true,
        audioImplementationSummary:
            'AndroidAudioPlugin.kt (AudioRecord + AudioTrack 48 kHz mono float32)',
        keystoreImplementationSummary:
            'AndroidSecureStoragePlugin.kt (AndroidKeyStore AES-256-GCM wrapped)',
        fileAccessSummary:
            'AndroidFilePlugin.kt (SAF / Photo Picker + scoped storage)',
        requiredNativeComponents: <String>[],
        requiredEntitlementsAndKeys: <String>[
          'android.permission.RECORD_AUDIO',
        ],
      ),
      ChirpHostPlatform.macos => const PlatformReadinessReport(
        platform: ChirpHostPlatform.macos,
        audioBackendReady: false,
        keystoreBackendReady: false,
        filePickerReady: false,
        ggwaveNativeReady: false,
        audioImplementationSummary:
            'UNCOMPILED until Xcode on macOS builds Runner: Dart adapter & AppleAudioPlugin.swift (AVAudioEngine + CoreAudio 48 kHz mono) written in macos/Runner.',
        keystoreImplementationSummary:
            'UNCOMPILED until Xcode on macOS builds Runner: Dart adapter & AppleKeychainPlugin.swift (Security.framework) written in macos/Runner.',
        fileAccessSummary:
            'UNCOMPILED until Xcode on macOS builds Runner: Dart adapter & AppleFilesPlugin.swift (NSOpenPanel + sandbox) written in macos/Runner.',
        requiredNativeComponents: <String>[
          'Compile macos/Runner with Xcode on macOS (AppleAudioPlugin.swift, AppleKeychainPlugin.swift, AppleFilesPlugin.swift, ggwave.cpp)',
          'Verify universal arm64+x86_64 libggwave / symbol table on real macOS hardware',
        ],
        requiredEntitlementsAndKeys: <String>[
          'Info.plist: NSMicrophoneUsageDescription',
          'Entitlements: com.apple.security.app-sandbox',
          'Entitlements: com.apple.security.device.audio-input',
          'Entitlements: com.apple.security.files.user-selected.read-write',
        ],
      ),
      ChirpHostPlatform.ios => const PlatformReadinessReport(
        platform: ChirpHostPlatform.ios,
        audioBackendReady: false,
        keystoreBackendReady: false,
        filePickerReady: false,
        ggwaveNativeReady: false,
        audioImplementationSummary:
            'UNCOMPILED until Xcode on macOS builds Runner: Dart adapter & AppleAudioPlugin.swift (AVAudioSession .measurement + AVAudioEngine 48 kHz mono) written in ios/Runner.',
        keystoreImplementationSummary:
            'UNCOMPILED until Xcode on macOS builds Runner: Dart adapter & AppleKeychainPlugin.swift (Security.framework) written in ios/Runner.',
        fileAccessSummary:
            'UNCOMPILED until Xcode on macOS builds Runner: Dart adapter & AppleFilesPlugin.swift (PHPicker + UIDocumentPicker) written in ios/Runner.',
        requiredNativeComponents: <String>[
          'Compile ios/Runner with Xcode on macOS (AppleAudioPlugin.swift, AppleKeychainPlugin.swift, AppleFilesPlugin.swift, ggwave.cpp)',
          'Verify AVAudioSession 48 kHz hardware audio & GGWave on physical iOS device',
        ],
        requiredEntitlementsAndKeys: <String>[
          'Info.plist: NSMicrophoneUsageDescription',
          'Info.plist: NSPhotoLibraryUsageDescription',
          'Info.plist: LSSupportsOpeningDocumentsInPlace / UISupportsDocumentBrowser',
        ],
      ),
      _ => PlatformReadinessReport(
        platform: platform,
        audioBackendReady: false,
        keystoreBackendReady: false,
        filePickerReady: false,
        ggwaveNativeReady: false,
        audioImplementationSummary: 'No native audio backend configured.',
        keystoreImplementationSummary: 'Volatile MemorySecureKeyStorage only.',
        fileAccessSummary: 'System temp fallback only.',
        requiredNativeComponents: const <String>[],
        requiredEntitlementsAndKeys: const <String>[],
      ),
    };
  }
}
