import 'dart:typed_data';

import '../security/encrypted_packet_codec.dart';
import 'sha256.dart';
import 'transfer_policy.dart';

/// Protocol message type identifiers carried inside ChirpDrop CRC-32 frames.
abstract final class TransferProtocolConstants {
  static const int wireProtocolVersionV1 = 1;
  static const int wireProtocolVersionV2 = 2;

  static const int pduTypeMeta = 0x01;
  static const int pduTypeChunk = 0x02;
  static const int pduTypeAck = 0x03;
  static const int pduTypeCapabilityOffer = 0x04;
  static const int pduTypeCapabilityAccept = 0x05;
  static const int pduTypeEncryptedEnvelope = EncryptedPacketCodec.envelopeMagic;

  static const int defaultChunkSize = 32;
  static const int maxFilenameBytes = 255;
  static const int sha256Size = 32;
  static const int maxUint32 = 0xFFFFFFFF;
  static const int noContiguousSequence = -1;
  static const int resumeProtocolVersion = 1;
  static const int capabilityProtocolVersion = 2;
}

/// Exception thrown on malformed file-transfer PDUs, invalid chunks, or
/// failed integrity checks.
class FileTransferProtocolException implements Exception {
  const FileTransferProtocolException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => cause == null
      ? 'FileTransferProtocolException: $message'
      : 'FileTransferProtocolException: $message ($cause)';
}

/// Exception thrown when a peer sends an unsupported resume protocol version.
class UnsupportedResumeVersionException extends FileTransferProtocolException {
  const UnsupportedResumeVersionException(this.version)
    : super(
        'Unsupported resume protocol version $version '
        '(supported: ${TransferProtocolConstants.resumeProtocolVersion}).',
      );

  final int version;
}

/// File transfer metadata transmitted before/alongside data chunks.
class FileTransferMetadata {
  FileTransferMetadata({
    required this.fileId,
    required this.fileName,
    required this.totalSize,
    required this.chunkSize,
    required this.chunkCount,
    required List<int> sha256Digest,
  }) : sha256Digest = Uint8List.fromList(sha256Digest) {
    if (fileId < 0 || fileId > TransferProtocolConstants.maxUint32) {
      throw FileTransferProtocolException(
        'fileId must be unsigned 32-bit, got $fileId.',
      );
    }
    if (fileName.isEmpty) {
      throw const FileTransferProtocolException('fileName must not be empty.');
    }
    if (totalSize < 0) {
      throw FileTransferProtocolException(
        'totalSize must be >= 0, got $totalSize.',
      );
    }
    if (chunkSize < 1 || chunkSize > TransferProtocolConstants.maxUint32) {
      throw FileTransferProtocolException(
        'chunkSize must be in [1, ${TransferProtocolConstants.maxUint32}], got $chunkSize.',
      );
    }
    final expectedChunks =
        totalSize == 0 ? 0 : (totalSize + chunkSize - 1) ~/ chunkSize;
    if (chunkCount != expectedChunks) {
      throw FileTransferProtocolException(
        'chunkCount=$chunkCount disagrees with totalSize=$totalSize and '
        'chunkSize=$chunkSize (expected $expectedChunks).',
      );
    }
    if (sha256Digest.length != TransferProtocolConstants.sha256Size) {
      throw FileTransferProtocolException(
        'sha256Digest must be 32 bytes, got ${sha256Digest.length}.',
      );
    }
  }

  final int fileId;
  final String fileName;
  final int totalSize;
  final int chunkSize;
  final int chunkCount;
  final Uint8List sha256Digest;

  String get sha256Hex => formatDigestHex(sha256Digest);

  /// Expected byte length for chunk [sequenceNumber].
  int expectedChunkLength(int sequenceNumber) {
    if (sequenceNumber < 0 || sequenceNumber >= chunkCount) {
      throw FileTransferProtocolException(
        'sequenceNumber=$sequenceNumber out of range 0..${chunkCount - 1}.',
      );
    }
    if (sequenceNumber < chunkCount - 1) {
      return chunkSize;
    }
    final rem = totalSize - (chunkCount - 1) * chunkSize;
    return rem;
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is FileTransferMetadata &&
            other.fileId == fileId &&
            other.fileName == fileName &&
            other.totalSize == totalSize &&
            other.chunkSize == chunkSize &&
            other.chunkCount == chunkCount &&
            digestsEqual(other.sha256Digest, sha256Digest);
  }

  @override
  int get hashCode => Object.hash(
    fileId,
    fileName,
    totalSize,
    chunkSize,
    chunkCount,
    sha256Hex,
  );
}

/// Ordered file data chunk belonging to [fileId].
class FileChunk {
  FileChunk({
    required this.fileId,
    required this.sequenceNumber,
    required List<int> data,
  }) : data = Uint8List.fromList(data) {
    if (fileId < 0 || fileId > TransferProtocolConstants.maxUint32) {
      throw FileTransferProtocolException(
        'fileId must be unsigned 32-bit, got $fileId.',
      );
    }
    if (sequenceNumber < 0 ||
        sequenceNumber > TransferProtocolConstants.maxUint32) {
      throw FileTransferProtocolException(
        'sequenceNumber must be unsigned 32-bit, got $sequenceNumber.',
      );
    }
    if (data.isEmpty) {
      throw const FileTransferProtocolException(
        'Chunk data must not be empty.',
      );
    }
  }

  final int fileId;
  final int sequenceNumber;
  final Uint8List data;
}

/// Receiver acknowledgment / selective retransmission feedback kinds.
enum AckKind {
  metaAcknowledged(0x01),
  selectiveAck(0x02),
  completeVerified(0x03),
  hashMismatchReject(0x04),
  metaMissing(0x05),
  resumeAck(0x06);

  const AckKind(this.wireCode);

  final int wireCode;

  static AckKind fromWireCode(int code) {
    for (final value in AckKind.values) {
      if (value.wireCode == code) return value;
    }
    throw FileTransferProtocolException('Unknown ACK wire code 0x${code.toRadixString(16)}.');
  }
}

/// Acknowledgment PDU sent by [FileTransferReceiverSession] to drive sender ARQ
/// and persistent missing-chunk resume.
class TransferAck {
  TransferAck({
    required this.fileId,
    required this.kind,
    required this.highestContiguousSeq,
    required List<int> missingSequences,
    this.resumeProtocolVersion = TransferProtocolConstants.resumeProtocolVersion,
    this.totalChunkCount,
    Uint8List? recoveredChunkBitmap,
  }) : missingSequences = List<int>.unmodifiable(missingSequences),
       recoveredChunkBitmap = recoveredChunkBitmap != null
           ? Uint8List.fromList(recoveredChunkBitmap)
           : null {
    if (fileId < 0 || fileId > TransferProtocolConstants.maxUint32) {
      throw FileTransferProtocolException(
        'fileId must be unsigned 32-bit, got $fileId.',
      );
    }
    if (kind == AckKind.resumeAck && totalChunkCount == null) {
      throw const FileTransferProtocolException(
        'resumeAck requires non-null totalChunkCount.',
      );
    }
    if (totalChunkCount != null && this.recoveredChunkBitmap != null) {
      final expectedBytes = (totalChunkCount! + 7) ~/ 8;
      if (this.recoveredChunkBitmap!.length != expectedBytes) {
        throw FileTransferProtocolException(
          'Invalid recoveredChunkBitmap length ${this.recoveredChunkBitmap!.length}; '
          'expected $expectedBytes for chunkCount=$totalChunkCount.',
        );
      }
    }
  }

  final int fileId;
  final AckKind kind;

  /// Highest chunk sequence index `>= 0` where all `0..highestContiguousSeq`
  /// have been received, or `-1` (`noContiguousSequence`) if chunk 0 is missing.
  final int highestContiguousSeq;

  /// Explicit ascending list of missing chunk sequence indices requested for retransmission.
  final List<int> missingSequences;

  /// Resume protocol extension version used when [kind] == [AckKind.resumeAck].
  final int resumeProtocolVersion;

  /// Total chunks in the active transfer when [kind] == [AckKind.resumeAck].
  final int? totalChunkCount;

  /// Bitmask of chunks verified at the receiver (`1` = present/verified).
  final Uint8List? recoveredChunkBitmap;

  /// Builds a packed bitmask representing [presentSequences] over `0..chunkCount-1`.
  static Uint8List buildChunkBitmap(
    int chunkCount,
    Iterable<int> presentSequences,
  ) {
    final len = (chunkCount + 7) ~/ 8;
    final bitmap = Uint8List(len);
    for (final seq in presentSequences) {
      if (seq >= 0 && seq < chunkCount) {
        bitmap[seq >> 3] |= (1 << (seq & 7));
      }
    }
    return bitmap;
  }

  /// Returns `true` if chunk [seq] is reported as already verified by the receiver.
  bool hasRecoveredChunk(int seq) {
    if (seq < 0) return false;
    final mask = recoveredChunkBitmap;
    if (mask != null && totalChunkCount != null) {
      if (seq >= totalChunkCount!) return false;
      final byteIdx = seq >> 3;
      if (byteIdx >= mask.length) return false;
      return (mask[byteIdx] & (1 << (seq & 7))) != 0;
    }
    if (seq <= highestContiguousSeq) return true;
    return false;
  }

  /// Expands missing chunk sequences using [recoveredChunkBitmap] if available.
  List<int> resolveMissingSequences() {
    final mask = recoveredChunkBitmap;
    final total = totalChunkCount;
    if (mask != null && total != null) {
      return <int>[
        for (int i = 0; i < total; i++)
          if (!hasRecoveredChunk(i)) i,
      ];
    }
    return missingSequences;
  }
}

/// Sealed union of validated wire PDUs extracted after CRC-32 (and optional AEAD) verification.
sealed class TransferPdu {
  const TransferPdu({
    required this.transportPacketId,
    required this.crc32,
    this.isEncrypted = false,
    this.encryptionHeader,
  });

  final int transportPacketId;
  final int crc32;
  final bool isEncrypted;
  final EncryptedEnvelopeHeader? encryptionHeader;
}

class MetaTransferPdu extends TransferPdu {
  const MetaTransferPdu({
    required this.metadata,
    required super.transportPacketId,
    required super.crc32,
    super.isEncrypted,
    super.encryptionHeader,
  });

  final FileTransferMetadata metadata;
}

class ChunkTransferPdu extends TransferPdu {
  const ChunkTransferPdu({
    required this.chunk,
    required super.transportPacketId,
    required super.crc32,
    super.isEncrypted,
    super.encryptionHeader,
  });

  final FileChunk chunk;
}

class AckTransferPdu extends TransferPdu {
  const AckTransferPdu({
    required this.ack,
    required super.transportPacketId,
    required super.crc32,
    super.isEncrypted,
    super.encryptionHeader,
  });

  final TransferAck ack;
}

class CapabilityOfferPdu extends TransferPdu {
  const CapabilityOfferPdu({
    required this.offer,
    required super.transportPacketId,
    required super.crc32,
    super.isEncrypted,
    super.encryptionHeader,
  });

  final TransferCapabilityOffer offer;
}

class CapabilityAcceptPdu extends TransferPdu {
  const CapabilityAcceptPdu({
    required this.accept,
    required super.transportPacketId,
    required super.crc32,
    super.isEncrypted,
    super.encryptionHeader,
  });

  final TransferCapabilityAccept accept;
}

/// Classification of an ingested wire packet at the receiver.
enum PacketIngestStatus {
  accepted,
  duplicate,
  corrupted,
  wrongFileId,
  unexpectedPdu,
  integrityFailed,
}

/// Final SHA-256 verified file transfer payload returned strictly AFTER digest verification.
class CompletedFileTransfer {
  CompletedFileTransfer({
    required this.metadata,
    required Uint8List bytes,
    required Uint8List sha256Digest,
    required this.verifiedSha256,
    required this.duplicatePacketsCount,
    required this.corruptedPacketsCount,
    this.stagingFilePath,
  }) : bytes = Uint8List.fromList(bytes),
       sha256Digest = Uint8List.fromList(sha256Digest);

  /// Disk-backed verified result storing the payload in [stagingFilePath] so
  /// large files are never assembled or retained in memory (`bytes` is empty).
  CompletedFileTransfer.disk({
    required this.metadata,
    required String this.stagingFilePath,
    required Uint8List sha256Digest,
    required this.verifiedSha256,
    required this.duplicatePacketsCount,
    required this.corruptedPacketsCount,
  }) : bytes = Uint8List(0),
       sha256Digest = Uint8List.fromList(sha256Digest);

  final FileTransferMetadata metadata;
  final Uint8List bytes;
  final Uint8List sha256Digest;
  final bool verifiedSha256;
  final int duplicatePacketsCount;
  final int corruptedPacketsCount;
  final String? stagingFilePath;

  bool get isDiskBacked => stagingFilePath != null;
  int get totalBytes => metadata.totalSize;
  String get sha256Hex => formatDigestHex(sha256Digest);
}

/// Result of feeding one received packet into [FileTransferReceiverSession].
class PacketIngestResult {
  const PacketIngestResult({
    required this.status,
    required this.receivedChunks,
    required this.expectedChunks,
    required this.isCompleteAndVerified,
    required this.hasIntegrityError,
    this.sequenceNumber,
    this.completedTransfer,
    this.diagnosticMessage,
  });

  final PacketIngestStatus status;
  final int? sequenceNumber;
  final int receivedChunks;
  final int? expectedChunks;
  final bool isCompleteAndVerified;
  final bool hasIntegrityError;
  final CompletedFileTransfer? completedTransfer;
  final String? diagnosticMessage;

  double get progress {
    final total = expectedChunks;
    if (total == null) return 0.0;
    if (total == 0) return isCompleteAndVerified ? 1.0 : 0.0;
    return (receivedChunks / total).clamp(0.0, 1.0);
  }
}
