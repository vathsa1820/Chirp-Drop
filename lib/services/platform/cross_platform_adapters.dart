import 'dart:io' show Directory, File, Platform;

import 'package:flutter/services.dart';

import '../attachment_picker.dart';
import '../src/android_audio_backend.dart';
import '../src/winmm_audio_backend.dart';
import 'apple_platform_adapters.dart';
import 'platform_interfaces.dart';

/// Real Windows desktop permission adapter checking WinMM capture availability.
class WindowsDevicePermissionService implements PlatformDevicePermissionService {
  WindowsDevicePermissionService({WindowsAudioTransport? transport})
    : _transport = transport ?? const WinmmAudioTransport();

  final WindowsAudioTransport _transport;

  @override
  ChirpHostPlatform get hostPlatform => ChirpHostPlatform.windows;

  @override
  List<String> get requiredPlatformPermissionKeys => const <String>[
    'Windows Microphone Privacy Setting',
  ];

  @override
  Future<bool> hasMicrophonePermission() async {
    try {
      return await _transport.hasMicrophonePermission();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> requestMicrophonePermission() => hasMicrophonePermission();

  @override
  Future<bool> hasAttachmentLibraryPermission() async => true;
}

/// Real Android runtime permission adapter querying `AndroidAudioPlugin.kt`
/// (`RECORD_AUDIO` without prompting on read, prompting on request).
class AndroidDevicePermissionService implements PlatformDevicePermissionService {
  AndroidDevicePermissionService({MethodChannelAndroidAudioTransport? transport})
    : _transport = transport ?? MethodChannelAndroidAudioTransport();

  final MethodChannelAndroidAudioTransport _transport;

  @override
  ChirpHostPlatform get hostPlatform => ChirpHostPlatform.android;

  @override
  List<String> get requiredPlatformPermissionKeys => const <String>[
    'android.permission.RECORD_AUDIO',
  ];

  @override
  Future<bool> hasMicrophonePermission() async {
    try {
      final state = await _transport.getMicrophonePermissionState();
      return state.granted;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> requestMicrophonePermission() async {
    try {
      return await _transport.hasMicrophonePermission();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> hasAttachmentLibraryPermission() async {
    // Android Photo Picker and Storage Access Framework do not require broad
    // storage runtime permissions.
    return true;
  }
}

/// Real Windows file picker & app storage adapter implementing [PlatformFileAccessService].
class WindowsFileStorageAdapter implements PlatformFileAccessService {
  WindowsFileStorageAdapter({
    this.filePickerOverride,
    this.imagePickerOverride,
  });

  final Future<String?> Function()? filePickerOverride;
  final Future<String?> Function()? imagePickerOverride;

  @override
  ChirpHostPlatform get hostPlatform => ChirpHostPlatform.windows;

  @override
  bool get hasNativeFilePicker => true;

  @override
  Future<PickedAttachment?> pickAttachment({
    AttachmentPickSource source = AttachmentPickSource.document,
  }) {
    return AttachmentPickerService.pickAttachment(
      source: source,
      windowsFilePickerOverride: filePickerOverride,
      windowsImagePickerOverride: imagePickerOverride,
    );
  }

  static String _windowsAppDataBase() {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData != null && localAppData.trim().isNotEmpty) {
      return '$localAppData${Platform.pathSeparator}ChirpDrop';
    }
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    if (home != null && home.trim().isNotEmpty) {
      return '$home${Platform.pathSeparator}.chirpdrop';
    }
    return Directory.systemTemp.path;
  }

  @override
  Future<Directory> resolveReceiveDirectory() async {
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    final baseDir = (home != null && home.trim().isNotEmpty)
        ? Directory('$home${Platform.pathSeparator}Downloads')
        : Directory.systemTemp;
    final target = Directory('${baseDir.path}${Platform.pathSeparator}ChirpDrop');
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    return target;
  }

  @override
  Directory resolveResumeStagingDirectory() => Directory(
    '${_windowsAppDataBase()}${Platform.pathSeparator}partial_transfers',
  );

  @override
  Directory resolveSenderResumeDirectory() => Directory(
    '${_windowsAppDataBase()}${Platform.pathSeparator}sender_transfers',
  );

  @override
  Future<void> cleanupTemporaryPath(String path) async {
    // Only delete files inside OS temp; never remove user-owned desktop files.
    final tempRoot = Directory.systemTemp.path.toLowerCase();
    if (!path.toLowerCase().startsWith(tempRoot)) {
      return;
    }
    final file = File(path);
    if (await file.exists()) {
      await file.delete();
    }
  }
}

/// Real Android SAF/Photo Picker & app-scoped storage adapter implementing
/// [PlatformFileAccessService].
class AndroidFileStorageAdapter implements PlatformFileAccessService {
  AndroidFileStorageAdapter({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(methodChannelName);

  static const String methodChannelName = 'chirpdrop/android_files';

  final MethodChannel _channel;

  @override
  ChirpHostPlatform get hostPlatform => ChirpHostPlatform.android;

  @override
  bool get hasNativeFilePicker => true;

  @override
  Future<PickedAttachment?> pickAttachment({
    AttachmentPickSource source = AttachmentPickSource.document,
  }) async {
    final method =
        source == AttachmentPickSource.gallery ? 'pickImage' : 'pickDocument';
    final result = await _channel.invokeMapMethod<String, dynamic>(method);
    if (result == null) return null;
    final path = result['path'];
    if (path is! String || path.trim().isEmpty) return null;
    final file = File(path);
    if (!await file.exists()) {
      throw StateError('Staged Android attachment file is missing: $path');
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
  }

  @override
  Future<Directory> resolveReceiveDirectory() async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'getStorageDirectories',
      );
      final receive = raw?['receiveDir'];
      if (receive is String && receive.trim().isNotEmpty) {
        final dir = Directory(receive.trim());
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }
        return dir;
      }
    } catch (_) {}
    return PlatformStoragePaths.getAndroidReceiveDirectory();
  }

  @override
  Directory resolveResumeStagingDirectory() {
    final base =
        PlatformStoragePaths.cachedAndroidResumeDir ??
        Directory.systemTemp.path;
    return Directory('$base${Platform.pathSeparator}partial_transfers');
  }

  @override
  Directory resolveSenderResumeDirectory() {
    final base =
        PlatformStoragePaths.cachedAndroidResumeDir ??
        Directory.systemTemp.path;
    return Directory('$base${Platform.pathSeparator}sender_transfers');
  }

  @override
  Future<void> cleanupTemporaryPath(String path) =>
      AttachmentPickerService.cleanupTemporaryPath(path);

  static String _baseName(String path) {
    final norm = path.replaceAll('\\', '/');
    final idx = norm.lastIndexOf('/');
    return idx >= 0 ? norm.substring(idx + 1) : norm;
  }
}

/// Selects the native [PlatformDevicePermissionService] for the active OS
/// (or [hostOverride] for cross-platform adapter verification).
PlatformDevicePermissionService createPlatformPermissionService({
  ChirpHostPlatform? hostOverride,
}) {
  final host = hostOverride ?? detectHostPlatform();
  return switch (host) {
    ChirpHostPlatform.windows => WindowsDevicePermissionService(),
    ChirpHostPlatform.android => AndroidDevicePermissionService(),
    ChirpHostPlatform.macos => AppleDevicePermissionService(isIos: false),
    ChirpHostPlatform.ios => AppleDevicePermissionService(isIos: true),
    _ => throw UnsupportedError(
      'No native permission adapter is implemented for '
      '${host.name} (${Platform.operatingSystem}).',
    ),
  };
}

/// Selects the native [PlatformFileAccessService] for the active OS
/// (or [hostOverride] for cross-platform adapter verification).
PlatformFileAccessService createPlatformFileAccessService({
  ChirpHostPlatform? hostOverride,
}) {
  final host = hostOverride ?? detectHostPlatform();
  return switch (host) {
    ChirpHostPlatform.windows => WindowsFileStorageAdapter(),
    ChirpHostPlatform.android => AndroidFileStorageAdapter(),
    ChirpHostPlatform.macos => AppleFileStorageAdapter(isIos: false),
    ChirpHostPlatform.ios => AppleFileStorageAdapter(isIos: true),
    _ => throw UnsupportedError(
      'No native file-access adapter is implemented for '
      '${host.name} (${Platform.operatingSystem}).',
    ),
  };
}
