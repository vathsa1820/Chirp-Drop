import 'dart:collection';
import 'dart:io' show Directory, File, FileMode, Platform, RandomAccessFile;
import 'dart:typed_data';

import '../security/chirp_crypto.dart';
import '../security/offline_pairing_service.dart';
import 'file_transfer_codec.dart';
import 'sha256.dart';
import 'staging_crypto.dart';
import 'transfer_models.dart';

/// Abstraction supplying individual [FileChunk]s either from memory or lazily
/// from disk via [RandomAccessFile].
abstract interface class FileTransferChunkSource {
  FileTransferMetadata get metadata;
  bool get isClosed;
  FileChunk readChunkSync(int sequenceNumber);
  Future<FileChunk> readChunk(int sequenceNumber);
  void closeSync();
  Future<void> close();
}

class _InMemoryChunkSource implements FileTransferChunkSource {
  _InMemoryChunkSource({
    required this.metadata,
    required this._chunks,
  });

  @override
  final FileTransferMetadata metadata;
  final List<FileChunk> _chunks;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  FileChunk readChunkSync(int sequenceNumber) {
    if (_closed) {
      throw const FileTransferProtocolException('Chunk source is already closed.');
    }
    return _chunks[sequenceNumber];
  }

  @override
  Future<FileChunk> readChunk(int sequenceNumber) async =>
      readChunkSync(sequenceNumber);

  @override
  void closeSync() => _closed = true;

  @override
  Future<void> close() async => _closed = true;
}

/// Disk-backed chunk reader using [RandomAccessFile] to stream single chunks
/// on demand while verifying file size and mtime before every read.
class RandomAccessFileChunkSource implements FileTransferChunkSource {
  RandomAccessFileChunkSource._({
    required this.sourceFile,
    required this.metadata,
    required this.expectedLengthBytes,
    required this.expectedModifiedUtc,
    required this._raf,
  });

  static Future<RandomAccessFileChunkSource> open({
    required File file,
    required FileTransferMetadata metadata,
    required int expectedLengthBytes,
    required DateTime expectedModifiedUtc,
  }) async {
    final raf = await file.open(mode: FileMode.read);
    try {
      final stat = await file.stat();
      if (stat.size != expectedLengthBytes ||
          stat.modified.toUtc() != expectedModifiedUtc ||
          await raf.length() != expectedLengthBytes) {
        throw FileTransferProtocolException(
          'Source file "${file.path}" changed before transfer began.',
        );
      }
      return RandomAccessFileChunkSource._(
        sourceFile: file,
        metadata: metadata,
        expectedLengthBytes: expectedLengthBytes,
        expectedModifiedUtc: expectedModifiedUtc,
        raf: raf,
      );
    } catch (e) {
      await raf.close();
      rethrow;
    }
  }

  final File sourceFile;
  @override
  final FileTransferMetadata metadata;
  final int expectedLengthBytes;
  final DateTime expectedModifiedUtc;

  RandomAccessFile? _raf;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  void _ensureIntegritySync() {
    if (_closed || _raf == null) {
      throw const FileTransferProtocolException(
        'Disk-backed chunk source has been closed.',
      );
    }
    final stat = sourceFile.statSync();
    if (stat.size != expectedLengthBytes ||
        stat.modified.toUtc() != expectedModifiedUtc ||
        _raf!.lengthSync() != expectedLengthBytes) {
      closeSync();
      throw FileTransferProtocolException(
        'Source file "${sourceFile.path}" was modified or truncated during transfer.',
      );
    }
  }

  Future<void> _ensureIntegrityAsync() async {
    if (_closed || _raf == null) {
      throw const FileTransferProtocolException(
        'Disk-backed chunk source has been closed.',
      );
    }
    final stat = await sourceFile.stat();
    if (stat.size != expectedLengthBytes ||
        stat.modified.toUtc() != expectedModifiedUtc ||
        await _raf!.length() != expectedLengthBytes) {
      await close();
      throw FileTransferProtocolException(
        'Source file "${sourceFile.path}" was modified or truncated during transfer.',
      );
    }
  }

  @override
  FileChunk readChunkSync(int sequenceNumber) {
    _ensureIntegritySync();
    final expectedLen = metadata.expectedChunkLength(sequenceNumber);
    final offset = sequenceNumber * metadata.chunkSize;
    _raf!.setPositionSync(offset);
    final buf = Uint8List(expectedLen);
    int filled = 0;
    while (filled < expectedLen) {
      final read = _raf!.readIntoSync(buf, filled, expectedLen);
      if (read <= 0) {
        closeSync();
        throw FileTransferProtocolException(
          'Unexpected EOF reading chunk $sequenceNumber of "${sourceFile.path}".',
        );
      }
      filled += read;
    }
    return FileChunk(
      fileId: metadata.fileId,
      sequenceNumber: sequenceNumber,
      data: buf,
    );
  }

  @override
  Future<FileChunk> readChunk(int sequenceNumber) async {
    await _ensureIntegrityAsync();
    final expectedLen = metadata.expectedChunkLength(sequenceNumber);
    final offset = sequenceNumber * metadata.chunkSize;
    await _raf!.setPosition(offset);
    final buf = Uint8List(expectedLen);
    int filled = 0;
    while (filled < expectedLen) {
      final read = await _raf!.readInto(buf, filled, expectedLen);
      if (read <= 0) {
        await close();
        throw FileTransferProtocolException(
          'Unexpected EOF reading chunk $sequenceNumber of "${sourceFile.path}".',
        );
      }
      filled += read;
    }
    return FileChunk(
      fileId: metadata.fileId,
      sequenceNumber: sequenceNumber,
      data: buf,
    );
  }

  @override
  void closeSync() {
    if (_closed) return;
    _closed = true;
    final handle = _raf;
    _raf = null;
    if (handle != null) {
      try {
        handle.closeSync();
      } catch (_) {}
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final handle = _raf;
    _raf = null;
    if (handle != null) {
      try {
        await handle.close();
      } catch (_) {}
    }
  }
}

/// Stateful sender-side session managing metadata, ordered file chunks, ACK
/// tracking, and selective retransmission queuing (independent of audio I/O).
class FileTransferSenderSession {
  FileTransferSenderSession._({
    required this.metadata,
    required List<FileChunk> chunks,
    required this._chunkSource,
    required this.isDiskBacked,
    this.encryptionContext,
    this.allowLegacyPlaintext = true,
  }) : chunks = List<FileChunk>.unmodifiable(chunks),
       _ackedBitset = _ChunkPresenceBitset(metadata.chunkCount),
       _tailPendingCount = metadata.chunkCount;

  /// Creates an in-memory sender session by hashing and chunking [fileBytes].
  factory FileTransferSenderSession.fromFileBytes({
    required String fileName,
    required List<int> fileBytes,
    int? fileId,
    int chunkSize = TransferProtocolConstants.defaultChunkSize,
    TransferEncryptionContext? encryptionContext,
    bool allowLegacyPlaintext = true,
  }) {
    final prepared = FileTransferCodec.prepareTransfer(
      fileName: fileName,
      fileBytes: fileBytes,
      fileId: fileId,
      chunkSize: chunkSize,
    );
    return FileTransferSenderSession._(
      metadata: prepared.metadata,
      chunks: prepared.chunks,
      chunkSource: _InMemoryChunkSource(
        metadata: prepared.metadata,
        chunks: prepared.chunks,
      ),
      isDiskBacked: false,
      encryptionContext: encryptionContext,
      allowLegacyPlaintext: allowLegacyPlaintext && encryptionContext == null,
    );
  }

  /// Creates a disk-backed streaming sender session using incremental SHA-256
  /// and lazy [RandomAccessFile] chunk reads (constant memory regardless of file size).
  static Future<FileTransferSenderSession> fromFile(
    File file, {
    String? fileName,
    int? fileId,
    int chunkSize = TransferProtocolConstants.defaultChunkSize,
    Uint8List? precomputedSha256Digest,
    int? preverifiedFileSize,
    DateTime? preverifiedModifiedUtc,
    TransferEncryptionContext? encryptionContext,
    bool allowLegacyPlaintext = true,
  }) async {
    final prepared = await FileTransferCodec.prepareTransferFromFile(
      file: file,
      fileName: fileName,
      fileId: fileId,
      chunkSize: chunkSize,
      precomputedSha256Digest: precomputedSha256Digest,
      preverifiedFileSize: preverifiedFileSize,
      preverifiedModifiedUtc: preverifiedModifiedUtc,
    );
    final source = await RandomAccessFileChunkSource.open(
      file: file,
      metadata: prepared.metadata,
      expectedLengthBytes: prepared.fileSize,
      expectedModifiedUtc: prepared.modifiedUtc,
    );
    return FileTransferSenderSession._(
      metadata: prepared.metadata,
      chunks: const <FileChunk>[],
      chunkSource: source,
      isDiskBacked: true,
      encryptionContext: encryptionContext,
      allowLegacyPlaintext: allowLegacyPlaintext && encryptionContext == null,
    );
  }

  final FileTransferMetadata metadata;
  final List<FileChunk> chunks;
  final FileTransferChunkSource _chunkSource;
  final bool isDiskBacked;
  final TransferEncryptionContext? encryptionContext;
  final bool allowLegacyPlaintext;
  bool get isEncrypted => encryptionContext != null;
  bool get isClosed => _chunkSource.isClosed;

  final _ChunkPresenceBitset _ackedBitset;
  final Queue<int> _retryQueue = Queue<int>();
  final Set<int> _retrySet = <int>{};
  bool _metaPending = true;
  bool _metaIsRetransmission = false;
  int _nextSequentialSeq = 0;
  int _tailPendingCount = 0;
  bool _remainingSequentialAreRetries = false;
  bool _metaAcknowledged = false;
  bool _isCompleted = false;
  bool _integrityRejected = false;
  bool _isResuming = false;
  int _totalPacketsSent = 0;
  int _retransmissionCount = 0;

  bool get metaAcknowledged => _metaAcknowledged;
  bool get isCompleted => _isCompleted;
  bool get integrityRejected => _integrityRejected;
  bool get isResuming => _isResuming;
  int get ackedChunkCount => _ackedBitset.count;
  int get remainingChunkCount => metadata.chunkCount - _ackedBitset.count;
  Set<int> get ackedChunkSequences => Set<int>.unmodifiable(<int>{
    for (int i = 0; i < metadata.chunkCount; i++)
      if (_ackedBitset.contains(i)) i,
  });
  int get ackedBytes => _ackedBitset.verifiedBytes;
  int get pendingPacketCount =>
      _isCompleted
          ? 0
          : (_metaPending ? 1 : 0) + _retryQueue.length + _tailPendingCount;
  bool get isNextPendingMeta => !_isCompleted && _metaPending;
  int? get nextPendingChunkSequence {
    if (_isCompleted || _metaPending) return null;
    if (_retryQueue.isNotEmpty) return _retryQueue.first;
    _advanceCursor();
    return _nextSequentialSeq < metadata.chunkCount ? _nextSequentialSeq : null;
  }
  int get totalPacketsSent => _totalPacketsSent;
  int get retransmissionCount => _retransmissionCount;

  double get progress {
    if (_isCompleted) return 1.0;
    if (metadata.chunkCount == 0) return _metaAcknowledged ? 1.0 : 0.0;
    return _ackedBitset.count / metadata.chunkCount;
  }

  void _advanceCursor() {
    while (_nextSequentialSeq < metadata.chunkCount &&
        (_ackedBitset.contains(_nextSequentialSeq) ||
            _retrySet.contains(_nextSequentialSeq))) {
      _nextSequentialSeq++;
    }
  }

  void _markAcked(int seq) {
    if (seq < 0 || seq >= metadata.chunkCount || _ackedBitset.contains(seq)) {
      return;
    }
    final wasInTail = seq >= _nextSequentialSeq && !_retrySet.contains(seq);
    _ackedBitset.add(seq, metadata.expectedChunkLength(seq));
    if (wasInTail) {
      _tailPendingCount--;
    }
  }

  /// Returns `true` if [sequenceNumber] has been acknowledged (`O(1)` bitset lookup).
  bool isChunkAcked(int sequenceNumber) => _ackedBitset.contains(sequenceNumber);

  void _unmarkAcked(int seq) {
    if (seq < 0 || seq >= metadata.chunkCount || !_ackedBitset.contains(seq)) {
      return;
    }
    _ackedBitset.remove(seq, metadata.expectedChunkLength(seq));
    if (seq >= _nextSequentialSeq && !_retrySet.contains(seq)) {
      _tailPendingCount++;
    }
  }

  void _enqueueRetry(int seq, {bool front = false}) {
    if (_retrySet.add(seq)) {
      if (seq >= _nextSequentialSeq && !_ackedBitset.contains(seq)) {
        _tailPendingCount--;
      }
      if (front) {
        _retryQueue.addFirst(seq);
      } else {
        _retryQueue.addLast(seq);
      }
    } else if (front && _retryQueue.isNotEmpty && _retryQueue.first != seq) {
      _retryQueue.remove(seq);
      _retryQueue.addFirst(seq);
    }
  }

  ({bool isMeta, int? seq})? _dequeueNextItem() {
    if (_isCompleted) return null;
    if (_metaPending) {
      _metaPending = false;
      _totalPacketsSent++;
      if (_metaIsRetransmission) {
        _retransmissionCount++;
      }
      return (isMeta: true, seq: null);
    }
    if (_retryQueue.isNotEmpty) {
      final seq = _retryQueue.removeFirst();
      _retrySet.remove(seq);
      _totalPacketsSent++;
      _retransmissionCount++;
      return (isMeta: false, seq: seq);
    }
    _advanceCursor();
    if (_nextSequentialSeq < metadata.chunkCount) {
      final seq = _nextSequentialSeq++;
      _tailPendingCount--;
      _totalPacketsSent++;
      if (_remainingSequentialAreRetries) {
        _retransmissionCount++;
      }
      return (isMeta: false, seq: seq);
    }
    return null;
  }

  /// Returns the next CRC-32 (and optional AEAD v2) protected wire packet ready
  /// for transmission, or `null` if the send queue is currently empty.
  Uint8List? nextOutgoingWirePacket() {
    final item = _dequeueNextItem();
    if (item == null) return null;
    if (item.isMeta) {
      return FileTransferCodec.encodeMetaWirePacket(
        metadata,
        encryption: encryptionContext,
      );
    }
    final chunk = _chunkSource.readChunkSync(item.seq!);
    return FileTransferCodec.encodeChunkWirePacket(
      chunk,
      encryption: encryptionContext,
    );
  }

  /// Asynchronous variant reading disk-backed chunks via [RandomAccessFile]
  /// on demand without blocking on large-file reads.
  Future<Uint8List?> nextOutgoingWirePacketAsync() async {
    final item = _dequeueNextItem();
    if (item == null) return null;
    if (item.isMeta) {
      return FileTransferCodec.encodeMetaWirePacket(
        metadata,
        encryption: encryptionContext,
      );
    }
    final chunk = await _chunkSource.readChunk(item.seq!);
    return FileTransferCodec.encodeChunkWirePacket(
      chunk,
      encryption: encryptionContext,
    );
  }

  /// Releases any open disk handles cleanly.
  Future<void> close() => _chunkSource.close();

  /// Synchronously releases any open disk handles cleanly.
  void closeSync() => _chunkSource.closeSync();

  /// Drains all currently queued wire packets in send order.
  List<Uint8List> drainOutgoingWirePackets() {
    final out = <Uint8List>[];
    while (true) {
      final pkt = nextOutgoingWirePacket();
      if (pkt == null) break;
      out.add(pkt);
    }
    return out;
  }

  /// Applies a CRC-validated (and optional AEAD) [TransferAck] wire packet.
  void ingestAckWirePacket(List<int> wirePacket) {
    final pdu = FileTransferCodec.decodeTransferWirePacket(
      wirePacket,
      decryption: encryptionContext,
      allowLegacyPlaintext: allowLegacyPlaintext,
    );
    if (pdu is! AckTransferPdu) {
      throw const FileTransferProtocolException(
        'Expected ACK PDU on sender feedback channel.',
      );
    }
    applyAck(pdu.ack);
  }

  /// Updates sender ACK state and schedules selective retransmissions cleanly.
  void applyAck(TransferAck ack) {
    if (ack.fileId != metadata.fileId) {
      throw FileTransferProtocolException(
        'ACK fileId=${ack.fileId} does not match session fileId=${metadata.fileId}.',
      );
    }

    switch (ack.kind) {
      case AckKind.metaMissing:
        _metaAcknowledged = false;
        _enqueueMetaRetransmission();
        return;

      case AckKind.metaAcknowledged:
        _metaAcknowledged = true;
        return;

      case AckKind.completeVerified:
        _metaAcknowledged = true;
        _metaPending = false;
        final start = _ackedBitset.contiguousSequence + 1;
        for (int i = start; i < metadata.chunkCount; i++) {
          _markAcked(i);
        }
        _retryQueue.clear();
        _retrySet.clear();
        _nextSequentialSeq = metadata.chunkCount;
        _tailPendingCount = 0;
        _integrityRejected = false;
        _isCompleted = true;
        return;

      case AckKind.hashMismatchReject:
        _integrityRejected = true;
        _isCompleted = false;
        _ackedBitset.clear();
        _retryQueue.clear();
        _retrySet.clear();
        _nextSequentialSeq = 0;
        _tailPendingCount = metadata.chunkCount;
        _remainingSequentialAreRetries = true;
        _enqueueMetaRetransmission();
        return;

      case AckKind.selectiveAck:
        _metaAcknowledged = true;
        final missingSet = <int>{};
        int maxMissing = TransferProtocolConstants.noContiguousSequence;
        for (final seq in ack.missingSequences) {
          if (seq < 0 || seq >= metadata.chunkCount) {
            throw FileTransferProtocolException(
              'ACK missing sequence $seq out of range 0..${metadata.chunkCount - 1}.',
            );
          }
          missingSet.add(seq);
          if (seq > maxMissing) {
            maxMissing = seq;
          }
        }

        // Advance monotonically across newly confirmed contiguous sequences (`O(1)` amortized).
        final contigStart = _ackedBitset.contiguousSequence + 1;
        final contigEnd = ack.highestContiguousSeq < metadata.chunkCount
            ? ack.highestContiguousSeq
            : metadata.chunkCount - 1;
        for (int i = contigStart; i <= contigEnd; i++) {
          _markAcked(i);
        }

        final highestKnown = maxMissing > contigEnd ? maxMissing : contigEnd;
        final scanStart = _ackedBitset.contiguousSequence + 1;
        for (int i = scanStart; i <= highestKnown && i < metadata.chunkCount; i++) {
          if (!missingSet.contains(i)) {
            _markAcked(i);
          }
        }

        for (final missingSeq in ack.missingSequences) {
          _unmarkAcked(missingSeq);
          _enqueueRetry(missingSeq);
        }
        if (_retryQueue.isNotEmpty) {
          _retryQueue.removeWhere((seq) {
            if (_ackedBitset.contains(seq)) {
              _retrySet.remove(seq);
              return true;
            }
            return false;
          });
        }
        return;

      case AckKind.resumeAck:
        if (ack.resumeProtocolVersion !=
            TransferProtocolConstants.resumeProtocolVersion) {
          throw UnsupportedResumeVersionException(ack.resumeProtocolVersion);
        }
        if (ack.totalChunkCount != metadata.chunkCount) {
          throw FileTransferProtocolException(
            'Incompatible resume chunkCount=${ack.totalChunkCount}; '
            'expected ${metadata.chunkCount}.',
          );
        }
        _metaAcknowledged = true;
        _isResuming = true;
        final missingExplicit = ack.resolveMissingSequences().toSet();
        for (int i = 0; i < metadata.chunkCount; i++) {
          final present = ack.recoveredChunkBitmap != null
              ? ack.hasRecoveredChunk(i)
              : !missingExplicit.contains(i);
          if (present) {
            _markAcked(i);
          } else {
            _unmarkAcked(i);
          }
        }
        if (_retryQueue.isNotEmpty) {
          _retryQueue.removeWhere((seq) {
            if (_ackedBitset.contains(seq)) {
              _retrySet.remove(seq);
              return true;
            }
            return false;
          });
        }
        return;
    }
  }

  /// Explicitly requests retransmission of specific missing chunks (or all
  /// unacknowledged chunks if [sequences] is omitted).
  void scheduleRetransmissions([Iterable<int>? sequences]) {
    if (sequences != null) {
      for (final seq in sequences) {
        if (seq < 0 || seq >= metadata.chunkCount) {
          throw FileTransferProtocolException(
            'Cannot retransmit chunk $seq outside 0..${metadata.chunkCount - 1}.',
          );
        }
        if (!_ackedBitset.contains(seq)) {
          _enqueueRetry(seq);
        }
      }
      return;
    }

    // Requeue un-ACKed chunks already past the sequential cursor, plus mark any
    // remaining tail cursor chunks as retransmissions if cursor resets.
    for (int seq = 0; seq < _nextSequentialSeq; seq++) {
      if (!_ackedBitset.contains(seq)) {
        _enqueueRetry(seq);
      }
    }
    _remainingSequentialAreRetries = true;
  }

  /// Schedules [seq] at the front of the send queue as a retransmission.
  void scheduleChunkRetransmissionFirst(int seq) {
    if (seq < 0 || seq >= metadata.chunkCount) {
      throw FileTransferProtocolException(
        'Cannot retransmit chunk $seq outside 0..${metadata.chunkCount - 1}.',
      );
    }
    _unmarkAcked(seq);
    _enqueueRetry(seq, front: true);
  }

  void _enqueueMetaRetransmission() {
    _metaPending = true;
    _metaIsRetransmission = true;
  }
}

/// Compact LSB-first presence bitset tracking received chunk indices in `O(1)`
/// memory (~`chunkCount / 8` bytes) without retaining chunk payloads in RAM.
class _ChunkPresenceBitset {
  _ChunkPresenceBitset(this.chunkCount)
    : _bitmap = Uint8List((chunkCount + 7) ~/ 8);

  final int chunkCount;
  final Uint8List _bitmap;
  int _count = 0;
  int _verifiedBytes = 0;
  int _highestSeq = -1;
  int _contiguousSeq = -1;

  int get count => _count;
  int get verifiedBytes => _verifiedBytes;
  int get highestSequence => _highestSeq;
  int get contiguousSequence => _contiguousSeq;

  bool contains(int seq) {
    if (seq < 0 || seq >= chunkCount) return false;
    return (_bitmap[seq >> 3] & (1 << (seq & 7))) != 0;
  }

  bool add(int seq, int byteLength) {
    if (seq < 0 || seq >= chunkCount) return false;
    final byteIdx = seq >> 3;
    final mask = 1 << (seq & 7);
    if ((_bitmap[byteIdx] & mask) != 0) {
      return false;
    }
    _bitmap[byteIdx] |= mask;
    _count++;
    _verifiedBytes += byteLength;
    if (seq > _highestSeq) {
      _highestSeq = seq;
    }
    if (seq == _contiguousSeq + 1) {
      while (_contiguousSeq + 1 < chunkCount && contains(_contiguousSeq + 1)) {
        _contiguousSeq++;
      }
    }
    return true;
  }

  void remove(int seq, int byteLength) {
    if (seq < 0 || seq >= chunkCount) return;
    final byteIdx = seq >> 3;
    final mask = 1 << (seq & 7);
    if ((_bitmap[byteIdx] & mask) == 0) {
      return;
    }
    _bitmap[byteIdx] &= ~mask;
    _count--;
    _verifiedBytes -= byteLength;
    if (seq <= _contiguousSeq) {
      _contiguousSeq = seq - 1;
    }
  }

  List<int> collectGapsBefore(int exclusiveEnd, {int maxCount = 64}) {
    final limit = exclusiveEnd < chunkCount ? exclusiveEnd : chunkCount;
    if (_contiguousSeq + 1 >= limit) {
      return const <int>[];
    }
    final gaps = <int>[];
    for (int seq = _contiguousSeq + 1; seq < limit && gaps.length < maxCount; seq++) {
      if (!contains(seq)) {
        gaps.add(seq);
      }
    }
    return gaps;
  }

  Uint8List copyBitmap() => Uint8List.fromList(_bitmap);

  void clear() {
    _bitmap.fillRange(0, _bitmap.length, 0);
    _count = 0;
    _verifiedBytes = 0;
    _highestSeq = -1;
    _contiguousSeq = -1;
  }
}

/// Callback invoked once metadata is known (or resumed) to pick the temporary
/// staging [File] where [RandomAccessFileChunkSink] writes incoming chunks.
typedef StagingFileResolver = File Function(FileTransferMetadata metadata);

/// Callback resolving optional ChaCha20-Poly1305 [StagingEncryptionContext]
/// protecting incomplete `payload.part` chunks at rest.
typedef StagingEncryptionResolver =
    StagingEncryptionContext? Function(FileTransferMetadata metadata);

/// Abstraction storing received chunks either in memory (default legacy
/// compatibility) or directly on disk via [RandomAccessFile].
abstract interface class FileTransferChunkSink {
  bool get isDiskBacked;
  bool get isClosed;
  int get receivedCount;
  int get verifiedBytes;
  int get highestReceivedSequence;
  int get highestContiguousSequence;
  String? get stagingFilePath;

  void initializeForMetadata(FileTransferMetadata metadata);
  bool hasChunk(int sequenceNumber);
  void writeChunk(FileTransferMetadata metadata, FileChunk chunk);
  List<int> collectOutOfOrderGaps({int maxCount = 64});
  Uint8List copyPresentBitmap(int chunkCount);
  Map<int, FileChunk> snapshotInMemoryChunks();

  Future<CompletedFileTransfer?> finalizeAndVerifyAsync(
    FileTransferMetadata metadata, {
    required int duplicatePacketsCount,
    required int corruptedPacketsCount,
  });

  CompletedFileTransfer? finalizeAndVerifySync(
    FileTransferMetadata metadata, {
    required int duplicatePacketsCount,
    required int corruptedPacketsCount,
  });

  Future<void> flushAndClose();
  void flushAndCloseSync();
  Future<void> discard();
  void discardSync();
}

class _InMemoryChunkSink implements FileTransferChunkSink {
  final Map<int, FileChunk> _chunks = <int, FileChunk>{};
  int _verifiedBytes = 0;
  int _highestSeq = -1;
  int _contiguousSeq = -1;
  int _chunkCount = 0;
  bool _closed = false;

  @override
  bool get isDiskBacked => false;

  @override
  bool get isClosed => _closed;

  @override
  int get receivedCount => _chunks.length;

  @override
  int get verifiedBytes => _verifiedBytes;

  @override
  int get highestReceivedSequence => _highestSeq;

  @override
  int get highestContiguousSequence => _contiguousSeq;

  @override
  String? get stagingFilePath => null;

  @override
  void initializeForMetadata(FileTransferMetadata metadata) {
    _chunkCount = metadata.chunkCount;
  }

  @override
  bool hasChunk(int sequenceNumber) => _chunks.containsKey(sequenceNumber);

  @override
  void writeChunk(FileTransferMetadata metadata, FileChunk chunk) {
    _chunkCount = metadata.chunkCount;
    if (_chunks.containsKey(chunk.sequenceNumber)) return;
    _chunks[chunk.sequenceNumber] = chunk;
    _verifiedBytes += chunk.data.length;
    if (chunk.sequenceNumber > _highestSeq) {
      _highestSeq = chunk.sequenceNumber;
    }
    if (chunk.sequenceNumber == _contiguousSeq + 1) {
      while (_contiguousSeq + 1 < _chunkCount &&
          _chunks.containsKey(_contiguousSeq + 1)) {
        _contiguousSeq++;
      }
    }
  }

  @override
  List<int> collectOutOfOrderGaps({int maxCount = 64}) {
    if (_contiguousSeq + 1 >= _highestSeq) return const <int>[];
    final gaps = <int>[];
    for (int seq = _contiguousSeq + 1;
        seq < _highestSeq && gaps.length < maxCount;
        seq++) {
      if (!_chunks.containsKey(seq)) {
        gaps.add(seq);
      }
    }
    return gaps;
  }

  @override
  Uint8List copyPresentBitmap(int chunkCount) =>
      TransferAck.buildChunkBitmap(chunkCount, _chunks.keys);

  @override
  Map<int, FileChunk> snapshotInMemoryChunks() =>
      Map<int, FileChunk>.unmodifiable(_chunks);

  @override
  CompletedFileTransfer? finalizeAndVerifySync(
    FileTransferMetadata metadata, {
    required int duplicatePacketsCount,
    required int corruptedPacketsCount,
  }) {
    final reassembled = Uint8List(metadata.totalSize);
    int offset = 0;
    for (int seq = 0; seq < metadata.chunkCount; seq++) {
      final chunk = _chunks[seq]!;
      reassembled.setAll(offset, chunk.data);
      offset += chunk.data.length;
    }
    if (offset != metadata.totalSize) {
      throw FileTransferProtocolException(
        'Reassembled size $offset does not match expected ${metadata.totalSize}.',
      );
    }
    final actualDigest = computeSha256(reassembled);
    if (!digestsEqual(actualDigest, metadata.sha256Digest)) {
      _chunks.clear();
      _verifiedBytes = 0;
      _highestSeq = -1;
      _contiguousSeq = -1;
      return null;
    }
    return CompletedFileTransfer(
      metadata: metadata,
      bytes: reassembled,
      sha256Digest: actualDigest,
      verifiedSha256: true,
      duplicatePacketsCount: duplicatePacketsCount,
      corruptedPacketsCount: corruptedPacketsCount,
    );
  }

  @override
  Future<CompletedFileTransfer?> finalizeAndVerifyAsync(
    FileTransferMetadata metadata, {
    required int duplicatePacketsCount,
    required int corruptedPacketsCount,
  }) async => finalizeAndVerifySync(
    metadata,
    duplicatePacketsCount: duplicatePacketsCount,
    corruptedPacketsCount: corruptedPacketsCount,
  );

  @override
  Future<void> flushAndClose() async => _closed = true;

  @override
  void flushAndCloseSync() => _closed = true;

  @override
  Future<void> discard() async => discardSync();

  @override
  void discardSync() {
    _chunks.clear();
    _verifiedBytes = 0;
    _highestSeq = -1;
    _contiguousSeq = -1;
    _closed = true;
  }
}

/// Disk-backed chunk collector that streams incoming chunks directly into a
/// staging file via [RandomAccessFile] at `sequenceNumber * chunkSize` offsets.
class RandomAccessFileChunkSink implements FileTransferChunkSink {
  RandomAccessFileChunkSink({
    required this._stagingFileResolver,
    StagingEncryptionResolver? stagingEncryptionResolver,
  }) {
    _stagingEncryptionResolver = stagingEncryptionResolver;
  }

  final StagingFileResolver _stagingFileResolver;
  StagingEncryptionResolver? _stagingEncryptionResolver;

  FileTransferMetadata? _metadata;
  File? _stagingFile;
  RandomAccessFile? _raf;
  StagingWriterLock? _writerLock;
  _ChunkPresenceBitset? _presence;
  StagingEncryptionContext? _stagingCrypto;
  bool _closed = false;

  void attachStagingEncryption(StagingEncryptionContext context) {
    _stagingCrypto = context;
  }

  void attachStagingEncryptionResolver(StagingEncryptionResolver resolver) {
    _stagingEncryptionResolver = resolver;
  }

  @override
  bool get isDiskBacked => true;

  @override
  bool get isClosed => _closed;

  @override
  int get receivedCount => _presence?.count ?? 0;

  @override
  int get verifiedBytes => _presence?.verifiedBytes ?? 0;

  @override
  int get highestReceivedSequence => _presence?.highestSequence ?? -1;

  @override
  int get highestContiguousSequence => _presence?.contiguousSequence ?? -1;

  @override
  String? get stagingFilePath => _stagingFile?.path;

  File? get stagingFile => _stagingFile;

  @override
  void initializeForMetadata(FileTransferMetadata metadata) {
    if (_metadata != null && _raf != null) {
      return;
    }
    _closed = false;
    _metadata = metadata;
    _presence ??= _ChunkPresenceBitset(metadata.chunkCount);
    _stagingCrypto ??= _stagingEncryptionResolver?.call(metadata);
    final file = _stagingFileResolver(metadata);
    final parent = file.parent;
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }
    _writerLock ??= StagingWriterLock.acquire(file.path, owner: this);
    _stagingFile = file;
    // Open with FileMode.write (never FileMode.append) so random-access
    // setPositionSync(offset) works deterministically on Windows and Android.
    _raf = file.openSync(mode: FileMode.write);
  }

  /// Ensures an active write handle exists (for resuming writes after a
  /// previous handle was closed) without truncating already seeded bytes.
  void _ensureOpenForMetadata(FileTransferMetadata metadata) {
    if (_raf == null) {
      initializeForMetadata(metadata);
    }
  }

  @override
  bool hasChunk(int sequenceNumber) =>
      _presence?.contains(sequenceNumber) ?? false;

  @override
  void writeChunk(FileTransferMetadata metadata, FileChunk chunk) {
    if (_closed && _raf == null) {
      throw const FileTransferProtocolException(
        'Cannot write chunk to closed disk staging sink.',
      );
    }
    _ensureOpenForMetadata(metadata);
    final seq = chunk.sequenceNumber;
    final presence = _presence!;
    if (presence.contains(seq)) {
      return;
    }
    final crypto = _stagingCrypto;
    final raf = _raf!;
    if (crypto != null) {
      final sealed = crypto.sealChunkSlot(seq, chunk.data);
      try {
        raf.setPositionSync(crypto.offsetForChunk(seq));
        raf.writeFromSync(sealed);
      } finally {
        ChirpCryptoUtils.zeroBytes(sealed);
      }
    } else {
      final offset = seq * metadata.chunkSize;
      raf.setPositionSync(offset);
      raf.writeFromSync(chunk.data);
    }
    presence.add(seq, chunk.data.length);
  }

  @override
  List<int> collectOutOfOrderGaps({int maxCount = 64}) {
    final presence = _presence;
    if (presence == null) return const <int>[];
    return presence.collectGapsBefore(
      presence.highestSequence,
      maxCount: maxCount,
    );
  }

  @override
  Uint8List copyPresentBitmap(int chunkCount) {
    final presence = _presence;
    if (presence == null) {
      return Uint8List((chunkCount + 7) ~/ 8);
    }
    return presence.copyBitmap();
  }

  @override
  Map<int, FileChunk> snapshotInMemoryChunks() => const <int, FileChunk>{};

  int _expectedEncryptedMinFileSize(FileTransferMetadata metadata) {
    if (metadata.chunkCount == 0 || metadata.totalSize == 0) {
      return 0;
    }
    final lastSeq = metadata.chunkCount - 1;
    final lastLen = metadata.expectedChunkLength(lastSeq);
    return lastSeq * StagingEncryptionContext.slotStride(metadata.chunkSize) +
        StagingEncryptionContext.slotHeaderBytes +
        lastLen +
        StagingEncryptionContext.tagBytes;
  }

  void _prepareForFinalHashSync(FileTransferMetadata metadata) {
    final raf = _raf;
    if (raf != null) {
      raf.flushSync();
      raf.closeSync();
      _raf = null;
    }
    _closed = true;

    final file = _stagingFile;
    if (file == null || !file.existsSync()) {
      throw const FileTransferProtocolException(
        'Disk staging file is missing before verification.',
      );
    }
    final actualSize = file.lengthSync();
    final crypto = _stagingCrypto;
    if (crypto != null) {
      final minEnc = _expectedEncryptedMinFileSize(metadata);
      if (actualSize < minEnc) {
        throw FileTransferProtocolException(
          'Encrypted staging file size $actualSize is smaller than required $minEnc bytes.',
        );
      }
    } else if (actualSize != metadata.totalSize) {
      throw FileTransferProtocolException(
        'Staged file size $actualSize does not match expected ${metadata.totalSize}.',
      );
    }
  }

  Future<void> _prepareForFinalHashAsync(FileTransferMetadata metadata) async {
    final raf = _raf;
    if (raf != null) {
      await raf.flush();
      await raf.close();
      _raf = null;
    }
    _closed = true;

    final file = _stagingFile;
    if (file == null || !await file.exists()) {
      throw const FileTransferProtocolException(
        'Disk staging file is missing before verification.',
      );
    }
    final actualSize = await file.length();
    final crypto = _stagingCrypto;
    if (crypto != null) {
      final minEnc = _expectedEncryptedMinFileSize(metadata);
      if (actualSize < minEnc) {
        throw FileTransferProtocolException(
          'Encrypted staging file size $actualSize is smaller than required $minEnc bytes.',
        );
      }
    } else if (actualSize != metadata.totalSize) {
      throw FileTransferProtocolException(
        'Staged file size $actualSize does not match expected ${metadata.totalSize}.',
      );
    }
  }

  CompletedFileTransfer? _buildResultOrClearOnMismatch({
    required FileTransferMetadata metadata,
    required File file,
    required Uint8List actualDigest,
    required int duplicatePacketsCount,
    required int corruptedPacketsCount,
  }) {
    if (!digestsEqual(actualDigest, metadata.sha256Digest)) {
      _presence?.clear();
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
      return null;
    }
    return CompletedFileTransfer.disk(
      metadata: metadata,
      stagingFilePath: file.path,
      sha256Digest: actualDigest,
      verifiedSha256: true,
      duplicatePacketsCount: duplicatePacketsCount,
      corruptedPacketsCount: corruptedPacketsCount,
    );
  }

  File _verifiedPlaintextTarget(File stagingFile) => File(
    '${stagingFile.parent.path}${Platform.pathSeparator}payload.verified.tmp',
  );

  CompletedFileTransfer? _decryptAndVerifySync(
    FileTransferMetadata metadata,
    File encryptedFile,
    StagingEncryptionContext crypto, {
    required int duplicatePacketsCount,
    required int corruptedPacketsCount,
  }) {
    final verifiedFile = _verifiedPlaintextTarget(encryptedFile);
    RandomAccessFile? encRaf;
    RandomAccessFile? outRaf;
    final hasher = IncrementalSha256();
    try {
      encRaf = encryptedFile.openSync(mode: FileMode.read);
      final encLen = encRaf.lengthSync();
      outRaf = verifiedFile.openSync(mode: FileMode.write);
      for (int seq = 0; seq < metadata.chunkCount; seq++) {
        final expectedLen = metadata.expectedChunkLength(seq);
        final slotOffset = crypto.offsetForChunk(seq);
        final needed =
            StagingEncryptionContext.slotHeaderBytes +
            expectedLen +
            StagingEncryptionContext.tagBytes;
        if (slotOffset + needed > encLen) {
          throw AuthenticationFailedException(
            'Truncated encrypted slot $seq in payload.part.',
          );
        }
        encRaf.setPositionSync(slotOffset);
        final slotBytes = encRaf.readSync(needed);
        final plain = crypto.openChunkSlot(seq, slotBytes);
        if (plain == null) {
          throw AuthenticationFailedException(
            'Missing sealed payload slot $seq during final verification.',
          );
        }
        try {
          hasher.add(plain);
          outRaf.writeFromSync(plain);
        } finally {
          ChirpCryptoUtils.zeroBytes(plain);
        }
      }
      outRaf.flushSync();
      outRaf.closeSync();
      outRaf = null;
      encRaf.closeSync();
      encRaf = null;

      final digest = hasher.digest();
      if (!digestsEqual(digest, metadata.sha256Digest)) {
        _presence?.clear();
        try {
          if (verifiedFile.existsSync()) verifiedFile.deleteSync();
        } catch (_) {}
        try {
          if (encryptedFile.existsSync()) encryptedFile.deleteSync();
        } catch (_) {}
        return null;
      }

      try {
        if (encryptedFile.existsSync()) encryptedFile.deleteSync();
      } catch (_) {}

      return CompletedFileTransfer.disk(
        metadata: metadata,
        stagingFilePath: verifiedFile.path,
        sha256Digest: digest,
        verifiedSha256: true,
        duplicatePacketsCount: duplicatePacketsCount,
        corruptedPacketsCount: corruptedPacketsCount,
      );
    } on ChirpSecurityException {
      _presence?.clear();
      try {
        outRaf?.closeSync();
      } catch (_) {}
      try {
        encRaf?.closeSync();
      } catch (_) {}
      try {
        if (verifiedFile.existsSync()) verifiedFile.deleteSync();
      } catch (_) {}
      try {
        if (encryptedFile.existsSync()) encryptedFile.deleteSync();
      } catch (_) {}
      rethrow;
    } finally {
      try {
        outRaf?.closeSync();
      } catch (_) {}
      try {
        encRaf?.closeSync();
      } catch (_) {}
      crypto.wipeSecrets();
      _stagingCrypto = null;
      _releaseWriterLock();
    }
  }

  Future<CompletedFileTransfer?> _decryptAndVerifyAsync(
    FileTransferMetadata metadata,
    File encryptedFile,
    StagingEncryptionContext crypto, {
    required int duplicatePacketsCount,
    required int corruptedPacketsCount,
  }) async {
    final verifiedFile = _verifiedPlaintextTarget(encryptedFile);
    RandomAccessFile? encRaf;
    RandomAccessFile? outRaf;
    final hasher = IncrementalSha256();
    try {
      encRaf = await encryptedFile.open(mode: FileMode.read);
      final encLen = await encRaf.length();
      outRaf = await verifiedFile.open(mode: FileMode.write);
      for (int seq = 0; seq < metadata.chunkCount; seq++) {
        final expectedLen = metadata.expectedChunkLength(seq);
        final slotOffset = crypto.offsetForChunk(seq);
        final needed =
            StagingEncryptionContext.slotHeaderBytes +
            expectedLen +
            StagingEncryptionContext.tagBytes;
        if (slotOffset + needed > encLen) {
          throw AuthenticationFailedException(
            'Truncated encrypted slot $seq in payload.part.',
          );
        }
        await encRaf.setPosition(slotOffset);
        final slotBytes = await encRaf.read(needed);
        final plain = crypto.openChunkSlot(seq, slotBytes);
        if (plain == null) {
          throw AuthenticationFailedException(
            'Missing sealed payload slot $seq during final verification.',
          );
        }
        try {
          hasher.add(plain);
          await outRaf.writeFrom(plain);
        } finally {
          ChirpCryptoUtils.zeroBytes(plain);
        }
        if ((seq & 0x3F) == 0x3F) {
          await Future<void>.delayed(Duration.zero);
        }
      }
      await outRaf.flush();
      await outRaf.close();
      outRaf = null;
      await encRaf.close();
      encRaf = null;

      final digest = hasher.digest();
      if (!digestsEqual(digest, metadata.sha256Digest)) {
        _presence?.clear();
        try {
          if (await verifiedFile.exists()) await verifiedFile.delete();
        } catch (_) {}
        try {
          if (await encryptedFile.exists()) await encryptedFile.delete();
        } catch (_) {}
        return null;
      }

      try {
        if (await encryptedFile.exists()) await encryptedFile.delete();
      } catch (_) {}

      return CompletedFileTransfer.disk(
        metadata: metadata,
        stagingFilePath: verifiedFile.path,
        sha256Digest: digest,
        verifiedSha256: true,
        duplicatePacketsCount: duplicatePacketsCount,
        corruptedPacketsCount: corruptedPacketsCount,
      );
    } on ChirpSecurityException {
      _presence?.clear();
      try {
        await outRaf?.close();
      } catch (_) {}
      try {
        await encRaf?.close();
      } catch (_) {}
      try {
        if (await verifiedFile.exists()) await verifiedFile.delete();
      } catch (_) {}
      try {
        if (await encryptedFile.exists()) await encryptedFile.delete();
      } catch (_) {}
      rethrow;
    } finally {
      try {
        await outRaf?.close();
      } catch (_) {}
      try {
        await encRaf?.close();
      } catch (_) {}
      crypto.wipeSecrets();
      _stagingCrypto = null;
      _releaseWriterLock();
    }
  }

  void _releaseWriterLock() {
    _writerLock?.release();
    _writerLock = null;
  }

  @override
  CompletedFileTransfer? finalizeAndVerifySync(
    FileTransferMetadata metadata, {
    required int duplicatePacketsCount,
    required int corruptedPacketsCount,
  }) {
    try {
      _prepareForFinalHashSync(metadata);
      final file = _stagingFile!;
      final crypto = _stagingCrypto;
      if (crypto != null) {
        return _decryptAndVerifySync(
          metadata,
          file,
          crypto,
          duplicatePacketsCount: duplicatePacketsCount,
          corruptedPacketsCount: corruptedPacketsCount,
        );
      }
      final result = computeFileSha256StreamingSync(file);
      return _buildResultOrClearOnMismatch(
        metadata: metadata,
        file: file,
        actualDigest: result.digest,
        duplicatePacketsCount: duplicatePacketsCount,
        corruptedPacketsCount: corruptedPacketsCount,
      );
    } finally {
      _releaseWriterLock();
    }
  }

  @override
  Future<CompletedFileTransfer?> finalizeAndVerifyAsync(
    FileTransferMetadata metadata, {
    required int duplicatePacketsCount,
    required int corruptedPacketsCount,
  }) async {
    try {
      await _prepareForFinalHashAsync(metadata);
      final file = _stagingFile!;
      final crypto = _stagingCrypto;
      if (crypto != null) {
        return await _decryptAndVerifyAsync(
          metadata,
          file,
          crypto,
          duplicatePacketsCount: duplicatePacketsCount,
          corruptedPacketsCount: corruptedPacketsCount,
        );
      }
      final result = await computeFileSha256Streaming(file);
      return _buildResultOrClearOnMismatch(
        metadata: metadata,
        file: file,
        actualDigest: result.digest,
        duplicatePacketsCount: duplicatePacketsCount,
        corruptedPacketsCount: corruptedPacketsCount,
      );
    } finally {
      _releaseWriterLock();
    }
  }

  @override
  Future<void> flushAndClose() async {
    _closed = true;
    final raf = _raf;
    _raf = null;
    if (raf != null) {
      try {
        await raf.flush();
      } catch (_) {}
      try {
        await raf.close();
      } catch (_) {}
    }
    _releaseWriterLock();
  }

  @override
  void flushAndCloseSync() {
    _closed = true;
    final raf = _raf;
    _raf = null;
    if (raf != null) {
      try {
        raf.flushSync();
      } catch (_) {}
      try {
        raf.closeSync();
      } catch (_) {}
    }
    _releaseWriterLock();
  }

  @override
  Future<void> discard() async {
    await flushAndClose();
    _presence?.clear();
    _stagingCrypto?.wipeSecrets();
    _stagingCrypto = null;
    final file = _stagingFile;
    if (file != null) {
      try {
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
      try {
        final verified = _verifiedPlaintextTarget(file);
        if (await verified.exists()) {
          await verified.delete();
        }
      } catch (_) {}
    }
  }

  @override
  void discardSync() {
    flushAndCloseSync();
    _presence?.clear();
    _stagingCrypto?.wipeSecrets();
    _stagingCrypto = null;
    final file = _stagingFile;
    if (file != null) {
      try {
        if (file.existsSync()) {
          file.deleteSync();
        }
      } catch (_) {}
      try {
        final verified = _verifiedPlaintextTarget(file);
        if (verified.existsSync()) {
          verified.deleteSync();
        }
      } catch (_) {}
    }
  }
}

/// Stateful receiver-side file transfer collector supporting out-of-order packets,
/// duplicate detection, corrupted packet rejection, selective ACK generation,
/// ordered reassembly (in-memory or disk-backed via [RandomAccessFile]), and
/// mandatory full-file SHA-256 verification.
class FileTransferReceiverSession {
  FileTransferReceiverSession({
    this.expectedFileId,
    TransferEncryptionContext? encryptionContext,
    this.peerSession,
    bool? allowLegacyPlaintext,
  }) : _sink = _InMemoryChunkSink(),
       _autoFinalizeOnLastChunk = true,
       _onEarlyChunkPromoted = null,
       _activeEncryptionContext = encryptionContext,
       allowLegacyPlaintext =
           allowLegacyPlaintext ?? (encryptionContext == null && peerSession == null);

  /// Creates a memory-bounded disk-backed receiver session writing chunks directly
  /// into a temporary staging file resolved by [stagingFileResolver] (or into
  /// [stagingDirectory]) via [RandomAccessFile].
  FileTransferReceiverSession.diskBacked({
    int? expectedFileId,
    StagingFileResolver? stagingFileResolver,
    Directory? stagingDirectory,
    bool autoFinalizeOnLastChunk = true,
    void Function(FileTransferMetadata meta, FileChunk chunk)?
    onEarlyChunkPromoted,
    TransferEncryptionContext? encryptionContext,
    PeerSecuritySession? peerSession,
    bool? allowLegacyPlaintext,
    StagingEncryptionResolver? stagingEncryptionResolver,
  }) : this._diskBackedInternal(
         expectedFileId: expectedFileId,
         stagingFileResolver:
             stagingFileResolver ??
             (stagingDirectory != null
                 ? ((meta) => File(
                     '${stagingDirectory.path}${Platform.pathSeparator}'
                     'stage_${meta.fileId}_${meta.sha256Hex.substring(0, 12)}.part',
                   ))
                 : throw ArgumentError(
                     'Provide either stagingFileResolver or stagingDirectory.',
                   )),
         autoFinalizeOnLastChunk: autoFinalizeOnLastChunk,
         onEarlyChunkPromoted: onEarlyChunkPromoted,
         encryptionContext: encryptionContext,
         peerSession: peerSession,
         allowLegacyPlaintext:
             allowLegacyPlaintext ?? (encryptionContext == null && peerSession == null),
         stagingEncryptionResolver: stagingEncryptionResolver,
       );

  FileTransferReceiverSession._diskBackedInternal({
    this.expectedFileId,
    required StagingFileResolver stagingFileResolver,
    required this._autoFinalizeOnLastChunk,
    required this._onEarlyChunkPromoted,
    TransferEncryptionContext? encryptionContext,
    this.peerSession,
    required this.allowLegacyPlaintext,
    StagingEncryptionResolver? stagingEncryptionResolver,
  }) : _sink = RandomAccessFileChunkSink(
         stagingFileResolver: stagingFileResolver,
         stagingEncryptionResolver: stagingEncryptionResolver,
       ),
       _activeEncryptionContext = encryptionContext;

  /// Optional locked file identifier; if omitted, locked by the first valid META
  /// packet (or inferred once META validates early chunks).
  final int? expectedFileId;
  final FileTransferChunkSink _sink;
  final bool _autoFinalizeOnLastChunk;
  final void Function(FileTransferMetadata meta, FileChunk chunk)?
  _onEarlyChunkPromoted;
  final PeerSecuritySession? peerSession;
  final bool allowLegacyPlaintext;
  TransferEncryptionContext? _activeEncryptionContext;

  bool get isEncrypted => _activeEncryptionContext != null || peerSession != null;
  TransferEncryptionContext? get activeEncryptionContext =>
      _activeEncryptionContext;

  void attachEncryptionContext(TransferEncryptionContext context) {
    _activeEncryptionContext = context;
  }

  /// Attaches an explicit [StagingEncryptionContext] to a disk-backed sink
  /// before metadata/chunks write to disk.
  void attachStagingEncryption(StagingEncryptionContext context) {
    final sink = _sink;
    if (sink is RandomAccessFileChunkSink) {
      sink.attachStagingEncryption(context);
    }
  }

  FileTransferMetadata? _metadata;
  final Map<int, Map<int, FileChunk>> _earlyChunksByFileId =
      <int, Map<int, FileChunk>>{};

  int _duplicatePacketsCount = 0;
  int _corruptedPacketsCount = 0;
  bool _hashVerificationFailed = false;
  bool _isResumedSession = false;
  CompletedFileTransfer? _completedTransfer;

  bool get isDiskBacked => _sink.isDiskBacked;
  String? get stagingFilePath => _sink.stagingFilePath;
  FileTransferMetadata? get metadata => _metadata;
  int get receivedChunkCount => _sink.receivedCount;
  int? get expectedChunkCount => _metadata?.chunkCount;
  int? get remainingChunkCount =>
      _metadata == null ? null : _metadata!.chunkCount - _sink.receivedCount;
  bool get hasAllChunks =>
      _metadata != null && _sink.receivedCount >= _metadata!.chunkCount;
  bool get isResumedSession => _isResumedSession;
  Map<int, FileChunk> get verifiedChunksSnapshot =>
      _sink.snapshotInMemoryChunks();
  int get verifiedBytes => _sink.verifiedBytes;
  int get duplicatePacketsCount => _duplicatePacketsCount;
  int get corruptedPacketsCount => _corruptedPacketsCount;
  bool get isCompleteAndVerified => _completedTransfer != null;
  bool get hashVerificationFailed => _hashVerificationFailed;
  CompletedFileTransfer? get completedTransfer => _completedTransfer;

  /// Flushes and closes any underlying staging [RandomAccessFile] handle while
  /// preserving staged bytes on disk (used when pausing/stopping for resume).
  Future<void> flushAndCloseHandle() => _sink.flushAndClose();

  /// Synchronously flushes and closes any underlying staging file handle.
  void flushAndCloseHandleSync() => _sink.flushAndCloseSync();

  /// Closes handles and deletes any non-finalized temporary staging file.
  Future<void> discardStaging() => _sink.discard();

  /// Synchronously closes handles and deletes any non-finalized temporary file.
  void discardStagingSync() => _sink.discardSync();

  /// Initializes metadata for checkpoint restoration before streaming individual
  /// already-verified chunks via [restoreCheckpointChunk].
  void beginCheckpointRestore({
    required FileTransferMetadata metadata,
    required bool markAsResumed,
  }) {
    final existing = _metadata;
    if (existing != null && existing != metadata) {
      throw const FileTransferProtocolException(
        'Cannot restore incompatible metadata into active receiver session.',
      );
    }
    _metadata = metadata;
    _sink.initializeForMetadata(metadata);
    if (markAsResumed) {
      _isResumedSession = true;
    }
  }

  /// Restores a single pre-verified checkpoint chunk (without needing a
  /// full-file map in RAM).
  void restoreCheckpointChunk(int sequenceNumber, Uint8List bytes) {
    final meta = _metadata;
    if (meta == null) {
      throw const FileTransferProtocolException(
        'Cannot restore chunk before metadata is initialized.',
      );
    }
    if (sequenceNumber < 0 || sequenceNumber >= meta.chunkCount) {
      throw FileTransferProtocolException(
        'Recovered chunk sequence $sequenceNumber out of bounds 0..${meta.chunkCount - 1}.',
      );
    }
    final expectedLen = meta.expectedChunkLength(sequenceNumber);
    if (bytes.length != expectedLen) {
      throw FileTransferProtocolException(
        'Recovered chunk $sequenceNumber length ${bytes.length} != expected $expectedLen.',
      );
    }
    if (!_sink.hasChunk(sequenceNumber)) {
      _sink.writeChunk(
        meta,
        FileChunk(
          fileId: meta.fileId,
          sequenceNumber: sequenceNumber,
          data: bytes,
        ),
      );
    }
  }

  /// Promotes any compatible early chunks received before META and evaluates
  /// completion after checkpoint restore.
  PacketIngestResult finishCheckpointRestore({bool finalizeNow = true}) {
    final meta = _metadata;
    if (meta == null) {
      throw const FileTransferProtocolException(
        'Cannot finish checkpoint restore without metadata.',
      );
    }
    _promoteEarlyChunks(meta);
    if (!finalizeNow) {
      return PacketIngestResult(
        status: PacketIngestStatus.accepted,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
        completedTransfer: _completedTransfer,
      );
    }
    return _maybeFinalize(status: PacketIngestStatus.accepted);
  }

  /// Restores persisted metadata and pre-verified chunks for resume without
  /// overwriting any existing compatible chunks.
  PacketIngestResult restoreCheckpoint({
    required FileTransferMetadata metadata,
    required Map<int, Uint8List> verifiedChunks,
  }) {
    beginCheckpointRestore(
      metadata: metadata,
      markAsResumed: verifiedChunks.isNotEmpty,
    );

    final sortedSeqs = verifiedChunks.keys.toList()..sort();
    for (final seq in sortedSeqs) {
      restoreCheckpointChunk(seq, verifiedChunks[seq]!);
    }
    return finishCheckpointRestore();
  }

  /// Ascending list of missing chunk sequence indices (`0..chunkCount-1`),
  /// or empty if metadata has not arrived yet or all chunks are present.
  List<int> get missingChunkSequences {
    final meta = _metadata;
    if (meta == null) return const <int>[];
    final missing = <int>[];
    for (int seq = 0; seq < meta.chunkCount; seq++) {
      if (!_sink.hasChunk(seq)) {
        missing.add(seq);
      }
    }
    return missing;
  }

  /// Highest contiguous sequence index `0..N-1` received so far, or `-1`.
  int get highestContiguousSequence {
    final meta = _metadata;
    if (meta == null || meta.chunkCount == 0) {
      return TransferProtocolConstants.noContiguousSequence;
    }
    return _sink.highestContiguousSequence;
  }

  /// Ingests one raw CRC-32 (and optional AEAD v2) wire packet.
  PacketIngestResult ingestWirePacket(List<int> wirePacket) {
    final TransferPdu pdu;
    try {
      TransferEncryptionContext? resolved = _activeEncryptionContext;
      if (peerSession != null && wirePacket.length > 16) {
        final innerFirstByte = wirePacket[12];
        if (innerFirstByte == TransferProtocolConstants.pduTypeEncryptedEnvelope) {
          resolved = peerSession!.resolveIncomingTransferContext(
            wirePacket,
            requireEncrypted: !allowLegacyPlaintext,
          );
        }
      }
      pdu = FileTransferCodec.decodeTransferWirePacket(
        wirePacket,
        decryption: resolved,
        allowLegacyPlaintext: allowLegacyPlaintext,
      );
      if (resolved != null && pdu.isEncrypted) {
        _activeEncryptionContext = resolved;
      }
    } catch (e) {
      _corruptedPacketsCount++;
      return PacketIngestResult(
        status: PacketIngestStatus.corrupted,
        receivedChunks: _sink.receivedCount,
        expectedChunks: _metadata?.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
        diagnosticMessage: e.toString(),
      );
    }

    return ingestValidatedPdu(pdu);
  }

  /// Processes an already-decoded and CRC-validated [TransferPdu].
  PacketIngestResult ingestValidatedPdu(TransferPdu pdu) {
    if (pdu is MetaTransferPdu) {
      return _ingestMeta(pdu.metadata);
    }
    if (pdu is ChunkTransferPdu) {
      return _ingestChunk(pdu.chunk);
    }
    return PacketIngestResult(
      status: PacketIngestStatus.unexpectedPdu,
      receivedChunks: _sink.receivedCount,
      expectedChunks: _metadata?.chunkCount,
      isCompleteAndVerified: _completedTransfer != null,
      hasIntegrityError: _hashVerificationFailed,
      diagnosticMessage: 'Receiver session cannot ingest ${pdu.runtimeType}.',
    );
  }

  /// Synchronously runs 64 KiB incremental disk SHA-256 verification once
  /// all chunks have been written to disk (fast & FakeAsync-safe for <= 1 MiB).
  PacketIngestResult finalizeDiskTransferSync() {
    final meta = _metadata;
    if (meta == null || !hasAllChunks) {
      return PacketIngestResult(
        status: PacketIngestStatus.accepted,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta?.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
      );
    }
    if (_completedTransfer != null) {
      return PacketIngestResult(
        status: PacketIngestStatus.accepted,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: true,
        hasIntegrityError: false,
        completedTransfer: _completedTransfer,
      );
    }

    try {
      final completed = _sink.finalizeAndVerifySync(
        meta,
        duplicatePacketsCount: _duplicatePacketsCount,
        corruptedPacketsCount: _corruptedPacketsCount,
      );
      if (completed == null) {
        return _buildIntegrityFailedResult(meta);
      }
      _hashVerificationFailed = false;
      _completedTransfer = completed;
      return PacketIngestResult(
        status: PacketIngestStatus.accepted,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: true,
        hasIntegrityError: false,
        completedTransfer: completed,
      );
    } catch (e) {
      _hashVerificationFailed = true;
      _sink.discardSync();
      return PacketIngestResult(
        status: PacketIngestStatus.integrityFailed,
        receivedChunks: 0,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: false,
        hasIntegrityError: true,
        diagnosticMessage: e.toString(),
      );
    }
  }

  /// Runs asynchronous incremental disk SHA-256 verification once all chunks
  /// have been written to disk (used by [AcousticReceiveController] for > 1 MiB).
  Future<PacketIngestResult> finalizeDiskTransferAsync() async {
    final meta = _metadata;
    if (meta == null || !hasAllChunks) {
      return PacketIngestResult(
        status: PacketIngestStatus.accepted,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta?.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
      );
    }
    if (_completedTransfer != null) {
      return PacketIngestResult(
        status: PacketIngestStatus.accepted,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: true,
        hasIntegrityError: false,
        completedTransfer: _completedTransfer,
      );
    }

    try {
      final completed = await _sink.finalizeAndVerifyAsync(
        meta,
        duplicatePacketsCount: _duplicatePacketsCount,
        corruptedPacketsCount: _corruptedPacketsCount,
      );
      if (completed == null) {
        return _buildIntegrityFailedResult(meta);
      }
      _hashVerificationFailed = false;
      _completedTransfer = completed;
      return PacketIngestResult(
        status: PacketIngestStatus.accepted,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: true,
        hasIntegrityError: false,
        completedTransfer: completed,
      );
    } catch (e) {
      _hashVerificationFailed = true;
      await _sink.discard();
      return PacketIngestResult(
        status: PacketIngestStatus.integrityFailed,
        receivedChunks: 0,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: false,
        hasIntegrityError: true,
        diagnosticMessage: e.toString(),
      );
    }
  }

  /// Builds the current selective [TransferAck] reflecting receiver state.
  TransferAck buildAck() {
    final meta = _metadata;
    if (meta == null) {
      return TransferAck(
        fileId: expectedFileId ?? 0,
        kind: AckKind.metaMissing,
        highestContiguousSeq: TransferProtocolConstants.noContiguousSequence,
        missingSequences: const <int>[],
      );
    }
    if (_completedTransfer != null) {
      return TransferAck(
        fileId: meta.fileId,
        kind: AckKind.completeVerified,
        highestContiguousSeq: meta.chunkCount - 1,
        missingSequences: const <int>[],
      );
    }
    if (_hashVerificationFailed) {
      return TransferAck(
        fileId: meta.fileId,
        kind: AckKind.hashMismatchReject,
        highestContiguousSeq: TransferProtocolConstants.noContiguousSequence,
        missingSequences: meta.chunkCount <= 65535
            ? List<int>.generate(meta.chunkCount, (i) => i)
            : const <int>[],
      );
    }
    if (_isResumedSession && _sink.receivedCount > 0) {
      return buildResumeAck();
    }
    if (_sink.receivedCount == 0) {
      return TransferAck(
        fileId: meta.fileId,
        kind: AckKind.metaAcknowledged,
        highestContiguousSeq: TransferProtocolConstants.noContiguousSequence,
        missingSequences: const <int>[],
      );
    }
    // Report only missing out-of-order gaps strictly below highestReceived in O(1) amortized.
    final boundedGaps = _sink.collectOutOfOrderGaps(maxCount: 64);
    return TransferAck(
      fileId: meta.fileId,
      kind: AckKind.selectiveAck,
      highestContiguousSeq: highestContiguousSequence,
      missingSequences: boundedGaps,
    );
  }

  /// Builds a versioned [AckKind.resumeAck] carrying verified chunk bitmap
  /// and missing chunk sequences.
  TransferAck buildResumeAck() {
    final meta = _metadata;
    if (meta == null) {
      return buildAck();
    }
    if (_completedTransfer != null) {
      return TransferAck(
        fileId: meta.fileId,
        kind: AckKind.completeVerified,
        highestContiguousSeq: meta.chunkCount - 1,
        missingSequences: const <int>[],
      );
    }
    return TransferAck(
      fileId: meta.fileId,
      kind: AckKind.resumeAck,
      highestContiguousSeq: highestContiguousSequence,
      missingSequences: missingChunkSequences,
      resumeProtocolVersion: TransferProtocolConstants.resumeProtocolVersion,
      totalChunkCount: meta.chunkCount,
      recoveredChunkBitmap: _sink.copyPresentBitmap(meta.chunkCount),
    );
  }

  /// Encodes the current [TransferAck] as a CRC-32 (and optional AEAD v2) wire packet.
  Uint8List buildAckWirePacket({int? transportPacketId}) =>
      FileTransferCodec.encodeAckWirePacket(
        buildAck(),
        transportPacketId: transportPacketId,
        encryption: _activeEncryptionContext,
      );

  PacketIngestResult _ingestMeta(FileTransferMetadata meta) {
    final lockedFileId = expectedFileId ?? _metadata?.fileId;
    if (lockedFileId != null && meta.fileId != lockedFileId) {
      return PacketIngestResult(
        status: PacketIngestStatus.wrongFileId,
        receivedChunks: _sink.receivedCount,
        expectedChunks: _metadata?.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
        diagnosticMessage:
            'Unexpected META fileId=${meta.fileId}; expected $lockedFileId.',
      );
    }

    final existing = _metadata;
    if (existing != null) {
      if (existing == meta) {
        _duplicatePacketsCount++;
        return PacketIngestResult(
          status: PacketIngestStatus.duplicate,
          receivedChunks: _sink.receivedCount,
          expectedChunks: meta.chunkCount,
          isCompleteAndVerified: _completedTransfer != null,
          hasIntegrityError: _hashVerificationFailed,
          completedTransfer: _completedTransfer,
        );
      }
      _corruptedPacketsCount++;
      return PacketIngestResult(
        status: PacketIngestStatus.corrupted,
        receivedChunks: _sink.receivedCount,
        expectedChunks: existing.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
        diagnosticMessage:
            'Conflicting META received for active fileId=${existing.fileId}.',
      );
    }

    _metadata = meta;
    _sink.initializeForMetadata(meta);
    _promoteEarlyChunks(meta);

    return _maybeFinalize(status: PacketIngestStatus.accepted);
  }

  void _promoteEarlyChunks(FileTransferMetadata meta) {
    final early = _earlyChunksByFileId.remove(meta.fileId);
    _earlyChunksByFileId.clear();
    if (early == null) return;
    final sortedSeqs = early.keys.toList()..sort();
    for (final seq in sortedSeqs) {
      final chunk = early[seq]!;
      if (seq >= 0 &&
          seq < meta.chunkCount &&
          chunk.data.length == meta.expectedChunkLength(seq)) {
        if (!_sink.hasChunk(seq)) {
          _sink.writeChunk(meta, chunk);
          _onEarlyChunkPromoted?.call(meta, chunk);
        }
      } else {
        _corruptedPacketsCount++;
      }
    }
  }

  PacketIngestResult _ingestChunk(FileChunk chunk) {
    final meta = _metadata;
    final lockedFileId = expectedFileId ?? meta?.fileId;
    if (lockedFileId != null && chunk.fileId != lockedFileId) {
      return PacketIngestResult(
        status: PacketIngestStatus.wrongFileId,
        sequenceNumber: chunk.sequenceNumber,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta?.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
        diagnosticMessage:
            'Chunk fileId=${chunk.fileId} does not match expected $lockedFileId.',
      );
    }

    if (meta == null) {
      final perFile = _earlyChunksByFileId.putIfAbsent(
        chunk.fileId,
        () => <int, FileChunk>{},
      );
      if (perFile.containsKey(chunk.sequenceNumber)) {
        _duplicatePacketsCount++;
        return PacketIngestResult(
          status: PacketIngestStatus.duplicate,
          sequenceNumber: chunk.sequenceNumber,
          receivedChunks: perFile.length,
          expectedChunks: null,
          isCompleteAndVerified: false,
          hasIntegrityError: false,
        );
      }
      perFile[chunk.sequenceNumber] = chunk;
      return PacketIngestResult(
        status: PacketIngestStatus.accepted,
        sequenceNumber: chunk.sequenceNumber,
        receivedChunks: perFile.length,
        expectedChunks: null,
        isCompleteAndVerified: false,
        hasIntegrityError: false,
      );
    }

    final seq = chunk.sequenceNumber;
    if (seq < 0 || seq >= meta.chunkCount) {
      _corruptedPacketsCount++;
      return PacketIngestResult(
        status: PacketIngestStatus.corrupted,
        sequenceNumber: seq,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
        diagnosticMessage:
            'Chunk sequence $seq out of bounds 0..${meta.chunkCount - 1}.',
      );
    }

    final expectedLen = meta.expectedChunkLength(seq);
    if (chunk.data.length != expectedLen) {
      _corruptedPacketsCount++;
      return PacketIngestResult(
        status: PacketIngestStatus.corrupted,
        sequenceNumber: seq,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
        diagnosticMessage:
            'Chunk $seq has length ${chunk.data.length}; expected $expectedLen.',
      );
    }

    if (_sink.hasChunk(seq)) {
      _duplicatePacketsCount++;
      return PacketIngestResult(
        status: PacketIngestStatus.duplicate,
        sequenceNumber: seq,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: _completedTransfer != null,
        hasIntegrityError: _hashVerificationFailed,
        completedTransfer: _completedTransfer,
      );
    }

    _sink.writeChunk(meta, chunk);
    return _maybeFinalize(
      status: PacketIngestStatus.accepted,
      sequenceNumber: seq,
    );
  }

  PacketIngestResult _maybeFinalize({
    required PacketIngestStatus status,
    int? sequenceNumber,
  }) {
    final meta = _metadata!;
    if (_sink.receivedCount < meta.chunkCount) {
      return PacketIngestResult(
        status: status,
        sequenceNumber: sequenceNumber,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: false,
        hasIntegrityError: false,
      );
    }

    if (_completedTransfer != null) {
      return PacketIngestResult(
        status: status,
        sequenceNumber: sequenceNumber,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: true,
        hasIntegrityError: false,
        completedTransfer: _completedTransfer,
      );
    }

    if (!_autoFinalizeOnLastChunk) {
      // Caller (e.g. AcousticReceiveController) will run asynchronous
      // streaming SHA-256 verification via finalizeDiskTransferAsync().
      return PacketIngestResult(
        status: status,
        sequenceNumber: sequenceNumber,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: false,
        hasIntegrityError: false,
      );
    }

    try {
      final completed = _sink.finalizeAndVerifySync(
        meta,
        duplicatePacketsCount: _duplicatePacketsCount,
        corruptedPacketsCount: _corruptedPacketsCount,
      );
      if (completed == null) {
        return _buildIntegrityFailedResult(meta, sequenceNumber: sequenceNumber);
      }
      _hashVerificationFailed = false;
      _completedTransfer = completed;
      return PacketIngestResult(
        status: status,
        sequenceNumber: sequenceNumber,
        receivedChunks: _sink.receivedCount,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: true,
        hasIntegrityError: false,
        completedTransfer: completed,
      );
    } catch (e) {
      _hashVerificationFailed = true;
      _sink.discardSync();
      return PacketIngestResult(
        status: PacketIngestStatus.integrityFailed,
        sequenceNumber: sequenceNumber,
        receivedChunks: 0,
        expectedChunks: meta.chunkCount,
        isCompleteAndVerified: false,
        hasIntegrityError: true,
        diagnosticMessage: e.toString(),
      );
    }
  }

  PacketIngestResult _buildIntegrityFailedResult(
    FileTransferMetadata meta, {
    int? sequenceNumber,
  }) {
    _hashVerificationFailed = true;
    return PacketIngestResult(
      status: PacketIngestStatus.integrityFailed,
      sequenceNumber: sequenceNumber,
      receivedChunks: 0,
      expectedChunks: meta.chunkCount,
      isCompleteAndVerified: false,
      hasIntegrityError: true,
      diagnosticMessage:
          'SHA-256 verification failed for "${meta.fileName}" '
          '(expected ${meta.sha256Hex}).',
    );
  }
}
