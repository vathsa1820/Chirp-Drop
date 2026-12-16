import 'dart:io' show Directory, File, Platform;

import 'package:flutter/foundation.dart';

import '../audio_models.dart';
import '../audio_service.dart';
import '../security/secure_key_storage.dart';

/// Host OS classification used for clean platform routing without leaking
/// Windows FFI or Android plugin details into shared modem/transfer logic.
enum ChirpHostPlatform {
  windows,
  android,
  macos,
  ios,
  linux,
  other,
}

ChirpHostPlatform detectHostPlatform({String? operatingSystemOverride}) {
  final os = (operatingSystemOverride ?? Platform.operatingSystem).toLowerCase();
  return switch (os) {
    'windows' => ChirpHostPlatform.windows,
    'android' => ChirpHostPlatform.android,
    'macos' => ChirpHostPlatform.macos,
    'ios' => ChirpHostPlatform.ios,
    'linux' => ChirpHostPlatform.linux,
    _ => ChirpHostPlatform.other,
  };
}

/// Selection intent for attaching a photo/image or general document/file.
enum AttachmentPickSource {
  gallery,
  document,
}

/// Metadata for a locally accessible selected file ready for preview and transfer.
@immutable
class PickedAttachment {
  const PickedAttachment({
    required this.path,
    required this.fileName,
    required this.sizeBytes,
    this.mimeType,
    this.isTemporary = false,
  });

  final String path;
  final String fileName;
  final int sizeBytes;
  final String? mimeType;
  final bool isTemporary;

  File get file => File(path);
}

/// Pure interface for creating platform [AudioIoService] backends without
/// pulling OS-specific backend files into shared domain code.
abstract interface class PlatformAudioServiceProvider {
  ChirpHostPlatform get hostPlatform;
  bool get hasNativeAudioSupport;

  AudioIoService createAudioService({
    AudioFormat format = AudioFormat.ofdmDefault,
  });
}

/// Pure interface for OS-backed secret key storage (`DPAPI`, `AndroidKeyStore`,
/// Apple Keychain, or in-memory fallback for tests).
abstract interface class PlatformKeyStorageProvider {
  ChirpHostPlatform get hostPlatform;
  bool get hasHardwareOrOsKeystore;

  SecureKeyStorage createKeyStorage({Directory? overrideDirectory});
}

/// Pure interface for microphone/library permissions and OS device capabilities.
abstract interface class PlatformDevicePermissionService {
  ChirpHostPlatform get hostPlatform;

  Future<bool> hasMicrophonePermission();
  Future<bool> requestMicrophonePermission();
  Future<bool> hasAttachmentLibraryPermission();
  List<String> get requiredPlatformPermissionKeys;
}

/// Pure interface for platform attachment picking, sandbox-safe directories,
/// and temporary attachment cleanup.
abstract interface class PlatformFileAccessService {
  ChirpHostPlatform get hostPlatform;
  bool get hasNativeFilePicker;

  Future<PickedAttachment?> pickAttachment({
    AttachmentPickSource source = AttachmentPickSource.document,
  });

  Future<Directory> resolveReceiveDirectory();
  Directory resolveResumeStagingDirectory();
  Directory resolveSenderResumeDirectory();
  Future<void> cleanupTemporaryPath(String path);
}

/// Factual readiness and native build requirement status per host platform.
@immutable
class PlatformReadinessReport {
  const PlatformReadinessReport({
    required this.platform,
    required this.audioBackendReady,
    required this.keystoreBackendReady,
    required this.filePickerReady,
    required this.ggwaveNativeReady,
    required this.audioImplementationSummary,
    required this.keystoreImplementationSummary,
    required this.fileAccessSummary,
    required this.requiredNativeComponents,
    required this.requiredEntitlementsAndKeys,
  });

  final ChirpHostPlatform platform;
  final bool audioBackendReady;
  final bool keystoreBackendReady;
  final bool filePickerReady;
  final bool ggwaveNativeReady;
  final String audioImplementationSummary;
  final String keystoreImplementationSummary;
  final String fileAccessSummary;
  final List<String> requiredNativeComponents;
  final List<String> requiredEntitlementsAndKeys;

  bool get isFullyImplementedAndBuildable =>
      audioBackendReady &&
      keystoreBackendReady &&
      filePickerReady &&
      ggwaveNativeReady;
}
