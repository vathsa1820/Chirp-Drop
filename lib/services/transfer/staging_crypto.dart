import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import '../security/chirp_crypto.dart';
import 'sha256.dart';
import 'transfer_models.dart';

/// Exclusive in-process + OS-level writer lock preventing concurrent sessions or
/// processes from truncating, racing on, or overwriting the same staging target.
class StagingWriterLock {
  StagingWriterLock._(
    this.canonicalKey,
    this._lockFile,
    this._lockRaf,
    this.owner,
  );

  final String canonicalKey;
  final File _lockFile;
  final RandomAccessFile _lockRaf;
  final Object owner;

  static final Map<String, StagingWriterLock> _activeLocks =
      <String, StagingWriterLock>{};

  static String normalizePathKey(String path) {
    final norm = path
        .replaceAll('/', Platform.pathSeparator)
        .replaceAll('\\', Platform.pathSeparator);
    return Platform.isWindows ? norm.toLowerCase() : norm;
  }

  static void assertUnlockedForOther(String targetPath, {Object? owner}) {
    final key = normalizePathKey(targetPath);
    final existing = _activeLocks[key];
    if (existing != null &&
        (owner == null || !identical(existing.owner, owner))) {
      throw FileTransferProtocolException(
        'Concurrent staging operation rejected: "$targetPath" is active.',
      );
    }
  }

  static StagingWriterLock acquire(
    String targetPath, {
    required Object owner,
  }) {
    final key = normalizePathKey(targetPath);
    final existing = _activeLocks[key];
    if (existing != null) {
      if (identical(existing.owner, owner)) {
        return existing;
      }
      throw FileTransferProtocolException(
        'Concurrent staging writer rejected for "$targetPath".',
      );
    }
    final lockFile = File('$targetPath.lock');
    if (!lockFile.parent.existsSync()) {
      lockFile.parent.createSync(recursive: true);
    }
    final RandomAccessFile raf;
    try {
      raf = lockFile.openSync(mode: FileMode.write);
    } catch (e) {
      throw FileTransferProtocolException(
        'Could not acquire exclusive staging lock for "$targetPath": $e',
        e,
      );
    }
    try {
      raf.lockSync(FileLock.exclusive);
    } catch (e) {
      try {
        raf.closeSync();
      } catch (_) {}
      throw FileTransferProtocolException(
        'Could not acquire exclusive staging lock for "$targetPath": $e',
        e,
      );
    }
    final acquired = StagingWriterLock._(key, lockFile, raf, owner);
    _activeLocks[key] = acquired;
    return acquired;
  }

  void release() {
    if (identical(_activeLocks[canonicalKey], this)) {
      _activeLocks.remove(canonicalKey);
    }
    try {
      _lockRaf.unlockSync();
    } catch (_) {}
    try {
      _lockRaf.closeSync();
    } catch (_) {}
    try {
      if (_lockFile.existsSync()) {
        _lockFile.deleteSync();
      }
    } catch (_) {}
  }
}

/// Authenticated ChaCha20-Poly1305 encryption context for incomplete and
/// resumable received file transfers (`manifest.json`, `payload.part`, `chunks.log`).
///
/// Key separation & nonce uniqueness guarantees:
/// - Each transfer gets a fresh 256-bit CSPRNG [masterKey] persisted via
///   `SecureKeyStorage` (Windows DPAPI / AndroidKeyStore).
/// - Domain-separated root keys (`manifest`, `payloadRoot`, `logRoot`) are
///   derived using HKDF-SHA256 bound to `(fileId, totalSize, chunkSize, chunkCount, sha256)`.
/// - Every write session derives a fresh 256-bit session key from a new 16-byte
///   CSPRNG `sessionSalt` stored alongside each sealed record, paired with a
///   strictly monotonic `uint64` record counter for the 96-bit AEAD nonce.
///   Therefore no `(key, nonce)` pair is ever reused across crashes, restarts,
///   retries, or out-of-order chunk writes.
class StagingEncryptionContext {
  StagingEncryptionContext._({
    required Uint8List masterKey,
    required this.metadata,
    required Uint8List payloadRootKey,
    required Uint8List logRootKey,
  }) : _masterKey = Uint8List.fromList(masterKey),
       _payloadRootKey = Uint8List.fromList(payloadRootKey),
       _logRootKey = Uint8List.fromList(logRootKey),
       _writerPayloadSalt = ChirpCryptoUtils.randomBytes(sessionSaltBytes),
       _writerLogSalt = ChirpCryptoUtils.randomBytes(sessionSaltBytes),
       _writerManifestSalt = ChirpCryptoUtils.randomBytes(sessionSaltBytes);

  /// Creates an isolated staging AEAD context for [metadata] protected by
  /// 32-byte [masterKey]. Caller may wipe their copy after construction.
  factory StagingEncryptionContext.fromMasterKey({
    required Uint8List masterKey,
    required FileTransferMetadata metadata,
  }) {
    if (masterKey.length != masterKeyBytes) {
      throw ArgumentError.value(
        masterKey.length,
        'masterKey.length',
        'Staging master key must be exactly $masterKeyBytes bytes.',
      );
    }
    final contextSalt = _computeContextSalt(metadata);
    final payloadRoot = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: masterKey,
      salt: contextSalt,
      domain: 'ChirpDrop-v2-StagePayloadRoot',
      pairId: metadata.fileId,
      keyEpoch: 1,
      senderDir: 1,
      cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
    );
    final logRoot = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: masterKey,
      salt: contextSalt,
      domain: 'ChirpDrop-v2-StageLogRoot',
      pairId: metadata.fileId,
      keyEpoch: 1,
      senderDir: 1,
      cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
    );

    return StagingEncryptionContext._(
      masterKey: masterKey,
      metadata: metadata,
      payloadRootKey: payloadRoot,
      logRootKey: logRoot,
    );
  }

  /// Creates a staging context backed by an ephemeral in-memory random key
  /// for non-resumable streaming transfers.
  factory StagingEncryptionContext.ephemeral({
    required FileTransferMetadata metadata,
  }) {
    final ephemeral = ChirpCryptoUtils.randomBytes(masterKeyBytes);
    try {
      return StagingEncryptionContext.fromMasterKey(
        masterKey: ephemeral,
        metadata: metadata,
      );
    } finally {
      ChirpCryptoUtils.zeroBytes(ephemeral);
    }
  }

  static const int masterKeyBytes = 32;
  static const int sessionSaltBytes = 16;
  static const int tagBytes = ChirpAeadCipher.tagLengthBytes; // 16
  static const int slotMagic0 = 0x43; // 'C'
  static const int slotMagic1 = 0x53; // 'S'
  static const int slotHeaderBytes = 30; // 2 magic + 16 salt + 8 ctr + 4 len
  static const int slotFixedOverheadBytes = slotHeaderBytes + tagBytes; // 46
  static const String logLinePrefix = 'ENC1:';
  static const int logRecordVersion = 1;
  static const int logPlaintextBytes = 40; // 4 seq + 4 len + 32 chunkSha256
  static const int logFrameBytes = 1 + sessionSaltBytes + 8 + logPlaintextBytes + tagBytes; // 81
  static const int expectedLogLineChars = 5 + ((logFrameBytes + 2) ~/ 3) * 4;
  static const String storageKeyPrefix = 'staging_key_v1_';
  static const int _maxCounter = 0xFFFFFFFFFFFF; // uint48 safe JS/Dart bound

  static final DartChacha20 _chaCha = DartChacha20.poly1305Aead();

  final FileTransferMetadata metadata;
  final Uint8List _masterKey;
  final Uint8List _payloadRootKey;
  final Uint8List _logRootKey;

  final Uint8List _writerPayloadSalt;
  final Uint8List _writerLogSalt;
  final Uint8List _writerManifestSalt;

  int _payloadWriteCounter = 0;
  int _logWriteCounter = 0;
  int _manifestWriteCounter = 0;
  bool _wiped = false;

  static final Uint8List _chunkAadPrefix = Uint8List.fromList(
    utf8.encode('ChirpDrop-StageChunk-v1'),
  );
  static final Uint8List _logAadPrefix = Uint8List.fromList(
    utf8.encode('ChirpDrop-StageLog-v1'),
  );
  static final Uint8List _manifestAadPrefix = Uint8List.fromList(
    utf8.encode('ChirpDrop-StageManifest-v1'),
  );

  final Map<String, ({Uint8List rawKey, SecretKeyData secretKey})> _sessionKeyCache =
      <String, ({Uint8List rawKey, SecretKeyData secretKey})>{};

  static Uint8List _computeContextSalt(FileTransferMetadata meta) {
    final nameHash = computeSha256Hex(utf8.encode(meta.fileName));
    final spec = utf8.encode(
      'ChirpDrop-v2-StageCtx|${meta.fileId}|${meta.totalSize}|${meta.chunkSize}|${meta.chunkCount}|${meta.sha256Hex}|$nameHash',
    );
    return computeSha256(spec);
  }

  bool get isWiped => _wiped;

  /// Canonical storage key name inside [SecureKeyStorage] for [fileId] + [sha256Hex].
  static String storageKeyFor({
    required int fileId,
    required String sha256Hex,
  }) {
    final prefix = sha256Hex.substring(0, 16);
    return '$storageKeyPrefix${fileId}_$prefix';
  }

  /// Fixed on-disk byte stride per chunk slot in encrypted `payload.part`.
  static int slotStride(int chunkSize) => slotFixedOverheadBytes + chunkSize;

  /// Fixed on-disk byte offset for [sequenceNumber] in encrypted `payload.part`.
  int offsetForChunk(int sequenceNumber) =>
      sequenceNumber * slotStride(metadata.chunkSize);

  void _ensureActive() {
    if (_wiped) {
      throw const ChirpSecurityException(
        'Cannot use StagingEncryptionContext after secrets have been wiped.',
      );
    }
  }

  SecretKeyData _resolveSessionKey({
    required String purposeTag,
    required Uint8List rootKey,
    required Uint8List sessionSalt,
  }) {
    if (sessionSalt.length != sessionSaltBytes) {
      throw AuthenticationFailedException(
        'Invalid staging session salt length ${sessionSalt.length}.',
      );
    }
    final cacheKey =
        '$purposeTag:${ChirpCryptoUtils.encodeBase64UrlNoPad(sessionSalt)}';
    final cached = _sessionKeyCache[cacheKey];
    if (cached != null) {
      return cached.secretKey;
    }
    if (_sessionKeyCache.length >= 16) {
      final oldestKey = _sessionKeyCache.keys.first;
      final removed = _sessionKeyCache.remove(oldestKey);
      if (removed != null) {
        ChirpCryptoUtils.zeroBytes(removed.rawKey);
      }
    }
    final derived = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: rootKey,
      salt: sessionSalt,
      domain: purposeTag,
      pairId: metadata.fileId,
      keyEpoch: 1,
      senderDir: 1,
      cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
    );
    final secretKey = SecretKeyData(derived);
    _sessionKeyCache[cacheKey] = (rawKey: derived, secretKey: secretKey);
    return secretKey;
  }

  Uint8List _buildNonce(int counter) {
    if (counter < 0 || counter >= _maxCounter) {
      throw const NonceExhaustedException(
        'Staging AEAD counter exhausted uint48 limit.',
      );
    }
    final nonce = Uint8List(12);
    final view = ByteData.sublistView(nonce);
    final hi = (counter ~/ 0x100000000) & 0xFFFFFFFF;
    final lo = counter & 0xFFFFFFFF;
    view.setUint32(4, hi, Endian.big);
    view.setUint32(8, lo, Endian.big);
    return nonce;
  }

  static int _readUint48Counter(ByteData view, int offset) {
    final hi = view.getUint32(offset, Endian.big);
    final lo = view.getUint32(offset + 4, Endian.big);
    if ((hi & ~0xFFFF) != 0) {
      throw const AuthenticationFailedException(
        'Corrupted staging AEAD counter exceeds uint48 range.',
      );
    }
    return hi * 0x100000000 + lo;
  }

  static void _writeUint48Counter(ByteData view, int offset, int counter) {
    final hi = (counter ~/ 0x100000000) & 0xFFFFFFFF;
    final lo = counter & 0xFFFFFFFF;
    view.setUint32(offset, hi, Endian.big);
    view.setUint32(offset + 4, lo, Endian.big);
  }

  Uint8List _buildChunkAad({
    required int seq,
    required int plainLen,
    required int counter,
  }) {
    final pLen = _chunkAadPrefix.length;
    final out = Uint8List(pLen + 4 + 32 + 4 + 4 + 8);
    out.setAll(0, _chunkAadPrefix);
    final view = ByteData.sublistView(out);
    view.setUint32(pLen, metadata.fileId, Endian.big);
    out.setAll(pLen + 4, metadata.sha256Digest);
    final p = pLen + 36;
    view.setUint32(p, seq, Endian.big);
    view.setUint32(p + 4, plainLen, Endian.big);
    _writeUint48Counter(view, p + 8, counter);
    return out;
  }

  Uint8List _buildLogAad(int counter) {
    final pLen = _logAadPrefix.length;
    final out = Uint8List(pLen + 4 + 32 + 8);
    out.setAll(0, _logAadPrefix);
    final view = ByteData.sublistView(out);
    view.setUint32(pLen, metadata.fileId, Endian.big);
    out.setAll(pLen + 4, metadata.sha256Digest);
    _writeUint48Counter(view, pLen + 36, counter);
    return out;
  }

  Uint8List _manifestAad({
    required int fileId,
    required String sha16,
    required int counter,
  }) {
    final pLen = _manifestAadPrefix.length;
    final shaBytes = utf8.encode(sha16);
    final out = Uint8List(pLen + 4 + shaBytes.length + 8);
    out.setAll(0, _manifestAadPrefix);
    var p = pLen;
    final view = ByteData.sublistView(out);
    view.setUint32(p, fileId, Endian.big);
    p += 4;
    out.setAll(p, shaBytes);
    p += shaBytes.length;
    _writeUint48Counter(view, p, counter);
    return out;
  }

  /// Encrypts one chunk [plainChunk] for slot [seq] into its exact on-disk
  /// fixed-stride slot record (`[magic(2) | salt(16) | counter(8) | len(4) | ciphertext(N) | mac(16)]`).
  Uint8List sealChunkSlot(int seq, Uint8List plainChunk) {
    _ensureActive();
    if (seq < 0 || seq >= metadata.chunkCount) {
      throw ArgumentError.value(seq, 'seq', 'Chunk sequence out of bounds.');
    }
    final expectedLen = metadata.expectedChunkLength(seq);
    if (plainChunk.length != expectedLen) {
      throw ArgumentError.value(
        plainChunk.length,
        'plainChunk.length',
        'Expected $expectedLen bytes for chunk $seq.',
      );
    }

    if (_payloadWriteCounter >= _maxCounter) {
      throw const NonceExhaustedException(
        'Staging payload AEAD counter exhausted uint48 limit.',
      );
    }
    final ctr = _payloadWriteCounter++;
    final nonce = _buildNonce(ctr);
    final key = _resolveSessionKey(
      purposeTag: 'ChirpDrop-StagePayloadSession-v1',
      rootKey: _payloadRootKey,
      sessionSalt: _writerPayloadSalt,
    );
    final aad = _buildChunkAad(
      seq: seq,
      plainLen: plainChunk.length,
      counter: ctr,
    );
    final box = _chaCha.encryptSync(
      plainChunk,
      secretKey: key,
      nonce: nonce,
      aad: aad,
    );

    final recordLen = slotHeaderBytes + plainChunk.length + tagBytes;
    final out = Uint8List(recordLen);
    out[0] = slotMagic0;
    out[1] = slotMagic1;
    out.setAll(2, _writerPayloadSalt);
    final view = ByteData.sublistView(out);
    _writeUint48Counter(view, 18, ctr);
    view.setUint32(26, plainChunk.length, Endian.big);
    out.setAll(slotHeaderBytes, box.cipherText);
    out.setAll(slotHeaderBytes + plainChunk.length, box.mac.bytes);
    return out;
  }

  /// Decrypts and authenticates a chunk slot read from `payload.part`.
  ///
  /// Returns `null` ONLY if the entire header region `[0..slotHeaderBytes)` is
  /// zero-filled (an unwritten sparse gap in `payload.part`). Any non-zero
  /// malformed header, length mismatch, or Poly1305 tag failure throws
  /// [AuthenticationFailedException].
  Uint8List? openChunkSlot(int seq, Uint8List slotBytes) {
    _ensureActive();
    if (seq < 0 || seq >= metadata.chunkCount) {
      throw ArgumentError.value(seq, 'seq', 'Chunk sequence out of bounds.');
    }
    final expectedLen = metadata.expectedChunkLength(seq);

    if (slotBytes.length < slotHeaderBytes) {
      bool allZeros = true;
      for (final b in slotBytes) {
        if (b != 0) {
          allZeros = false;
          break;
        }
      }
      if (allZeros) return null;
      throw AuthenticationFailedException(
        'Truncated encrypted staging slot $seq (${slotBytes.length} bytes).',
      );
    }

    if (slotBytes[0] == 0 && slotBytes[1] == 0) {
      bool allZeroHeader = true;
      for (int i = 0; i < slotHeaderBytes; i++) {
        if (slotBytes[i] != 0) {
          allZeroHeader = false;
          break;
        }
      }
      if (allZeroHeader) return null;
    }

    if (slotBytes[0] != slotMagic0 || slotBytes[1] != slotMagic1) {
      throw AuthenticationFailedException(
        'Corrupted or unauthenticated magic header in staging slot $seq.',
      );
    }

    final view = ByteData.sublistView(slotBytes);
    final salt = Uint8List.sublistView(slotBytes, 2, 18);
    final ctr = _readUint48Counter(view, 18);
    final plainLen = view.getUint32(26, Endian.big);

    if (plainLen != expectedLen) {
      throw AuthenticationFailedException(
        'Staging slot $seq length mismatch ($plainLen != expected $expectedLen).',
      );
    }
    final neededLen = slotHeaderBytes + plainLen + tagBytes;
    if (slotBytes.length < neededLen) {
      throw AuthenticationFailedException(
        'Truncated ciphertext/tag in staging slot $seq.',
      );
    }

    final ciphertext = Uint8List.sublistView(
      slotBytes,
      slotHeaderBytes,
      slotHeaderBytes + plainLen,
    );
    final mac = Uint8List.sublistView(
      slotBytes,
      slotHeaderBytes + plainLen,
      neededLen,
    );
    final key = _resolveSessionKey(
      purposeTag: 'ChirpDrop-StagePayloadSession-v1',
      rootKey: _payloadRootKey,
      sessionSalt: salt,
    );
    final nonce = _buildNonce(ctr);
    final aad = _buildChunkAad(seq: seq, plainLen: plainLen, counter: ctr);

    try {
      final clear = _chaCha.decryptSync(
        SecretBox(ciphertext, nonce: nonce, mac: Mac(mac)),
        secretKey: key,
        aad: aad,
      );
      return Uint8List.fromList(clear);
    } on SecretBoxAuthenticationError catch (e) {
      throw AuthenticationFailedException(
        'Staging chunk $seq failed AEAD authentication.',
        e,
      );
    }
  }

  /// Seals one chunk log record `(seq, len, chunkSha256Bytes)` into a single
  /// `ENC1:<base64url>` line (including trailing `\n`).
  String sealLogRecord({
    required int sequenceNumber,
    required int chunkLength,
    required Uint8List chunkSha256Digest,
  }) {
    _ensureActive();
    if (sequenceNumber < 0 || sequenceNumber >= metadata.chunkCount) {
      throw ArgumentError.value(
        sequenceNumber,
        'sequenceNumber',
        'Log record chunk sequence out of bounds.',
      );
    }
    final expectedLen = metadata.expectedChunkLength(sequenceNumber);
    if (chunkLength != expectedLen) {
      throw ArgumentError.value(
        chunkLength,
        'chunkLength',
        'Log record chunk length mismatch for chunk $sequenceNumber.',
      );
    }
    if (chunkSha256Digest.length != 32) {
      throw ArgumentError.value(
        chunkSha256Digest.length,
        'chunkSha256Digest.length',
        'Must be 32-byte SHA-256 digest.',
      );
    }
    if (_logWriteCounter >= _maxCounter) {
      throw const NonceExhaustedException(
        'Staging log AEAD counter exhausted uint48 limit.',
      );
    }
    final plain = Uint8List(logPlaintextBytes);
    final plainView = ByteData.sublistView(plain);
    plainView.setUint32(0, sequenceNumber, Endian.big);
    plainView.setUint32(4, chunkLength, Endian.big);
    plain.setAll(8, chunkSha256Digest);

    final ctr = _logWriteCounter++;
    final key = _resolveSessionKey(
      purposeTag: 'ChirpDrop-StageLogSession-v1',
      rootKey: _logRootKey,
      sessionSalt: _writerLogSalt,
    );
    final nonce = _buildNonce(ctr);
    final aad = _buildLogAad(ctr);

    try {
      final box = _chaCha.encryptSync(
        plain,
        secretKey: key,
        nonce: nonce,
        aad: aad,
      );
      final frame = Uint8List(logFrameBytes);
      frame[0] = logRecordVersion;
      frame.setAll(1, _writerLogSalt);
      final view = ByteData.sublistView(frame);
      _writeUint48Counter(view, 1 + sessionSaltBytes, ctr);
      const bodyOffset = 1 + sessionSaltBytes + 8;
      frame.setAll(bodyOffset, box.cipherText);
      frame.setAll(bodyOffset + logPlaintextBytes, box.mac.bytes);
      return '$logLinePrefix${ChirpCryptoUtils.encodeBase64UrlNoPad(frame)}\n';
    } finally {
      ChirpCryptoUtils.zeroBytes(plain);
    }
  }

  /// Authenticates and decrypts one `ENC1:<base64url>` log line.
  /// Throws [AuthenticationFailedException] on any tampering, wrong key, or
  /// malformed frame.
  ({int sequenceNumber, int chunkLength, String chunkSha256Hex}) openLogRecord(
    String line,
  ) {
    _ensureActive();
    final trimmed = line.trim();
    if (!trimmed.startsWith(logLinePrefix)) {
      throw const AuthenticationFailedException(
        'Unauthenticated plaintext or unrecognized entry in chunks.log.',
      );
    }
    final Uint8List frame;
    try {
      frame = ChirpCryptoUtils.decodeBase64UrlNoPad(
        trimmed.substring(logLinePrefix.length),
      );
    } catch (e) {
      throw AuthenticationFailedException(
        'Malformed base64url entry in encrypted chunks.log.',
        e,
      );
    }
    if (frame.length != logFrameBytes || frame[0] != logRecordVersion) {
      throw AuthenticationFailedException(
        'Invalid encrypted chunks.log record size or version (${frame.length} bytes).',
      );
    }

    final salt = Uint8List.sublistView(frame, 1, 1 + sessionSaltBytes);
    final view = ByteData.sublistView(frame);
    final ctr = _readUint48Counter(view, 1 + sessionSaltBytes);
    const bodyOffset = 1 + sessionSaltBytes + 8;
    final ciphertext = Uint8List.sublistView(
      frame,
      bodyOffset,
      bodyOffset + logPlaintextBytes,
    );
    final mac = Uint8List.sublistView(
      frame,
      bodyOffset + logPlaintextBytes,
      logFrameBytes,
    );

    final key = _resolveSessionKey(
      purposeTag: 'ChirpDrop-StageLogSession-v1',
      rootKey: _logRootKey,
      sessionSalt: salt,
    );
    final nonce = _buildNonce(ctr);
    final aad = _buildLogAad(ctr);

    final Uint8List clear;
    try {
      clear = Uint8List.fromList(
        _chaCha.decryptSync(
          SecretBox(
            ciphertext,
            nonce: nonce,
            mac: Mac(mac),
          ),
          secretKey: key,
          aad: aad,
        ),
      );
    } on SecretBoxAuthenticationError catch (e) {
      throw AuthenticationFailedException(
        'Encrypted chunks.log entry failed AEAD verification.',
        e,
      );
    }

    try {
      final clearView = ByteData.sublistView(clear);
      final seq = clearView.getUint32(0, Endian.big);
      final len = clearView.getUint32(4, Endian.big);
      if (seq < 0 ||
          seq >= metadata.chunkCount ||
          len != metadata.expectedChunkLength(seq)) {
        throw const AuthenticationFailedException(
          'Authenticated chunks.log entry violates transfer chunk bounds.',
        );
      }
      final hexBuf = StringBuffer();
      for (int i = 8; i < 40; i++) {
        hexBuf.write(clear[i].toRadixString(16).padLeft(2, '0'));
      }
      return (
        sequenceNumber: seq,
        chunkLength: len,
        chunkSha256Hex: hexBuf.toString(),
      );
    } finally {
      ChirpCryptoUtils.zeroBytes(clear);
    }
  }

  /// Seals the inner manifest JSON object with AEAD using `(masterKey, fileId, sha16)`
  /// so `fileName`, `totalSize`, `chunkSize`, `chunkCount`, full `sha256Hex`, and
  /// chunk entries remain encrypted & authenticated at rest yet readable during
  /// restart discovery (`listRecoverableSummaries`) via folder key lookup.
  Map<String, Object?> sealManifestEnvelope(Map<String, Object?> plainJson) {
    _ensureActive();
    final sha16 = metadata.sha256Hex.substring(0, 16);
    final ctxBytes = utf8.encode(
      'ChirpDrop-v2-StageManifestFile|${metadata.fileId}|$sha16',
    );
    final ctxSalt = computeSha256(ctxBytes);
    final manifestFileKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: _masterKey,
      salt: ctxSalt,
      domain: 'ChirpDrop-StageManifestFileRoot-v1',
      pairId: metadata.fileId,
      keyEpoch: 1,
      senderDir: 1,
      cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
    );
    final sessionKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: manifestFileKey,
      salt: _writerManifestSalt,
      domain: 'ChirpDrop-StageManifestSession-v1',
      pairId: metadata.fileId,
      keyEpoch: 1,
      senderDir: 1,
      cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
    );
    if (_manifestWriteCounter >= _maxCounter) {
      throw const NonceExhaustedException(
        'Staging manifest AEAD counter exhausted uint48 limit.',
      );
    }
    final plainBytes = Uint8List.fromList(utf8.encode(jsonEncode(plainJson)));
    final ctr = _manifestWriteCounter++;
    final nonce = _buildNonce(ctr);
    final aad = _manifestAad(fileId: metadata.fileId, sha16: sha16, counter: ctr);

    try {
      final box = _chaCha.encryptSync(
        plainBytes,
        secretKey: SecretKeyData(sessionKey),
        nonce: nonce,
        aad: aad,
      );
      return <String, Object?>{
        'schemaVersion': 2,
        'encrypted': true,
        'fileId': metadata.fileId,
        'sha256Prefix': sha16,
        'salt': ChirpCryptoUtils.encodeBase64UrlNoPad(_writerManifestSalt),
        'counter': ctr,
        'ciphertext': ChirpCryptoUtils.encodeBase64UrlNoPad(box.cipherText),
        'mac': ChirpCryptoUtils.encodeBase64UrlNoPad(box.mac.bytes),
      };
    } finally {
      ChirpCryptoUtils.zeroBytes(plainBytes);
      ChirpCryptoUtils.zeroBytes(manifestFileKey);
      ChirpCryptoUtils.zeroBytes(sessionKey);
    }
  }

  /// Authenticates and decrypts an encrypted v2 manifest JSON envelope using
  /// [masterKey]. Throws [AuthenticationFailedException] on any tampering,
  /// key mismatch, or malformed structure.
  static Map<String, dynamic> openManifestEnvelope({
    required Uint8List masterKey,
    required Map<String, dynamic> envelope,
    required int expectedFileId,
    required String expectedSha16,
  }) {
    if (masterKey.length != masterKeyBytes) {
      throw AuthenticationFailedException(
        'Invalid staging master key length ${masterKey.length}.',
      );
    }
    if (envelope['encrypted'] != true) {
      throw const AuthenticationFailedException(
        'Expected encrypted manifest envelope.',
      );
    }
    final rawSalt = envelope['salt'];
    final rawCtr = envelope['counter'];
    final rawCt = envelope['ciphertext'];
    final rawMac = envelope['mac'];
    final outerFileId = envelope['fileId'];
    final outerSha16 = envelope['sha256Prefix'];
    if (rawSalt is! String ||
        rawCtr is! int ||
        rawCt is! String ||
        rawMac is! String ||
        outerFileId != expectedFileId ||
        outerSha16 != expectedSha16) {
      throw const AuthenticationFailedException(
        'Malformed or mismatched encrypted manifest header.',
      );
    }
    if (rawCtr < 0 || rawCtr >= _maxCounter) {
      throw const AuthenticationFailedException(
        'Manifest AEAD counter out of range.',
      );
    }

    final Uint8List salt;
    final Uint8List ct;
    final Uint8List mac;
    try {
      salt = ChirpCryptoUtils.decodeBase64UrlNoPad(rawSalt);
      ct = ChirpCryptoUtils.decodeBase64UrlNoPad(rawCt);
      mac = ChirpCryptoUtils.decodeBase64UrlNoPad(rawMac);
    } catch (e) {
      throw AuthenticationFailedException(
        'Invalid base64url data in manifest.',
        e,
      );
    }
    if (salt.length != sessionSaltBytes || mac.length != tagBytes) {
      throw const AuthenticationFailedException(
        'Invalid salt or MAC length in encrypted manifest.',
      );
    }

    // Reconstruct temporary manifest root key using envelope public lookup
    // context salt bound to AAD, and verify full metadata inside after open.
    final ctxBytes = utf8.encode('ChirpDrop-v2-StageManifestFile|$outerFileId|$outerSha16');
    final ctxSalt = computeSha256(ctxBytes);
    final manifestFileKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: masterKey,
      salt: ctxSalt,
      domain: 'ChirpDrop-StageManifestFileRoot-v1',
      pairId: outerFileId,
      keyEpoch: 1,
      senderDir: 1,
      cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
    );
    final sessionKey = ChirpKeyDerivation.deriveSessionKeySync(
      rootKey: manifestFileKey,
      salt: salt,
      domain: 'ChirpDrop-StageManifestSession-v1',
      pairId: outerFileId,
      keyEpoch: 1,
      senderDir: 1,
      cipherSuite: ChirpCipherSuite.chaCha20Poly1305,
    );

    final nonce = Uint8List(12);
    final nonceView = ByteData.sublistView(nonce);
    nonceView.setUint32(4, (rawCtr ~/ 0x100000000) & 0xFFFFFFFF, Endian.big);
    nonceView.setUint32(8, rawCtr & 0xFFFFFFFF, Endian.big);

    final prefix = utf8.encode('ChirpDrop-StageManifest-v1');
    final shaBytes = utf8.encode(expectedSha16);
    final aad = Uint8List(prefix.length + 4 + shaBytes.length + 8);
    aad.setAll(0, prefix);
    var p = prefix.length;
    final aadView = ByteData.sublistView(aad);
    aadView.setUint32(p, expectedFileId, Endian.big);
    p += 4;
    aad.setAll(p, shaBytes);
    p += shaBytes.length;
    _writeUint48Counter(aadView, p, rawCtr);

    try {
      final clear = _chaCha.decryptSync(
        SecretBox(ct, nonce: nonce, mac: Mac(mac)),
        secretKey: SecretKeyData(sessionKey),
        aad: aad,
      );
      try {
        final decoded = jsonDecode(utf8.decode(clear));
        if (decoded is! Map<String, dynamic>) {
          throw const AuthenticationFailedException(
            'Decrypted manifest root must be a JSON object.',
          );
        }
        final innerFileId = decoded['fileId'];
        final innerSha = decoded['sha256Hex'];
        if (innerFileId != expectedFileId ||
            innerSha is! String ||
            !innerSha.startsWith(expectedSha16)) {
          throw const AuthenticationFailedException(
            'Encrypted manifest inner metadata does not match envelope identity.',
          );
        }
        return decoded;
      } catch (e) {
        if (e is AuthenticationFailedException) rethrow;
        throw AuthenticationFailedException(
          'Malformed JSON inside encrypted manifest.',
          e,
        );
      } finally {
        ChirpCryptoUtils.zeroBytes(clear);
      }
    } on SecretBoxAuthenticationError catch (e) {
      throw AuthenticationFailedException(
        'Encrypted manifest failed AEAD authentication.',
        e,
      );
    } finally {
      ChirpCryptoUtils.zeroBytes(manifestFileKey);
      ChirpCryptoUtils.zeroBytes(sessionKey);
    }
  }

  /// Wipes all cryptographic keys and session caches from memory.
  void wipeSecrets() {
    if (_wiped) return;
    _wiped = true;
    ChirpCryptoUtils.zeroBytes(_masterKey);
    ChirpCryptoUtils.zeroBytes(_payloadRootKey);
    ChirpCryptoUtils.zeroBytes(_logRootKey);
    ChirpCryptoUtils.zeroBytes(_writerPayloadSalt);
    ChirpCryptoUtils.zeroBytes(_writerLogSalt);
    ChirpCryptoUtils.zeroBytes(_writerManifestSalt);
    for (final entry in _sessionKeyCache.values) {
      ChirpCryptoUtils.zeroBytes(entry.rawKey);
    }
    _sessionKeyCache.clear();
  }
}
