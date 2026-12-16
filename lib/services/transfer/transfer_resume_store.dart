import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../attachment_picker.dart';
import '../security/chirp_crypto.dart';
import '../security/secure_key_storage.dart';
import 'sha256.dart';
import 'staging_crypto.dart';
import 'transfer_models.dart';

/// Status of checking local storage when recovering or matching incoming `META`.
enum ResumeLookupStatus {
  none,
  matched,
  incompatible,
  corrupted,
}

/// Summary of an incomplete checkpoint discovered on local storage.
class PersistedTransferSummary {
  const PersistedTransferSummary({
    required this.checkpointDir,
    required this.metadata,
    required this.verifiedChunkCount,
    required this.verifiedBytes,
    required this.corruptedChunkSequences,
    required this.updatedAtUtc,
  });

  final Directory checkpointDir;
  final FileTransferMetadata metadata;
  final int verifiedChunkCount;
  final int verifiedBytes;
  final List<int> corruptedChunkSequences;
  final DateTime updatedAtUtc;

  int get remainingChunkCount => metadata.chunkCount - verifiedChunkCount;
}

/// Result returned when matching incoming `META` against persisted checkpoints.
class ResumeLookupResult {
  const ResumeLookupResult._({
    required this.status,
    this.metadata,
    this.verifiedChunks = const <int, Uint8List>{},
    this.corruptedSequences = const <int>[],
    this.errorMessage,
    this.checkpointDir,
  });

  const ResumeLookupResult.none()
    : this._(status: ResumeLookupStatus.none);

  const ResumeLookupResult.matched({
    required FileTransferMetadata metadata,
    required Map<int, Uint8List> verifiedChunks,
    required List<int> corruptedSequences,
    required Directory checkpointDir,
  }) : this._(
         status: ResumeLookupStatus.matched,
         metadata: metadata,
         verifiedChunks: verifiedChunks,
         corruptedSequences: corruptedSequences,
         checkpointDir: checkpointDir,
       );

  const ResumeLookupResult.incompatible({
    required String errorMessage,
    FileTransferMetadata? metadata,
    Directory? checkpointDir,
  }) : this._(
         status: ResumeLookupStatus.incompatible,
         errorMessage: errorMessage,
         metadata: metadata,
         checkpointDir: checkpointDir,
       );

  const ResumeLookupResult.corrupted({
    required String errorMessage,
    Directory? checkpointDir,
  }) : this._(
         status: ResumeLookupStatus.corrupted,
         errorMessage: errorMessage,
         checkpointDir: checkpointDir,
       );

  final ResumeLookupStatus status;
  final FileTransferMetadata? metadata;
  final Map<int, Uint8List> verifiedChunks;
  final List<int> corruptedSequences;
  final String? errorMessage;
  final Directory? checkpointDir;
}

/// Result returned when matching incoming `META` against persisted checkpoints
/// for streaming disk-backed resume (without loading all chunk payloads in RAM).
class DiskResumeLookupResult {
  const DiskResumeLookupResult._({
    required this.status,
    this.metadata,
    this.verifiedChunkCount = 0,
    this.verifiedBytes = 0,
    this.corruptedSequences = const <int>[],
    this.errorMessage,
    this.checkpointDir,
  });

  const DiskResumeLookupResult.none()
    : this._(status: ResumeLookupStatus.none);

  const DiskResumeLookupResult.matched({
    required FileTransferMetadata metadata,
    required int verifiedChunkCount,
    required int verifiedBytes,
    required List<int> corruptedSequences,
    required Directory checkpointDir,
  }) : this._(
         status: ResumeLookupStatus.matched,
         metadata: metadata,
         verifiedChunkCount: verifiedChunkCount,
         verifiedBytes: verifiedBytes,
         corruptedSequences: corruptedSequences,
         checkpointDir: checkpointDir,
       );

  const DiskResumeLookupResult.incompatible({
    required String errorMessage,
    required FileTransferMetadata metadata,
    Directory? checkpointDir,
  }) : this._(
         status: ResumeLookupStatus.incompatible,
         metadata: metadata,
         errorMessage: errorMessage,
         checkpointDir: checkpointDir,
       );

  const DiskResumeLookupResult.corrupted({
    required String errorMessage,
    Directory? checkpointDir,
  }) : this._(
         status: ResumeLookupStatus.corrupted,
         errorMessage: errorMessage,
         checkpointDir: checkpointDir,
       );

  final ResumeLookupStatus status;
  final FileTransferMetadata? metadata;
  final int verifiedChunkCount;
  final int verifiedBytes;
  final List<int> corruptedSequences;
  final String? errorMessage;
  final Directory? checkpointDir;
}

/// Persists verified incoming transfer metadata and chunk files on local disk
/// in an isolated temporary staging folder so interrupted transfers survive
/// restarts/crashes and resume without retransmitting verified chunks.
class TransferResumeStore {
  TransferResumeStore({
    Directory? directory,
    SecureKeyStorage? secureKeyStorage,
    this.encryptAtRest = true,
  }) : _explicitDirectory = directory,
       _explicitKeyStorage = secureKeyStorage;

  static const int schemaVersion = 1;
  static const int encryptedSchemaVersion = 2;
  static const String _manifestFileName = 'manifest.json';
  static const String _chunkLogFileName = 'chunks.log';
  static const String stagingPayloadFileName = 'payload.part';
  static const String _prevStagingPayloadFileName = 'payload.part.prev';

  final Directory? _explicitDirectory;
  final SecureKeyStorage? _explicitKeyStorage;

  /// When `true` (production default), `manifest.json`, `payload.part`,
  /// `chunks.log`, and legacy chunk files are authenticated and encrypted with
  /// ChaCha20-Poly1305 using per-transfer 256-bit keys protected by
  /// [SecureKeyStorage] (Windows DPAPI / AndroidKeyStore).
  final bool encryptAtRest;

  SecureKeyStorage? _resolvedKeyStorage;
  final Map<String, Uint8List> _masterKeyCache = <String, Uint8List>{};
  final Map<String, StagingEncryptionContext> _stagingContextCache =
      <String, StagingEncryptionContext>{};

  final Map<String, ({RandomAccessFile raf, int pendingSinceFlush})>
  _openChunkLogs =
      <String, ({RandomAccessFile raf, int pendingSinceFlush})>{};
  final Map<String, StagingWriterLock> _openLogLocks =
      <String, StagingWriterLock>{};
  final Set<String> _verifiedCheckpointDirs = <String>{};

  SecureKeyStorage get keyStorage {
    final existing = _resolvedKeyStorage;
    if (existing != null) return existing;
    if (_explicitKeyStorage != null) {
      return _resolvedKeyStorage = _explicitKeyStorage;
    }
    if (_explicitDirectory == null) {
      return _resolvedKeyStorage = createPlatformSecureKeyStorage();
    }
    if (Platform.isWindows) {
      final parentPath = _explicitDirectory.parent.path;
      final tag = _baseName(_explicitDirectory.path);
      return _resolvedKeyStorage = WindowsDpapiKeyStorage(
        storageDirectory: Directory(
          '$parentPath${Platform.pathSeparator}.chirpdrop_staging_keys_$tag',
        ),
      );
    }
    if (Platform.isAndroid) {
      return _resolvedKeyStorage = AndroidKeystoreStorage();
    }
    if (Platform.isIOS || Platform.isMacOS) {
      return _resolvedKeyStorage = createPlatformSecureKeyStorage();
    }
    return _resolvedKeyStorage = MemorySecureKeyStorage();
  }

  /// Exact byte offset where [sequenceNumber] starts in `payload.part`.
  int stagingByteOffsetForChunk({
    required int chunkSize,
    required int sequenceNumber,
  }) {
    if (encryptAtRest) {
      return sequenceNumber * StagingEncryptionContext.slotStride(chunkSize);
    }
    return sequenceNumber * chunkSize;
  }

  String _stagingKeyIdForMeta(FileTransferMetadata meta) =>
      StagingEncryptionContext.storageKeyFor(
        fileId: meta.fileId,
        sha256Hex: meta.sha256Hex,
      );

  String _stagingKeyIdForFolder(int fileId, String sha16) =>
      '${StagingEncryptionContext.storageKeyPrefix}${fileId}_$sha16';

  Future<void> prepareStagingKeyAsync(FileTransferMetadata meta) async {
    if (!encryptAtRest) return;
    final folder = checkpointFolderName(meta);
    if (_stagingContextCache.containsKey(folder)) return;
    final keyId = _stagingKeyIdForMeta(meta);
    final store = keyStorage;
    Uint8List? master = _masterKeyCache[keyId];
    master ??= await store.readSecret(keyId);
    if (master == null) {
      final fresh = ChirpCryptoUtils.randomBytes(
        StagingEncryptionContext.masterKeyBytes,
      );
      await store.writeSecret(keyId, fresh);
      master = fresh;
    }
    if (master.length != StagingEncryptionContext.masterKeyBytes) {
      throw FileTransferProtocolException(
        'Invalid staging key length (${master.length} B) for transfer #${meta.fileId}.',
      );
    }
    _masterKeyCache[keyId] = Uint8List.fromList(master);
    _stagingContextCache[folder] = StagingEncryptionContext.fromMasterKey(
      masterKey: _masterKeyCache[keyId]!,
      metadata: meta,
    );
  }

  Future<void> prepareAllStagingKeysAsync() async {
    if (!encryptAtRest) return;
    final root = rootDirectory;
    if (!await root.exists()) return;
    final store = keyStorage;
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final base = _baseName(entity.path);
      if (!base.startsWith('tx_')) continue;
      final parsedPrefix = _parseFolderKeyComponents(base);
      if (parsedPrefix == null) continue;
      final keyId = _stagingKeyIdForFolder(
        parsedPrefix.fileId,
        parsedPrefix.sha16,
      );
      if (_masterKeyCache.containsKey(keyId)) continue;
      try {
        final secret = await store.readSecret(keyId);
        if (secret != null &&
            secret.length == StagingEncryptionContext.masterKeyBytes) {
          _masterKeyCache[keyId] = Uint8List.fromList(secret);
        }
      } catch (_) {}
    }
  }

  static ({int fileId, String sha16})? _parseFolderKeyComponents(String folder) {
    if (!folder.startsWith('tx_')) return null;
    final parts = folder.split('_');
    if (parts.length != 3) return null;
    final fid = int.tryParse(parts[1]);
    final sha16 = parts[2];
    if (fid == null || sha16.length != 16) return null;
    return (fileId: fid, sha16: sha16);
  }

  Uint8List _requireExistingMasterKeySync(int fileId, String sha16) {
    final keyId = _stagingKeyIdForFolder(fileId, sha16);
    final cached = _masterKeyCache[keyId];
    if (cached != null) {
      if (cached.length != StagingEncryptionContext.masterKeyBytes) {
        throw FileTransferProtocolException(
          'Invalid staging key length (${cached.length} B) for transfer #$fileId.',
        );
      }
      return cached;
    }
    final store = keyStorage;
    if (store is SyncSecureKeyStorage) {
      final loaded = store.readSecretSync(keyId);
      if (loaded == null) {
        throw FileTransferProtocolException(
          'Missing staging decryption key in secure storage for transfer #$fileId.',
        );
      }
      if (loaded.length != StagingEncryptionContext.masterKeyBytes) {
        ChirpCryptoUtils.zeroBytes(loaded);
        throw FileTransferProtocolException(
          'Invalid staging key length (${loaded.length} B) for transfer #$fileId.',
        );
      }
      _masterKeyCache[keyId] = loaded;
      return loaded;
    }
    throw FileTransferProtocolException(
      'Async staging key for transfer #$fileId was not preloaded from ${store.backendName}.',
    );
  }

  StagingEncryptionContext? getOrCreateStagingContext(
    FileTransferMetadata meta,
  ) {
    if (!encryptAtRest) return null;
    final folder = checkpointFolderName(meta);
    final existingCtx = _stagingContextCache[folder];
    if (existingCtx != null && !existingCtx.isWiped) {
      return existingCtx;
    }
    final sha16 = meta.sha256Hex.substring(0, 16);
    final keyId = _stagingKeyIdForFolder(meta.fileId, sha16);
    Uint8List? master = _masterKeyCache[keyId];
    if (master == null) {
      final store = keyStorage;
      if (store is SyncSecureKeyStorage) {
        master = store.readSecretSync(keyId);
        if (master == null) {
          master = ChirpCryptoUtils.randomBytes(
            StagingEncryptionContext.masterKeyBytes,
          );
          store.writeSecretSync(keyId, master);
        }
      } else {
        throw FileTransferProtocolException(
          'Staging key for transfer #${meta.fileId} must be prepared via prepareStagingKeyAsync() on ${store.backendName}.',
        );
      }
      if (master.length != StagingEncryptionContext.masterKeyBytes) {
        ChirpCryptoUtils.zeroBytes(master);
        throw FileTransferProtocolException(
          'Invalid staging key length (${master.length} B) for transfer #${meta.fileId}.',
        );
      }
      _masterKeyCache[keyId] = Uint8List.fromList(master);
    }
    final ctx = StagingEncryptionContext.fromMasterKey(
      masterKey: _masterKeyCache[keyId]!,
      metadata: meta,
    );
    _stagingContextCache[folder] = ctx;
    return ctx;
  }

  /// Creates an isolated staging context with a fresh writer sessionSalt
  /// for writing chunks into a `RandomAccessFileChunkSink` while sharing the
  /// same persisted master key.
  StagingEncryptionContext? createSinkStagingContext(FileTransferMetadata meta) {
    if (!encryptAtRest) return null;
    final master = _masterKeyCache[_stagingKeyIdForMeta(meta)];
    if (master != null) {
      return StagingEncryptionContext.fromMasterKey(
        masterKey: master,
        metadata: meta,
      );
    }
    final base = getOrCreateStagingContext(meta);
    if (base == null) return null;
    final loaded = _masterKeyCache[_stagingKeyIdForMeta(meta)]!;
    return StagingEncryptionContext.fromMasterKey(
      masterKey: loaded,
      metadata: meta,
    );
  }

  /// Releases and zeroes all in-memory cached staging keys without deleting
  /// persisted OS-protected keys on disk.
  void wipeCachedSecrets() {
    for (final ctx in _stagingContextCache.values) {
      ctx.wipeSecrets();
    }
    _stagingContextCache.clear();
    for (final key in _masterKeyCache.values) {
      ChirpCryptoUtils.zeroBytes(key);
    }
    _masterKeyCache.clear();
  }

  /// Resolves a dedicated staging folder separate from the completed Downloads folder.
  static Directory defaultResumeDirectory() {
    if (Platform.isAndroid) {
      final base =
          PlatformStoragePaths.cachedAndroidResumeDir ??
          Directory.systemTemp.path;
      return Directory('$base${Platform.pathSeparator}partial_transfers');
    }
    if (Platform.isIOS || Platform.isMacOS) {
      final base =
          PlatformStoragePaths.cachedAppleAppSupportDir ??
          '${Directory.systemTemp.path}${Platform.pathSeparator}ChirpDrop';
      return Directory('$base${Platform.pathSeparator}partial_transfers');
    }
    final localAppData = Platform.environment['LOCALAPPDATA'];
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    final base = (localAppData != null && localAppData.trim().isNotEmpty)
        ? '$localAppData${Platform.pathSeparator}ChirpDrop'
        : (home != null && home.trim().isNotEmpty)
        ? '$home${Platform.pathSeparator}.chirpdrop'
        : Directory.systemTemp.path;
    return Directory('$base${Platform.pathSeparator}partial_transfers');
  }

  Directory get rootDirectory => _explicitDirectory ?? defaultResumeDirectory();

  String checkpointFolderName(FileTransferMetadata meta) =>
      'tx_${meta.fileId}_${meta.sha256Hex.substring(0, 16)}';

  Directory checkpointDirectoryFor(FileTransferMetadata meta) => Directory(
    '${rootDirectory.path}${Platform.pathSeparator}${checkpointFolderName(meta)}',
  );

  /// Resolves the canonical staging payload `.part` file for [meta].
  File stagingPayloadFileFor(FileTransferMetadata meta) => File(
    '${checkpointDirectoryFor(meta).path}${Platform.pathSeparator}$stagingPayloadFileName',
  );

  /// Flushes and closes all open buffered `chunks.log` handles cleanly.
  void flushAndCloseLogs() {
    for (final entry in _openChunkLogs.values) {
      try {
        entry.raf.flushSync();
      } catch (_) {}
      try {
        entry.raf.closeSync();
      } catch (_) {}
    }
    _openChunkLogs.clear();
    for (final lock in _openLogLocks.values) {
      lock.release();
    }
    _openLogLocks.clear();
    _verifiedCheckpointDirs.clear();
  }

  void _flushAndCloseLogForDir(Directory dir) {
    final existing = _openChunkLogs.remove(dir.path);
    if (existing != null) {
      try {
        existing.raf.flushSync();
      } catch (_) {}
      try {
        existing.raf.closeSync();
      } catch (_) {}
    }
    _openLogLocks.remove(dir.path)?.release();
  }

  /// Records per-chunk verification metadata in `chunks.log` (`O(1)` per chunk)
  /// after [chunk] bytes were written directly into `payload.part` via
  /// `RandomAccessFile`.
  void recordStagedChunk(FileTransferMetadata meta, FileChunk chunk) {
    if (chunk.fileId != meta.fileId) {
      throw FileTransferProtocolException(
        'Cannot record chunk for fileId=${chunk.fileId} under ${meta.fileId}.',
      );
    }
    final dir = checkpointDirectoryFor(meta);
    final logFile = File(
      '${dir.path}${Platform.pathSeparator}$_chunkLogFileName',
    );
    _openLogLocks[dir.path] ??= StagingWriterLock.acquire(
      logFile.path,
      owner: this,
    );
    if (_verifiedCheckpointDirs.add(dir.path)) {
      if (!dir.existsSync()) {
        saveMetadata(meta);
      } else {
        final manifestFile = File(
          '${dir.path}${Platform.pathSeparator}$_manifestFileName',
        );
        if (!manifestFile.existsSync()) {
          saveMetadata(meta);
        }
      }
    }
    var state = _openChunkLogs[dir.path];
    if (state == null) {
      final raf = logFile.openSync(mode: FileMode.append);
      state = (raf: raf, pendingSinceFlush: 0);
      _openChunkLogs[dir.path] = state;
    }
    final logEntry = _formatChunkLogLine(meta, chunk);
    state.raf.writeStringSync(logEntry);
    final nextPending = state.pendingSinceFlush + 1;
    if (nextPending >= 16) {
      state.raf.flushSync();
      _openChunkLogs[dir.path] = (raf: state.raf, pendingSinceFlush: 0);
    } else {
      _openChunkLogs[dir.path] = (
        raf: state.raf,
        pendingSinceFlush: nextPending,
      );
    }
  }

  String _formatChunkLogLine(FileTransferMetadata meta, FileChunk chunk) {
    final ctx = getOrCreateStagingContext(meta);
    if (ctx != null) {
      return ctx.sealLogRecord(
        sequenceNumber: chunk.sequenceNumber,
        chunkLength: chunk.data.length,
        chunkSha256Digest: computeSha256(chunk.data),
      );
    }
    final chunkSha = computeSha256Hex(chunk.data);
    return '${chunk.sequenceNumber}:${chunk.data.length}:$chunkSha\n';
  }

  /// Initializes or updates the persisted checkpoint manifest for [meta].
  void saveMetadata(FileTransferMetadata meta) {
    final dir = checkpointDirectoryFor(meta);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final manifestFile = File(
      '${dir.path}${Platform.pathSeparator}$_manifestFileName',
    );
    if (manifestFile.existsSync()) {
      try {
        final parsed = _readManifest(manifestFile);
        if (parsed.metadata == meta) {
          return;
        }
      } catch (_) {
        // Rewrite corrupted/stale manifest below when initializing fresh transfer.
      }
    }
    _writeManifest(
      manifestFile,
      metadata: meta,
      chunkRecords: const <int, _ChunkManifestEntry>{},
    );
  }

  /// Atomically persists a CRC-verified [chunk] and updates per-chunk SHA-256 metadata.
  void saveVerifiedChunk(FileTransferMetadata meta, FileChunk chunk) {
    if (chunk.fileId != meta.fileId) {
      throw FileTransferProtocolException(
        'Cannot save chunk for fileId=${chunk.fileId} under ${meta.fileId}.',
      );
    }
    final dir = checkpointDirectoryFor(meta);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }

    final lock = StagingWriterLock.acquire(
      '${dir.path}${Platform.pathSeparator}chunk_file.writer',
      owner: this,
    );
    try {
      final chunkName = _chunkFileName(chunk.sequenceNumber);
      final chunkFile = File('${dir.path}${Platform.pathSeparator}$chunkName');
      final tmpChunk = File('${chunkFile.path}.tmp');
      final ctx = getOrCreateStagingContext(meta);
      if (ctx != null) {
        final sealed = ctx.sealChunkSlot(chunk.sequenceNumber, chunk.data);
        try {
          tmpChunk.writeAsBytesSync(sealed, flush: true);
        } finally {
          ChirpCryptoUtils.zeroBytes(sealed);
        }
      } else {
        tmpChunk.writeAsBytesSync(chunk.data, flush: true);
      }
      if (chunkFile.existsSync()) {
        chunkFile.deleteSync();
      }
      tmpChunk.renameSync(chunkFile.path);

      final manifestFile = File(
        '${dir.path}${Platform.pathSeparator}$_manifestFileName',
      );
      Map<int, _ChunkManifestEntry> existingChunks = <int, _ChunkManifestEntry>{};
      if (manifestFile.existsSync()) {
        try {
          final parsed = _readManifest(manifestFile);
          if (parsed.metadata == meta) {
            existingChunks = Map<int, _ChunkManifestEntry>.from(parsed.chunks);
          }
        } catch (_) {}
      }
      existingChunks[chunk.sequenceNumber] = _ChunkManifestEntry(
        length: chunk.data.length,
        sha256Hex: computeSha256Hex(chunk.data),
      );
      _writeManifest(
        manifestFile,
        metadata: meta,
        chunkRecords: existingChunks,
      );
    } finally {
      lock.release();
    }
  }

  /// Lists all readable incomplete transfer checkpoints currently on disk.
  /// Throws [FileTransferProtocolException] if a checkpoint manifest is corrupted.
  List<PersistedTransferSummary> listRecoverableSummaries() {
    flushAndCloseLogs();
    final root = rootDirectory;
    if (!root.existsSync()) {
      return const <PersistedTransferSummary>[];
    }
    final summaries = <PersistedTransferSummary>[];
    final entries = root.listSync(followLinks: false);
    for (final entity in entries) {
      if (entity is! Directory) continue;
      final base = _baseName(entity.path);
      if (!base.startsWith('tx_')) continue;
      final manifestFile = File(
        '${entity.path}${Platform.pathSeparator}$_manifestFileName',
      );
      if (!manifestFile.existsSync()) {
        throw FileTransferProtocolException(
          'Missing checkpoint manifest in "$base".',
        );
      }
      final parsed = _readManifest(manifestFile);
      final merged = _readAllChunkRecords(entity, parsed);
      final verification = _verifyChunksStreaming(
        checkpointDir: entity,
        metadata: parsed.metadata,
        records: merged.chunks,
      );
      summaries.add(
        PersistedTransferSummary(
          checkpointDir: entity,
          metadata: parsed.metadata,
          verifiedChunkCount: verification.verifiedCount,
          verifiedBytes: verification.verifiedBytes,
          corruptedChunkSequences: verification.corruptedSequences,
          updatedAtUtc: merged.updatedAtUtc,
        ),
      );
    }
    summaries.sort((a, b) => b.updatedAtUtc.compareTo(a.updatedAtUtc));
    return summaries;
  }

  /// Streaming disk-backed equivalent of [loadForIncomingMeta] that verifies
  /// persisted chunks slice-by-slice in `O(chunkSize)` RAM, seeds verified
  /// slices into [onSeedChunk] (typically writing to a clean `RandomAccessFile`
  /// staging file), and cleans up temporary `.prev` migration state.
  DiskResumeLookupResult loadForDiskResume(
    FileTransferMetadata incomingMeta, {
    required void Function(FileTransferMetadata metadata, bool hasPriorChunks)
    onPrepareSink,
    required void Function(int sequenceNumber, Uint8List verifiedBytes)
    onSeedChunk,
  }) {
    final lookup = _inspectIncomingMetaDir(incomingMeta);
    if (lookup.earlyResult != null) {
      return lookup.earlyResult!;
    }
    final targetDir = lookup.checkpointDir!;
    final partFile = File(
      '${targetDir.path}${Platform.pathSeparator}$stagingPayloadFileName',
    );
    final logFile = File(
      '${targetDir.path}${Platform.pathSeparator}$_chunkLogFileName',
    );
    StagingWriterLock.assertUnlockedForOther(partFile.path);
    StagingWriterLock.assertUnlockedForOther(logFile.path, owner: this);
    _flushAndCloseLogForDir(targetDir);
    _verifiedCheckpointDirs.remove(targetDir.path);
    final saved = lookup.parsed!.metadata;
    final _ParsedManifest merged;
    try {
      merged = _readAllChunkRecords(targetDir, lookup.parsed!);
    } catch (e) {
      return DiskResumeLookupResult.corrupted(
        errorMessage: 'Corrupted or unauthenticated chunk log: $e',
        checkpointDir: targetDir,
      );
    }

    final prevFile = File(
      '${targetDir.path}${Platform.pathSeparator}$_prevStagingPayloadFileName',
    );
    final prev2File = File(
      '${targetDir.path}${Platform.pathSeparator}payload.part.prev2',
    );
    File? primaryRecoveryFile;
    File? fallbackRecoveryFile;
    // Preserve BOTH prior `payload.part` and any leftover `.prev` from an
    // interrupted earlier resume before `onPrepareSink` opens a fresh `FileMode.write`.
    if (partFile.existsSync()) {
      if (!prevFile.existsSync()) {
        partFile.renameSync(prevFile.path);
        primaryRecoveryFile = prevFile;
      } else {
        if (prev2File.existsSync()) {
          prev2File.deleteSync();
        }
        partFile.renameSync(prev2File.path);
        primaryRecoveryFile = prev2File;
        fallbackRecoveryFile = prevFile;
      }
    } else if (prevFile.existsSync()) {
      primaryRecoveryFile = prevFile;
    } else if (prev2File.existsSync()) {
      primaryRecoveryFile = prev2File;
    }

    onPrepareSink(saved, merged.chunks.isNotEmpty);

    final verification = _verifyChunksStreaming(
      checkpointDir: targetDir,
      metadata: saved,
      records: merged.chunks,
      primaryStagingFile: primaryRecoveryFile,
      fallbackStagingFile: fallbackRecoveryFile,
      onVerifiedChunk: onSeedChunk,
    );

    if (prevFile.existsSync()) {
      try {
        prevFile.deleteSync();
      } catch (_) {}
    }
    if (prev2File.existsSync()) {
      try {
        prev2File.deleteSync();
      } catch (_) {}
    }

    return DiskResumeLookupResult.matched(
      metadata: saved,
      verifiedChunkCount: verification.verifiedCount,
      verifiedBytes: verification.verifiedBytes,
      corruptedSequences: verification.corruptedSequences,
      checkpointDir: targetDir,
    );
  }

  ({
    DiskResumeLookupResult? earlyResult,
    Directory? checkpointDir,
    _ParsedManifest? parsed,
  })
  _inspectIncomingMetaDir(FileTransferMetadata incomingMeta) {
    final root = rootDirectory;
    if (!root.existsSync()) {
      return (
        earlyResult: const DiskResumeLookupResult.none(),
        checkpointDir: null,
        parsed: null,
      );
    }

    Directory? exactDir;
    Directory? conflictingFileIdDir;
    final prefix = 'tx_${incomingMeta.fileId}_';

    for (final entity in root.listSync(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = _baseName(entity.path);
      if (name == checkpointFolderName(incomingMeta)) {
        exactDir = entity;
        break;
      }
      if (name.startsWith(prefix)) {
        conflictingFileIdDir = entity;
      }
    }

    final targetDir = exactDir ?? conflictingFileIdDir;
    if (targetDir == null) {
      return (
        earlyResult: const DiskResumeLookupResult.none(),
        checkpointDir: null,
        parsed: null,
      );
    }

    final manifestFile = File(
      '${targetDir.path}${Platform.pathSeparator}$_manifestFileName',
    );
    if (!manifestFile.existsSync()) {
      return (
        earlyResult: DiskResumeLookupResult.corrupted(
          errorMessage:
              'Corrupted checkpoint: missing manifest for transfer #${incomingMeta.fileId}.',
          checkpointDir: targetDir,
        ),
        checkpointDir: null,
        parsed: null,
      );
    }

    final _ParsedManifest parsed;
    try {
      parsed = _readManifest(manifestFile);
    } catch (e) {
      return (
        earlyResult: DiskResumeLookupResult.corrupted(
          errorMessage: 'Corrupted checkpoint manifest: $e',
          checkpointDir: targetDir,
        ),
        checkpointDir: null,
        parsed: null,
      );
    }

    final saved = parsed.metadata;
    if (saved != incomingMeta) {
      final reasons = <String>[];
      if (!digestsEqual(saved.sha256Digest, incomingMeta.sha256Digest)) {
        reasons.add('SHA-256 digest mismatch');
      }
      if (saved.totalSize != incomingMeta.totalSize) {
        reasons.add(
          'size ${incomingMeta.totalSize} B != saved ${saved.totalSize} B',
        );
      }
      if (saved.chunkSize != incomingMeta.chunkSize) {
        reasons.add(
          'chunkSize ${incomingMeta.chunkSize} B != saved ${saved.chunkSize} B',
        );
      }
      if (saved.chunkCount != incomingMeta.chunkCount) {
        reasons.add(
          'chunkCount ${incomingMeta.chunkCount} != saved ${saved.chunkCount}',
        );
      }
      if (saved.fileName != incomingMeta.fileName) {
        reasons.add(
          'filename "${incomingMeta.fileName}" != saved "${saved.fileName}"',
        );
      }
      return (
        earlyResult: DiskResumeLookupResult.incompatible(
          errorMessage:
              'Incompatible resume metadata for transfer #${incomingMeta.fileId}: ${reasons.join(", ")}.',
          metadata: saved,
          checkpointDir: targetDir,
        ),
        checkpointDir: null,
        parsed: null,
      );
    }

    return (earlyResult: null, checkpointDir: targetDir, parsed: parsed);
  }

  /// Checks whether incoming [incomingMeta] matches an existing persisted partial
  /// transfer (`fileId` + `sha256Digest` + size + chunk geometry + filename),
  /// verifies every recovered chunk, and rejects incompatible metadata cleanly.
  ResumeLookupResult loadForIncomingMeta(FileTransferMetadata incomingMeta) {
    final inspection = _inspectIncomingMetaDir(incomingMeta);
    final early = inspection.earlyResult;
    if (early != null) {
      return switch (early.status) {
        ResumeLookupStatus.none => const ResumeLookupResult.none(),
        ResumeLookupStatus.incompatible => ResumeLookupResult.incompatible(
          errorMessage: early.errorMessage!,
          metadata: early.metadata!,
          checkpointDir: early.checkpointDir,
        ),
        ResumeLookupStatus.corrupted => ResumeLookupResult.corrupted(
          errorMessage: early.errorMessage!,
          checkpointDir: early.checkpointDir,
        ),
        ResumeLookupStatus.matched => const ResumeLookupResult.none(),
      };
    }

    final targetDir = inspection.checkpointDir!;
    _flushAndCloseLogForDir(targetDir);
    _verifiedCheckpointDirs.remove(targetDir.path);
    final parsed = inspection.parsed!;
    final _ParsedManifest merged;
    try {
      merged = _readAllChunkRecords(targetDir, parsed);
    } catch (e) {
      return ResumeLookupResult.corrupted(
        errorMessage: 'Corrupted or unauthenticated chunk log: $e',
        checkpointDir: targetDir,
      );
    }
    final verified = <int, Uint8List>{};
    final verification = _verifyChunksStreaming(
      checkpointDir: targetDir,
      metadata: parsed.metadata,
      records: merged.chunks,
      onVerifiedChunk: (seq, bytes) =>
          verified[seq] = Uint8List.fromList(bytes),
    );
    return ResumeLookupResult.matched(
      metadata: parsed.metadata,
      verifiedChunks: verified,
      corruptedSequences: verification.corruptedSequences,
      checkpointDir: targetDir,
    );
  }

  void _purgeCachedAndSyncKey({required int fileId, String? sha256Hex}) {
    final store = keyStorage;
    if (sha256Hex != null && sha256Hex.length >= 16) {
      final sha16 = sha256Hex.substring(0, 16);
      final folder = 'tx_${fileId}_$sha16';
      final keyId = _stagingKeyIdForFolder(fileId, sha16);
      _stagingContextCache.remove(folder)?.wipeSecrets();
      ChirpCryptoUtils.zeroBytes(_masterKeyCache.remove(keyId));
      if (store is SyncSecureKeyStorage) {
        try {
          store.deleteSecretSync(keyId);
        } catch (_) {}
      }
      return;
    }

    final folderPrefix = 'tx_${fileId}_';
    for (final k in _stagingContextCache.keys
        .where((e) => e.startsWith(folderPrefix))
        .toList()) {
      _stagingContextCache.remove(k)?.wipeSecrets();
    }
    final keyPrefix = '${StagingEncryptionContext.storageKeyPrefix}${fileId}_';
    for (final k in _masterKeyCache.keys
        .where((e) => e.startsWith(keyPrefix))
        .toList()) {
      ChirpCryptoUtils.zeroBytes(_masterKeyCache.remove(k));
    }
    if (store is SyncSecureKeyStorage) {
      try {
        for (final k in store.listKeysSync(prefix: keyPrefix)) {
          store.deleteSecretSync(k);
        }
      } catch (_) {}
    }
  }

  /// Removes a completed or discarded checkpoint matching [fileId] and wipes
  /// its protected staging key (synchronous).
  void deleteCheckpoint({required int fileId, String? sha256Hex}) {
    flushAndCloseLogs();
    _purgeCachedAndSyncKey(fileId: fileId, sha256Hex: sha256Hex);
    final root = rootDirectory;
    if (!root.existsSync()) return;

    if (sha256Hex != null && sha256Hex.length >= 16) {
      final exact = Directory(
        '${root.path}${Platform.pathSeparator}tx_${fileId}_${sha256Hex.substring(0, 16)}',
      );
      _verifiedCheckpointDirs.remove(exact.path);
      if (exact.existsSync()) {
        exact.deleteSync(recursive: true);
      }
      return;
    }

    final prefix = 'tx_${fileId}_';
    for (final entity in root.listSync(followLinks: false)) {
      if (entity is Directory && _baseName(entity.path).startsWith(prefix)) {
        _verifiedCheckpointDirs.remove(entity.path);
        entity.deleteSync(recursive: true);
      }
    }
  }

  /// Asynchronous checkpoint removal ensuring `MethodChannel` key stores
  /// (AndroidKeyStore / Apple Keychain) also delete persisted staging keys.
  Future<void> deleteCheckpointAsync({
    required int fileId,
    String? sha256Hex,
  }) async {
    deleteCheckpoint(fileId: fileId, sha256Hex: sha256Hex);
    final store = keyStorage;
    if (sha256Hex != null && sha256Hex.length >= 16) {
      final keyId = _stagingKeyIdForFolder(fileId, sha256Hex.substring(0, 16));
      try {
        await store.deleteSecret(keyId);
      } catch (_) {}
      return;
    }
    final keyPrefix = '${StagingEncryptionContext.storageKeyPrefix}${fileId}_';
    try {
      for (final k in await store.listKeys(prefix: keyPrefix)) {
        await store.deleteSecret(k);
      }
    } catch (_) {}
  }

  /// Deletes all saved incomplete transfer checkpoints and staging keys.
  void deleteAllCheckpoints() {
    flushAndCloseLogs();
    wipeCachedSecrets();
    final store = keyStorage;
    if (store is SyncSecureKeyStorage) {
      try {
        for (final k in store.listKeysSync(
          prefix: StagingEncryptionContext.storageKeyPrefix,
        )) {
          store.deleteSecretSync(k);
        }
        if (store is WindowsDpapiKeyStorage &&
            store.listKeysSync().isEmpty &&
            _explicitDirectory != null) {
          final keyDir = Directory(
            '${_explicitDirectory.parent.path}${Platform.pathSeparator}.chirpdrop_staging_keys_${_baseName(_explicitDirectory.path)}',
          );
          if (keyDir.existsSync() && keyDir.listSync().isEmpty) {
            keyDir.deleteSync();
          }
        }
      } catch (_) {}
    }
    final root = rootDirectory;
    if (!root.existsSync()) return;
    for (final entity in root.listSync(followLinks: false)) {
      if (entity is Directory && _baseName(entity.path).startsWith('tx_')) {
        _verifiedCheckpointDirs.remove(entity.path);
        entity.deleteSync(recursive: true);
      }
    }
  }

  /// Asynchronous variant of [deleteAllCheckpoints] cleaning up OS keystores.
  Future<void> deleteAllCheckpointsAsync() async {
    deleteAllCheckpoints();
    final store = keyStorage;
    try {
      for (final k in await store.listKeys(
        prefix: StagingEncryptionContext.storageKeyPrefix,
      )) {
        await store.deleteSecret(k);
      }
    } catch (_) {}
  }

  _ParsedManifest _readAllChunkRecords(
    Directory checkpointDir,
    _ParsedManifest base,
  ) {
    final logFile = File(
      '${checkpointDir.path}${Platform.pathSeparator}$_chunkLogFileName',
    );
    if (!logFile.existsSync()) {
      return base;
    }
    final merged = Map<int, _ChunkManifestEntry>.from(base.chunks);
    var updated = base.updatedAtUtc;
    final logMod = logFile.lastModifiedSync().toUtc();
    if (logMod.isAfter(updated)) {
      updated = logMod;
    }

    final raw = logFile.readAsStringSync();
    if (raw.isEmpty) {
      return _ParsedManifest(
        metadata: base.metadata,
        chunks: merged,
        updatedAtUtc: updated,
      );
    }

    if (encryptAtRest) {
      final ctx = getOrCreateStagingContext(base.metadata)!;
      final endsWithNewline = raw.endsWith('\n');
      final parts = raw.split('\n');
      final completeCount = endsWithNewline ? parts.length - 1 : parts.length - 1;
      for (int i = 0; i < completeCount; i++) {
        final line = parts[i].trim();
        if (line.isEmpty) continue;
        try {
          final entry = ctx.openLogRecord(line);
          merged[entry.sequenceNumber] = _ChunkManifestEntry(
            length: entry.chunkLength,
            sha256Hex: entry.chunkSha256Hex,
          );
        } on ChirpSecurityException catch (e) {
          throw FileTransferProtocolException(
            'Corrupted or tampered encrypted chunks.log entry at line ${i + 1}: ${e.message}',
            e,
          );
        }
      }
      if (!endsWithNewline) {
        final tail = parts.last.trim();
        if (tail.isNotEmpty) {
          final isPartialPrefix =
              tail.length < StagingEncryptionContext.logLinePrefix.length &&
              StagingEncryptionContext.logLinePrefix.startsWith(tail);
          final isShortEncryptedFrame =
              tail.startsWith(StagingEncryptionContext.logLinePrefix) &&
              tail.length < StagingEncryptionContext.expectedLogLineChars;
          if (!isPartialPrefix && !isShortEncryptedFrame) {
            try {
              final entry = ctx.openLogRecord(tail);
              merged[entry.sequenceNumber] = _ChunkManifestEntry(
                length: entry.chunkLength,
                sha256Hex: entry.chunkSha256Hex,
              );
            } on ChirpSecurityException catch (e) {
              throw FileTransferProtocolException(
                'Corrupted or tampered trailing encrypted chunks.log entry: ${e.message}',
                e,
              );
            }
          } else {
            try {
              final entry = ctx.openLogRecord(tail);
              merged[entry.sequenceNumber] = _ChunkManifestEntry(
                length: entry.chunkLength,
                sha256Hex: entry.chunkSha256Hex,
              );
            } on ChirpSecurityException {
              // Genuine crash-truncated mid-line tail ignored safely.
            }
          }
        }
      }
      return _ParsedManifest(
        metadata: base.metadata,
        chunks: merged,
        updatedAtUtc: updated,
      );
    }

    final lines = const LineSplitter().convert(raw);
    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final lineParts = line.split(':');
      if (lineParts.length != 3) continue; // Tolerate incomplete tail line.
      final seq = int.tryParse(lineParts[0]);
      final len = int.tryParse(lineParts[1]);
      final sha = lineParts[2];
      if (seq == null || len == null || sha.length != 64) continue;
      merged[seq] = _ChunkManifestEntry(length: len, sha256Hex: sha);
    }
    return _ParsedManifest(
      metadata: base.metadata,
      chunks: merged,
      updatedAtUtc: updated,
    );
  }

  Uint8List? _readSliceFromRaf(
    RandomAccessFile? raf,
    int fileLen,
    int offset,
    int expectedLen,
  ) {
    if (raf == null || offset < 0 || offset + expectedLen > fileLen) {
      return null;
    }
    raf.setPositionSync(offset);
    final bytes = raf.readSync(expectedLen);
    if (bytes.length != expectedLen) {
      return null;
    }
    return bytes;
  }

  ({
    int verifiedCount,
    int verifiedBytes,
    List<int> corruptedSequences,
  })
  _verifyChunksStreaming({
    required Directory checkpointDir,
    required FileTransferMetadata metadata,
    required Map<int, _ChunkManifestEntry> records,
    File? primaryStagingFile,
    File? fallbackStagingFile,
    void Function(int sequenceNumber, Uint8List verifiedBytes)? onVerifiedChunk,
  }) {
    final defaultPart = File(
      '${checkpointDir.path}${Platform.pathSeparator}$stagingPayloadFileName',
    );
    final defaultPrev = File(
      '${checkpointDir.path}${Platform.pathSeparator}$_prevStagingPayloadFileName',
    );
    final primaryFile = primaryStagingFile ?? defaultPart;
    final fallbackFile = fallbackStagingFile ?? defaultPrev;

    RandomAccessFile? primaryRaf;
    int primaryLen = 0;
    RandomAccessFile? fallbackRaf;
    int fallbackLen = 0;
    try {
      if (primaryFile.existsSync()) {
        primaryRaf = primaryFile.openSync(mode: FileMode.read);
        primaryLen = primaryRaf.lengthSync();
      }
      if (fallbackFile.existsSync() &&
          fallbackFile.path != primaryFile.path) {
        fallbackRaf = fallbackFile.openSync(mode: FileMode.read);
        fallbackLen = fallbackRaf.lengthSync();
      }

      int verifiedCount = 0;
      int verifiedBytes = 0;
      final corrupted = <int>[];
      final seqs = records.keys.toList()..sort();

      final stagingCtx = encryptAtRest ? getOrCreateStagingContext(metadata) : null;

      for (final seq in seqs) {
        if (seq < 0 || seq >= metadata.chunkCount) {
          corrupted.add(seq);
          continue;
        }
        final entry = records[seq]!;
        final expectedLen = metadata.expectedChunkLength(seq);
        if (entry.length != expectedLen) {
          corrupted.add(seq);
          continue;
        }

        Uint8List? plainBytes;
        if (stagingCtx != null) {
          final offset = stagingCtx.offsetForChunk(seq);
          final slotLen =
              StagingEncryptionContext.slotHeaderBytes +
              expectedLen +
              StagingEncryptionContext.tagBytes;
          final primarySlot = _readSliceFromRaf(
            primaryRaf,
            primaryLen,
            offset,
            slotLen,
          );
          if (primarySlot != null) {
            try {
              plainBytes = stagingCtx.openChunkSlot(seq, primarySlot);
            } on ChirpSecurityException {
              plainBytes = null;
            }
          }
          if (plainBytes == null) {
            final fallbackSlot = _readSliceFromRaf(
              fallbackRaf,
              fallbackLen,
              offset,
              slotLen,
            );
            if (fallbackSlot != null) {
              try {
                plainBytes = stagingCtx.openChunkSlot(seq, fallbackSlot);
              } on ChirpSecurityException {
                plainBytes = null;
              }
            }
          }
          if (plainBytes == null) {
            final chunkFile = File(
              '${checkpointDir.path}${Platform.pathSeparator}${_chunkFileName(seq)}',
            );
            if (chunkFile.existsSync()) {
              try {
                final rawFileSlot = chunkFile.readAsBytesSync();
                plainBytes = stagingCtx.openChunkSlot(seq, rawFileSlot);
              } on ChirpSecurityException {
                plainBytes = null;
              }
            }
          }
        } else {
          final offset = seq * metadata.chunkSize;
          plainBytes =
              _readSliceFromRaf(primaryRaf, primaryLen, offset, expectedLen) ??
              _readSliceFromRaf(fallbackRaf, fallbackLen, offset, expectedLen);
          if (plainBytes == null) {
            final chunkFile = File(
              '${checkpointDir.path}${Platform.pathSeparator}${_chunkFileName(seq)}',
            );
            if (chunkFile.existsSync()) {
              plainBytes = chunkFile.readAsBytesSync();
            }
          }
        }

        if (plainBytes == null || plainBytes.length != expectedLen) {
          ChirpCryptoUtils.zeroBytes(plainBytes);
          corrupted.add(seq);
          continue;
        }
        try {
          final actualHex = computeSha256Hex(plainBytes);
          if (actualHex != entry.sha256Hex) {
            corrupted.add(seq);
            continue;
          }
          verifiedCount++;
          verifiedBytes += expectedLen;
          onVerifiedChunk?.call(seq, plainBytes);
        } finally {
          ChirpCryptoUtils.zeroBytes(plainBytes);
        }
      }

      return (
        verifiedCount: verifiedCount,
        verifiedBytes: verifiedBytes,
        corruptedSequences: corrupted,
      );
    } finally {
      try {
        primaryRaf?.closeSync();
      } catch (_) {}
      try {
        fallbackRaf?.closeSync();
      } catch (_) {}
    }
  }

  void _writeManifest(
    File manifestFile, {
    required FileTransferMetadata metadata,
    required Map<int, _ChunkManifestEntry> chunkRecords,
  }) {
    final chunksJson = <String, Map<String, Object>>{
      for (final entry in chunkRecords.entries)
        entry.key.toString(): <String, Object>{
          'length': entry.value.length,
          'sha256Hex': entry.value.sha256Hex,
        },
    };
    final plainObject = <String, Object?>{
      'schemaVersion': schemaVersion,
      'fileId': metadata.fileId,
      'fileName': metadata.fileName,
      'totalSize': metadata.totalSize,
      'chunkSize': metadata.chunkSize,
      'chunkCount': metadata.chunkCount,
      'sha256Hex': metadata.sha256Hex,
      'updatedAtIso': DateTime.now().toUtc().toIso8601String(),
      'chunks': chunksJson,
    };
    final ctx = encryptAtRest ? getOrCreateStagingContext(metadata) : null;
    final payload = jsonEncode(
      ctx != null ? ctx.sealManifestEnvelope(plainObject) : plainObject,
    );
    final tmp = File('${manifestFile.path}.tmp');
    tmp.writeAsStringSync(payload, flush: true);
    if (manifestFile.existsSync()) {
      manifestFile.deleteSync();
    }
    tmp.renameSync(manifestFile.path);
  }

  _ParsedManifest _readManifest(File manifestFile) {
    final dynamic rawDecoded;
    try {
      rawDecoded = jsonDecode(manifestFile.readAsStringSync());
    } catch (e) {
      throw FileTransferProtocolException('Corrupted manifest JSON.', e);
    }
    if (rawDecoded is! Map<String, dynamic>) {
      throw const FileTransferProtocolException(
        'Manifest root must be a JSON object.',
      );
    }

    final Map<String, dynamic> decoded;
    if (rawDecoded['encrypted'] == true) {
      final ver = rawDecoded['schemaVersion'];
      final fid = rawDecoded['fileId'];
      final sha16 = rawDecoded['sha256Prefix'];
      if (ver != encryptedSchemaVersion ||
          fid is! int ||
          sha16 is! String ||
          sha16.length != 16) {
        throw const FileTransferProtocolException(
          'Malformed encrypted manifest envelope header.',
        );
      }
      final masterKey = _requireExistingMasterKeySync(fid, sha16);
      try {
        decoded = StagingEncryptionContext.openManifestEnvelope(
          masterKey: masterKey,
          envelope: rawDecoded,
          expectedFileId: fid,
          expectedSha16: sha16,
        );
      } on ChirpSecurityException catch (e) {
        throw FileTransferProtocolException(
          'Encrypted manifest failed authentication: ${e.message}',
          e,
        );
      }
    } else {
      if (encryptAtRest) {
        throw const FileTransferProtocolException(
          'Rejected unauthenticated plaintext staging manifest while encryption at rest is enabled.',
        );
      }
      decoded = rawDecoded;
    }

    final ver = decoded['schemaVersion'];
    if (ver != schemaVersion) {
      throw FileTransferProtocolException(
        'Unsupported checkpoint schema version $ver.',
      );
    }

    final fileId = decoded['fileId'];
    final fileName = decoded['fileName'];
    final totalSize = decoded['totalSize'];
    final chunkSize = decoded['chunkSize'];
    final chunkCount = decoded['chunkCount'];
    final shaHex = decoded['sha256Hex'];

    if (fileId is! int ||
        fileName is! String ||
        totalSize is! int ||
        chunkSize is! int ||
        chunkCount is! int ||
        shaHex is! String ||
        shaHex.length != 64) {
      throw const FileTransferProtocolException('Malformed manifest fields.');
    }

    final digest = _decodeHex(shaHex);
    final meta = FileTransferMetadata(
      fileId: fileId,
      fileName: fileName,
      totalSize: totalSize,
      chunkSize: chunkSize,
      chunkCount: chunkCount,
      sha256Digest: digest,
    );

    final folderInfo = _parseFolderKeyComponents(
      _baseName(manifestFile.parent.path),
    );
    if (folderInfo != null &&
        (folderInfo.fileId != meta.fileId ||
            !meta.sha256Hex.startsWith(folderInfo.sha16))) {
      throw const FileTransferProtocolException(
        'Manifest metadata identity does not match checkpoint folder.',
      );
    }

    final rawChunks = decoded['chunks'];
    final chunks = <int, _ChunkManifestEntry>{};
    if (rawChunks is Map) {
      for (final kv in rawChunks.entries) {
        final seq = int.tryParse(kv.key.toString());
        final val = kv.value;
        if (seq == null || val is! Map) {
          throw const FileTransferProtocolException('Invalid chunk record in manifest.');
        }
        final len = val['length'];
        final cSha = val['sha256Hex'];
        if (len is! int || cSha is! String || cSha.length != 64) {
          throw const FileTransferProtocolException('Invalid chunk hash metadata.');
        }
        chunks[seq] = _ChunkManifestEntry(length: len, sha256Hex: cSha);
      }
    }

    final rawUpdated = decoded['updatedAtIso'];
    final updatedAtUtc = rawUpdated is String
        ? (DateTime.tryParse(rawUpdated)?.toUtc() ??
              DateTime.fromMillisecondsSinceEpoch(0, isUtc: true))
        : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

    return _ParsedManifest(
      metadata: meta,
      chunks: chunks,
      updatedAtUtc: updatedAtUtc,
    );
  }

  static Uint8List _decodeHex(String hex) {
    final out = Uint8List(hex.length ~/ 2);
    for (int i = 0; i < out.length; i++) {
      final byte = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      if (byte == null) {
        throw FileTransferProtocolException('Invalid hex digest in manifest.');
      }
      out[i] = byte;
    }
    return out;
  }

  static String _chunkFileName(int seq) =>
      'chunk_${seq.toString().padLeft(6, '0')}.bin';

  static String _baseName(String path) {
    final norm = path.replaceAll('\\', '/');
    final idx = norm.lastIndexOf('/');
    return idx >= 0 ? norm.substring(idx + 1) : norm;
  }
}

/// Persisted sender-side identity and original metadata for an outgoing transfer
/// so sender restarts reuse the exact `fileId` and original `chunkSize`.
class SenderTransferRecord {
  const SenderTransferRecord({
    required this.metadata,
    this.sourcePath,
    required this.updatedAtUtc,
  });

  final FileTransferMetadata metadata;
  final String? sourcePath;
  final DateTime updatedAtUtc;
}

/// Local storage for outgoing transfer identities keyed by content SHA-256 + filename.
class SenderResumeStore {
  SenderResumeStore({Directory? directory}) : _explicitDirectory = directory;

  static const int schemaVersion = 1;
  final Directory? _explicitDirectory;

  static Directory defaultDirectory() {
    if (Platform.isAndroid) {
      final base =
          PlatformStoragePaths.cachedAndroidResumeDir ??
          Directory.systemTemp.path;
      return Directory('$base${Platform.pathSeparator}sender_transfers');
    }
    if (Platform.isIOS || Platform.isMacOS) {
      final base =
          PlatformStoragePaths.cachedAppleAppSupportDir ??
          '${Directory.systemTemp.path}${Platform.pathSeparator}ChirpDrop';
      return Directory('$base${Platform.pathSeparator}sender_transfers');
    }
    final localAppData = Platform.environment['LOCALAPPDATA'];
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    final base = (localAppData != null && localAppData.trim().isNotEmpty)
        ? '$localAppData${Platform.pathSeparator}ChirpDrop'
        : (home != null && home.trim().isNotEmpty)
        ? '$home${Platform.pathSeparator}.chirpdrop'
        : Directory.systemTemp.path;
    return Directory('$base${Platform.pathSeparator}sender_transfers');
  }

  Directory get rootDirectory => _explicitDirectory ?? defaultDirectory();

  File _recordFileFor({
    required String sha256Hex,
    required String fileName,
  }) {
    final shaPrefix = sha256Hex.substring(0, 24);
    final nameHash = computeSha256Hex(utf8.encode(fileName)).substring(0, 12);
    return File(
      '${rootDirectory.path}${Platform.pathSeparator}tx_send_${shaPrefix}_$nameHash.json',
    );
  }

  /// Persists the sender's stable [metadata] (especially `fileId`, `chunkSize`,
  /// `totalSize`, and `sha256Hex`) before transmitting `META`.
  void saveOutgoingMetadata(
    FileTransferMetadata metadata, {
    String? sourcePath,
  }) {
    final dir = rootDirectory;
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final target = _recordFileFor(
      sha256Hex: metadata.sha256Hex,
      fileName: metadata.fileName,
    );
    final payload = jsonEncode(<String, Object?>{
      'schemaVersion': schemaVersion,
      'fileId': metadata.fileId,
      'fileName': metadata.fileName,
      'totalSize': metadata.totalSize,
      'chunkSize': metadata.chunkSize,
      'chunkCount': metadata.chunkCount,
      'sha256Hex': metadata.sha256Hex,
      'sourcePath': sourcePath,
      'updatedAtIso': DateTime.now().toUtc().toIso8601String(),
    });
    final tmp = File('${target.path}.tmp');
    tmp.writeAsStringSync(payload, flush: true);
    if (target.existsSync()) {
      target.deleteSync();
    }
    tmp.renameSync(target.path);
  }

  /// Looks up a matching prior outgoing transfer ONLY if SHA-256, byte size,
  /// and filename match identically.
  SenderTransferRecord? findMatchingRecord({
    required String fileName,
    required List<int> fileBytes,
    String? sha256Hex,
  }) {
    final digestHex = sha256Hex ?? computeSha256Hex(fileBytes);
    return findMatchingRecordByStats(
      fileName: fileName,
      fileSize: fileBytes.length,
      sha256Hex: digestHex,
    );
  }

  /// Looks up a matching prior outgoing transfer using precomputed SHA-256
  /// and exact file size (streaming-friendly without holding full bytes in RAM).
  SenderTransferRecord? findMatchingRecordByStats({
    required String fileName,
    required int fileSize,
    required String sha256Hex,
  }) {
    final file = _recordFileFor(sha256Hex: sha256Hex, fileName: fileName);
    if (!file.existsSync()) {
      return null;
    }
    try {
      final dynamic decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['schemaVersion'] != schemaVersion) return null;
      final fileId = decoded['fileId'];
      final savedName = decoded['fileName'];
      final totalSize = decoded['totalSize'];
      final chunkSize = decoded['chunkSize'];
      final chunkCount = decoded['chunkCount'];
      final savedSha = decoded['sha256Hex'];
      if (fileId is! int ||
          savedName is! String ||
          totalSize is! int ||
          chunkSize is! int ||
          chunkCount is! int ||
          savedSha is! String ||
          savedSha.length != 64) {
        return null;
      }
      if (savedSha != sha256Hex ||
          totalSize != fileSize ||
          savedName != fileName) {
        return null;
      }
      final meta = FileTransferMetadata(
        fileId: fileId,
        fileName: savedName,
        totalSize: totalSize,
        chunkSize: chunkSize,
        chunkCount: chunkCount,
        sha256Digest: TransferResumeStore._decodeHex(savedSha),
      );
      final rawUpdated = decoded['updatedAtIso'];
      final updatedAt = rawUpdated is String
          ? (DateTime.tryParse(rawUpdated)?.toUtc() ??
                DateTime.fromMillisecondsSinceEpoch(0, isUtc: true))
          : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      final rawSource = decoded['sourcePath'];
      return SenderTransferRecord(
        metadata: meta,
        sourcePath: rawSource is String ? rawSource : null,
        updatedAtUtc: updatedAt,
      );
    } catch (_) {
      return null;
    }
  }

  /// Removes the persisted outgoing transfer record once receiver confirms completion.
  void deleteRecord({
    required String sha256Hex,
    required String fileName,
  }) {
    final file = _recordFileFor(sha256Hex: sha256Hex, fileName: fileName);
    if (file.existsSync()) {
      file.deleteSync();
    }
  }
}

class _ChunkManifestEntry {
  const _ChunkManifestEntry({
    required this.length,
    required this.sha256Hex,
  });

  final int length;
  final String sha256Hex;
}

class _ParsedManifest {
  const _ParsedManifest({
    required this.metadata,
    required this.chunks,
    required this.updatedAtUtc,
  });

  final FileTransferMetadata metadata;
  final Map<int, _ChunkManifestEntry> chunks;
  final DateTime updatedAtUtc;
}
