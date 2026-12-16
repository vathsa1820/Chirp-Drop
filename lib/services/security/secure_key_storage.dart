import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../platform/apple_platform_adapters.dart';
import '../platform/platform_interfaces.dart';
import 'chirp_crypto.dart';
import 'src/windows_dpapi_key_storage.dart';

/// Platform-agnostic interface for storing long-term X25519 private keys,
/// paired root keys, and replay counters securely.
abstract interface class SecureKeyStorage {
  String get backendName;
  bool get isHardwareOrOsProtected;

  Future<Uint8List?> readSecret(String key);
  Future<void> writeSecret(String key, Uint8List value);
  Future<void> deleteSecret(String key);
  Future<List<String>> listKeys({String prefix = ''});
  Future<void> clearAll();
}

/// Optional synchronous capability for local FFI/in-memory stores (Windows DPAPI,
/// test memory store) so synchronous disk staging operations work cleanly alongside
/// async `MethodChannel` stores ([AndroidKeystoreStorage], Apple Keychain) which
/// pre-fetch keys asynchronously before staging begins.
abstract interface class SyncSecureKeyStorage implements SecureKeyStorage {
  Uint8List? readSecretSync(String key);
  void writeSecretSync(String key, Uint8List value);
  void deleteSecretSync(String key);
  List<String> listKeysSync({String prefix = ''});
}

/// Ephemeral in-memory key store for unit tests and stateless sessions.
/// Zeros byte arrays explicitly when keys are removed or cleared.
class MemorySecureKeyStorage implements SyncSecureKeyStorage {
  final Map<String, Uint8List> _entries = <String, Uint8List>{};

  @override
  String get backendName => 'MemorySecureKeyStorage (volatile)';

  @override
  bool get isHardwareOrOsProtected => false;

  @override
  Uint8List? readSecretSync(String key) {
    final stored = _entries[key];
    return stored == null ? null : Uint8List.fromList(stored);
  }

  @override
  void writeSecretSync(String key, Uint8List value) {
    final prev = _entries[key];
    if (prev != null) {
      ChirpCryptoUtils.zeroBytes(prev);
    }
    _entries[key] = Uint8List.fromList(value);
  }

  @override
  void deleteSecretSync(String key) {
    final prev = _entries.remove(key);
    ChirpCryptoUtils.zeroBytes(prev);
  }

  @override
  List<String> listKeysSync({String prefix = ''}) {
    return _entries.keys
        .where((k) => k.startsWith(prefix))
        .toList(growable: false)
      ..sort();
  }

  @override
  Future<Uint8List?> readSecret(String key) async => readSecretSync(key);

  @override
  Future<void> writeSecret(String key, Uint8List value) async =>
      writeSecretSync(key, value);

  @override
  Future<void> deleteSecret(String key) async => deleteSecretSync(key);

  @override
  Future<List<String>> listKeys({String prefix = ''}) async =>
      listKeysSync(prefix: prefix);

  @override
  Future<void> clearAll() async {
    for (final v in _entries.values) {
      ChirpCryptoUtils.zeroBytes(v);
    }
    _entries.clear();
  }
}

/// Windows OS-protected key storage using Win32 DPAPI (`CryptProtectData`)
/// and persisted user-scoped encrypted blobs.
class WindowsDpapiKeyStorage implements SyncSecureKeyStorage {
  WindowsDpapiKeyStorage({Directory? storageDirectory})
    : _dirOverride = storageDirectory;

  final Directory? _dirOverride;

  @override
  String get backendName => 'Windows DPAPI (crypt32.dll)';

  @override
  bool get isHardwareOrOsProtected => true;

  Directory _resolveDir() {
    if (_dirOverride != null) {
      return _dirOverride;
    }
    final localAppData =
        Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
    return Directory(
      '$localAppData${Platform.pathSeparator}ChirpDrop2'
      '${Platform.pathSeparator}secure_keys',
    );
  }

  String _encodeKeyFileName(String key) {
    return '${ChirpCryptoUtils.encodeBase64UrlNoPad(utf8.encode(key))}.dpapi';
  }

  String? _decodeKeyFileName(String fileName) {
    if (!fileName.endsWith('.dpapi')) return null;
    final stem = fileName.substring(0, fileName.length - '.dpapi'.length);
    try {
      return utf8.decode(ChirpCryptoUtils.decodeBase64UrlNoPad(stem));
    } catch (_) {
      return null;
    }
  }

  @override
  Uint8List? readSecretSync(String key) {
    final file = File(
      '${_resolveDir().path}${Platform.pathSeparator}${_encodeKeyFileName(key)}',
    );
    if (!file.existsSync()) {
      return null;
    }
    final protected = file.readAsBytesSync();
    if (protected.isEmpty) return null;
    return WindowsDpapiBackend.instance.unprotect(protected);
  }

  @override
  void writeSecretSync(String key, Uint8List value) {
    final dir = _resolveDir();
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final protected = WindowsDpapiBackend.instance.protect(value);
    final file = File(
      '${dir.path}${Platform.pathSeparator}${_encodeKeyFileName(key)}',
    );
    final tmp = File('${file.path}.tmp');
    try {
      tmp.writeAsBytesSync(protected, flush: true);
      if (file.existsSync()) {
        file.deleteSync();
      }
      tmp.renameSync(file.path);
    } finally {
      ChirpCryptoUtils.zeroBytes(protected);
      if (tmp.existsSync()) {
        try {
          final len = tmp.lengthSync();
          if (len > 0) tmp.writeAsBytesSync(Uint8List(len), flush: true);
          tmp.deleteSync();
        } catch (_) {}
      }
    }
  }

  @override
  void deleteSecretSync(String key) {
    final file = File(
      '${_resolveDir().path}${Platform.pathSeparator}${_encodeKeyFileName(key)}',
    );
    if (file.existsSync()) {
      try {
        final len = file.lengthSync();
        if (len > 0) {
          file.writeAsBytesSync(Uint8List(len), flush: true);
        }
      } catch (_) {}
      file.deleteSync();
    }
  }

  @override
  List<String> listKeysSync({String prefix = ''}) {
    final dir = _resolveDir();
    if (!dir.existsSync()) return const <String>[];
    final out = <String>[];
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.isNotEmpty
          ? entity.uri.pathSegments.last
          : '';
      final decoded = _decodeKeyFileName(name);
      if (decoded != null && decoded.startsWith(prefix)) {
        out.add(decoded);
      }
    }
    out.sort();
    return out;
  }

  @override
  Future<Uint8List?> readSecret(String key) async {
    final file = File(
      '${_resolveDir().path}${Platform.pathSeparator}${_encodeKeyFileName(key)}',
    );
    if (!await file.exists()) {
      return null;
    }
    final protected = await file.readAsBytes();
    if (protected.isEmpty) return null;
    return WindowsDpapiBackend.instance.unprotect(protected);
  }

  @override
  Future<void> writeSecret(String key, Uint8List value) async {
    final dir = _resolveDir();
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final protected = WindowsDpapiBackend.instance.protect(value);
    final file = File(
      '${dir.path}${Platform.pathSeparator}${_encodeKeyFileName(key)}',
    );
    final tmp = File('${file.path}.tmp');
    try {
      await tmp.writeAsBytes(protected, flush: true);
      if (await file.exists()) {
        await file.delete();
      }
      await tmp.rename(file.path);
    } finally {
      ChirpCryptoUtils.zeroBytes(protected);
      if (await tmp.exists()) {
        try {
          final len = await tmp.length();
          if (len > 0) await tmp.writeAsBytes(Uint8List(len), flush: true);
          await tmp.delete();
        } catch (_) {}
      }
    }
  }

  @override
  Future<void> deleteSecret(String key) async {
    final file = File(
      '${_resolveDir().path}${Platform.pathSeparator}${_encodeKeyFileName(key)}',
    );
    if (await file.exists()) {
      try {
        final len = await file.length();
        if (len > 0) {
          await file.writeAsBytes(Uint8List(len), flush: true);
        }
      } catch (_) {}
      await file.delete();
    }
  }

  @override
  Future<List<String>> listKeys({String prefix = ''}) async {
    final dir = _resolveDir();
    if (!await dir.exists()) return const <String>[];
    final out = <String>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.isNotEmpty
          ? entity.uri.pathSegments.last
          : '';
      final decoded = _decodeKeyFileName(name);
      if (decoded != null && decoded.startsWith(prefix)) {
        out.add(decoded);
      }
    }
    out.sort();
    return out;
  }

  @override
  Future<void> clearAll() async {
    final dir = _resolveDir();
    if (!await dir.exists()) return;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File &&
          (entity.path.endsWith('.dpapi') ||
              entity.path.endsWith('.dpapi.tmp'))) {
        try {
          final len = await entity.length();
          if (len > 0) {
            await entity.writeAsBytes(Uint8List(len), flush: true);
          }
        } catch (_) {}
        try {
          await entity.delete();
        } catch (_) {}
      }
    }
  }
}

/// Android hardware-backed keystore storage backed by `AndroidSecureStoragePlugin`
/// (`AndroidKeyStore` non-exportable AES-256-GCM wrapping key).
class AndroidKeystoreStorage implements SecureKeyStorage {
  AndroidKeystoreStorage({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(methodChannelName);

  static const String methodChannelName = 'chirpdrop/android_keystore';

  final MethodChannel _channel;

  @override
  String get backendName => 'AndroidKeyStore (AES-256-GCM wrapped)';

  @override
  bool get isHardwareOrOsProtected => true;

  @override
  Future<Uint8List?> readSecret(String key) async {
    final res = await _channel.invokeMethod<Uint8List>('readSecret', {
      'key': key,
    });
    return res == null ? null : Uint8List.fromList(res);
  }

  @override
  Future<void> writeSecret(String key, Uint8List value) async {
    await _channel.invokeMethod<void>('writeSecret', {
      'key': key,
      'value': Uint8List.fromList(value),
    });
  }

  @override
  Future<void> deleteSecret(String key) async {
    await _channel.invokeMethod<void>('deleteSecret', {'key': key});
  }

  @override
  Future<List<String>> listKeys({String prefix = ''}) async {
    final keys = await _channel.invokeListMethod<String>('listKeys', {
      'prefix': prefix,
    });
    return (keys ?? const <String>[])..sort();
  }

  @override
  Future<void> clearAll() async {
    await _channel.invokeMethod<void>('clearAll');
  }
}

/// Selects the strongest OS-protected key storage backend for the active platform
/// (or [hostOverride] for cross-platform readiness verification).
SecureKeyStorage createPlatformSecureKeyStorage({
  Directory? windowsStorageDirectory,
  ChirpHostPlatform? hostOverride,
}) {
  final host = hostOverride ?? detectHostPlatform();
  return switch (host) {
    ChirpHostPlatform.windows =>
      WindowsDpapiKeyStorage(storageDirectory: windowsStorageDirectory),
    ChirpHostPlatform.android => AndroidKeystoreStorage(),
    ChirpHostPlatform.macos || ChirpHostPlatform.ios =>
      AppleKeychainKeyStorage(),
    _ => MemorySecureKeyStorage(),
  };
}
