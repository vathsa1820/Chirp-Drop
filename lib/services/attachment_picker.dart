import 'dart:io' show Directory, File, Platform;

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';

import 'platform/apple_platform_adapters.dart';
import 'platform/platform_interfaces.dart';
import 'windows_file_picker.dart';

export 'platform/platform_interfaces.dart'
    show AttachmentPickSource, PickedAttachment;

/// Cached platform storage directories resolved cleanly on Android & Apple hosts.
class PlatformStoragePaths {
  static const MethodChannel _androidChannel = MethodChannel(
    'chirpdrop/android_files',
  );
  static const MethodChannel _appleChannel = MethodChannel(
    AppleFileStorageAdapter.methodChannelName,
  );

  static String? _cachedAndroidReceiveDir;
  static String? _cachedAndroidResumeDir;
  static String? _cachedAppleDocumentsDir;
  static String? _cachedAppleAppSupportDir;

  static String? get cachedAndroidReceiveDir => _cachedAndroidReceiveDir;
  static String? get cachedAndroidResumeDir => _cachedAndroidResumeDir;
  static String? get cachedAppleDocumentsDir => _cachedAppleDocumentsDir;
  static String? get cachedAppleAppSupportDir => _cachedAppleAppSupportDir;

  /// Populates app-scoped directories (`filesDir` / Downloads on Android;
  /// `NSDocumentDirectory` / `NSApplicationSupportDirectory` on iOS & macOS)
  /// without throwing in headless tests or unsupported hosts.
  static Future<void> ensureInitialized() async {
    if (Platform.isAndroid) {
      if (_cachedAndroidReceiveDir != null && _cachedAndroidResumeDir != null) {
        return;
      }
      try {
        final raw = await _androidChannel.invokeMapMethod<String, dynamic>(
          'getStorageDirectories',
        );
        final receive = raw?['receiveDir'];
        final resume = raw?['resumeDir'];
        if (receive is String && receive.trim().isNotEmpty) {
          _cachedAndroidReceiveDir = receive.trim();
        }
        if (resume is String && resume.trim().isNotEmpty) {
          _cachedAndroidResumeDir = resume.trim();
        }
      } catch (_) {
        // Fall back safely to Directory.systemTemp if channel isn't attached.
      }
      return;
    }

    if (Platform.isIOS || Platform.isMacOS) {
      if (_cachedAppleDocumentsDir != null &&
          _cachedAppleAppSupportDir != null) {
        return;
      }
      try {
        final raw = await _appleChannel.invokeMapMethod<String, dynamic>(
          'getStorageDirectories',
        );
        final docs = raw?['documentsDir'];
        final support = raw?['appSupportDir'];
        if (docs is String && docs.trim().isNotEmpty) {
          _cachedAppleDocumentsDir = docs.trim();
        }
        if (support is String && support.trim().isNotEmpty) {
          _cachedAppleAppSupportDir = support.trim();
        }
      } catch (_) {
        // Fall back safely when native Apple Swift plugin isn't attached.
      }
    }
  }

  /// Resolves the Android save directory for completed downloads safely.
  static Future<Directory> getAndroidReceiveDirectory() async {
    await ensureInitialized();
    final dirPath =
        _cachedAndroidReceiveDir ??
        '${Directory.systemTemp.path}${Platform.pathSeparator}ChirpDrop';
    final target = Directory(dirPath);
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    return target;
  }

  /// Resolves the sandboxed iOS / macOS save directory safely.
  static Future<Directory> getAppleReceiveDirectory() async {
    await ensureInitialized();
    final base = _cachedAppleDocumentsDir;
    // AppleFilesPlugin returns `<Documents>/ChirpDrop`; append `/ChirpDrop` only
    // if the native plugin did not provide a ChripDrop-scoped directory.
    final dirPath = (base != null && base.isNotEmpty)
        ? base
        : '${Directory.systemTemp.path}${Platform.pathSeparator}ChirpDrop';
    final target = Directory(dirPath);
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    return target;
  }
}

/// Cross-platform attachment picker delegating to Windows `GetOpenFileNameW`,
/// Android native Photo Picker / SAF (`chirpdrop/android_files`), and prepared
/// Apple `NSOpenPanel`/`UIDocumentPicker`/`PHPicker` adapter (`chirpdrop/apple_files`).
class AttachmentPickerService {
  static const MethodChannel _channel = MethodChannel('chirpdrop/android_files');

  /// Picks an image or general document across Android and Windows without
  /// modifying or recompressing the underlying file bytes.
  static Future<PickedAttachment?> pickAttachment({
    AttachmentPickSource source = AttachmentPickSource.document,
    Future<String?> Function()? windowsFilePickerOverride,
    Future<String?> Function()? windowsImagePickerOverride,
  }) async {
    if (Platform.isAndroid) {
      final method = source == AttachmentPickSource.gallery
          ? 'pickImage'
          : 'pickDocument';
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

    if (Platform.isWindows) {
      final picker = source == AttachmentPickSource.gallery
          ? (windowsImagePickerOverride ?? pickImageWithSystemDialog)
          : (windowsFilePickerOverride ?? pickFileWithSystemDialog);
      final path = await picker();
      if (path == null || path.trim().isEmpty) return null;
      final file = File(path);
      if (!await file.exists()) {
        throw StateError('Selected file does not exist: $path');
      }
      return PickedAttachment(
        path: file.path,
        fileName: _baseName(file.path),
        sizeBytes: await file.length(),
        isTemporary: false,
      );
    }

    if (Platform.isIOS || Platform.isMacOS) {
      return AppleFileStorageAdapter(isIos: Platform.isIOS).pickAttachment(
        source: source,
      );
    }

    throw UnsupportedError(
      'Native attachment picking is not implemented for ${Platform.operatingSystem}.',
    );
  }

  /// Convenience default path picker compatible with [AcousticSendController].
  static Future<String?> pickDefaultFilePath() async {
    final picked = await pickAttachment(source: AttachmentPickSource.document);
    return picked?.path;
  }

  /// Safely deletes temporary staged Android cache files after use or cancel.
  /// Never removes user files on Windows (`isTemporary == false`).
  static Future<void> cleanupPickedAttachment(
    PickedAttachment? attachment,
  ) async {
    if (attachment == null || !attachment.isTemporary) {
      return;
    }
    await cleanupTemporaryPath(attachment.path);
  }

  /// Deletes a temporary staged Android file path if under Android cache staging.
  static Future<void> cleanupTemporaryPath(String path) async {
    _evictImageCacheForPath(path);
    if (Platform.isAndroid) {
      try {
        await _channel.invokeMethod<bool>('cleanupTempFile', {
          'path': path,
        });
        return;
      } catch (_) {
        // Fall through to local delete attempt below.
      }
    }
    if (Platform.isIOS || Platform.isMacOS) {
      await AppleFileStorageAdapter(
        isIos: Platform.isIOS,
      ).cleanupTemporaryPath(path);
      return;
    }
    final f = File(path);
    for (int attempt = 0; attempt < 3; attempt++) {
      try {
        if (await f.exists()) {
          await f.delete();
        }
        return;
      } catch (_) {
        if (attempt < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }
    }
  }

  static void _evictImageCacheForPath(String path) {
    try {
      final cache = PaintingBinding.instance.imageCache;
      final provider = FileImage(File(path));
      cache.evict(provider);
      cache.evict(ResizeImage.resizeIfNeeded(224, null, provider));
      cache.evict(ResizeImage.resizeIfNeeded(720, null, provider));
      cache.evict(ResizeImage.resizeIfNeeded(1600, null, provider));
    } catch (_) {
      // PaintingBinding may not be initialized in pure Dart unit tests.
    }
  }

  static String _baseName(String path) {
    final norm = path.replaceAll('\\', '/');
    final idx = norm.lastIndexOf('/');
    return idx >= 0 ? norm.substring(idx + 1) : norm;
  }
}
