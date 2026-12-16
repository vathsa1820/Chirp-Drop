import 'dart:convert';
import 'dart:io' show File;
import 'dart:typed_data';

import '../modem/ofdm_config.dart';
import '../modem/ofdm_integrated_modem.dart';
import '../modem/packet_framing.dart';
import '../security/chirp_crypto.dart';
import '../security/encrypted_packet_codec.dart';
import '../security/offline_pairing_service.dart';
import 'sha256.dart';
import 'transfer_models.dart';
import 'transfer_policy.dart';

/// Stateless wire codec and file chunking utilities layered cleanly on top of
/// ChirpDrop's existing CRC-32 `encodePacket`/`decodePacket` framing and
/// [OfdmIntegratedModem].
abstract final class FileTransferCodec {
  static const int _metaFixedHeaderSize = 1 + 4 + 8 + 4 + 4 + 32 + 2; // 55 B
  static const int _chunkHeaderSize = 1 + 4 + 4; // 9 B
  static const int _ackFixedSize = 1 + 4 + 1 + 4 + 2; // 12 B
  static const int _resumeAckTrailerHeaderSize = 1 + 4 + 2; // version + chunkCount + bitmapLen
  static const int _maxInlineMissingInResumeAck = 64;

  /// Splits [fileBytes] into ordered [FileChunk]s of up to [chunkSize] bytes.
  static List<FileChunk> splitFileIntoChunks(
    List<int> fileBytes, {
    required int fileId,
    int chunkSize = TransferProtocolConstants.defaultChunkSize,
  }) {
    if (fileId < 0 || fileId > TransferProtocolConstants.maxUint32) {
      throw FileTransferProtocolException(
        'fileId must be unsigned 32-bit, got $fileId.',
      );
    }
    if (chunkSize < 1 || chunkSize > TransferProtocolConstants.maxUint32) {
      throw FileTransferProtocolException(
        'chunkSize must be positive uint32, got $chunkSize.',
      );
    }
    if (fileBytes.isEmpty) {
      return const <FileChunk>[];
    }

    final raw = fileBytes is Uint8List
        ? fileBytes
        : Uint8List.fromList(fileBytes);
    final chunkCount = (raw.length + chunkSize - 1) ~/ chunkSize;
    final chunks = <FileChunk>[];

    for (int seq = 0; seq < chunkCount; seq++) {
      final start = seq * chunkSize;
      final end = (start + chunkSize <= raw.length)
          ? start + chunkSize
          : raw.length;
      chunks.add(
        FileChunk(
          fileId: fileId,
          sequenceNumber: seq,
          data: Uint8List.sublistView(raw, start, end),
        ),
      );
    }
    return chunks;
  }

  /// Prepares file metadata (including SHA-256 digest) and ordered data chunks
  /// for a transfer session.
  static ({FileTransferMetadata metadata, List<FileChunk> chunks})
  prepareTransfer({
    required String fileName,
    required List<int> fileBytes,
    int? fileId,
    int chunkSize = TransferProtocolConstants.defaultChunkSize,
  }) {
    final digest = computeSha256(fileBytes);
    final resolvedFileId =
        fileId ?? (ByteData.sublistView(digest).getUint32(0, Endian.big) | 1);
    final sanitizedName = _sanitizeFileName(fileName);
    final nameBytes = utf8.encode(sanitizedName);
    if (nameBytes.isEmpty ||
        nameBytes.length > TransferProtocolConstants.maxFilenameBytes) {
      throw FileTransferProtocolException(
        'Encoded fileName length (${nameBytes.length} B) must be in '
        '1..${TransferProtocolConstants.maxFilenameBytes}.',
      );
    }

    final chunks = splitFileIntoChunks(
      fileBytes,
      fileId: resolvedFileId,
      chunkSize: chunkSize,
    );
    final metadata = FileTransferMetadata(
      fileId: resolvedFileId,
      fileName: sanitizedName,
      totalSize: fileBytes.length,
      chunkSize: chunkSize,
      chunkCount: chunks.length,
      sha256Digest: digest,
    );
    return (metadata: metadata, chunks: chunks);
  }

  /// Prepares [FileTransferMetadata] from [file] using incremental SHA-256
  /// streaming without loading full file bytes into memory.
  static Future<({FileTransferMetadata metadata, int fileSize, DateTime modifiedUtc})>
  prepareTransferFromFile({
    required File file,
    String? fileName,
    int? fileId,
    int chunkSize = TransferProtocolConstants.defaultChunkSize,
    Uint8List? precomputedSha256Digest,
    int? preverifiedFileSize,
    DateTime? preverifiedModifiedUtc,
  }) async {
    if (fileId != null &&
        (fileId < 0 || fileId > TransferProtocolConstants.maxUint32)) {
      throw FileTransferProtocolException(
        'fileId must be unsigned 32-bit, got $fileId.',
      );
    }
    if (chunkSize < 1 || chunkSize > TransferProtocolConstants.maxUint32) {
      throw FileTransferProtocolException(
        'chunkSize must be positive uint32, got $chunkSize.',
      );
    }

    final Uint8List digest;
    final int totalSize;
    final DateTime modifiedUtc;
    if (precomputedSha256Digest != null &&
        preverifiedFileSize != null &&
        preverifiedModifiedUtc != null) {
      if (precomputedSha256Digest.length != TransferProtocolConstants.sha256Size) {
        throw FileTransferProtocolException(
          'sha256Digest must be 32 bytes, got ${precomputedSha256Digest.length}.',
        );
      }
      digest = Uint8List.fromList(precomputedSha256Digest);
      totalSize = preverifiedFileSize;
      modifiedUtc = preverifiedModifiedUtc;
    } else {
      final hashed = await computeFileSha256Streaming(file);
      digest = hashed.digest;
      totalSize = hashed.fileSize;
      modifiedUtc = hashed.modifiedUtc;
    }

    final resolvedFileId =
        fileId ?? (ByteData.sublistView(digest).getUint32(0, Endian.big) | 1);
    final rawName = fileName ?? file.path;
    final sanitizedName = _sanitizeFileName(rawName);
    final nameBytes = utf8.encode(sanitizedName);
    if (nameBytes.isEmpty ||
        nameBytes.length > TransferProtocolConstants.maxFilenameBytes) {
      throw FileTransferProtocolException(
        'Encoded fileName length (${nameBytes.length} B) must be in '
        '1..${TransferProtocolConstants.maxFilenameBytes}.',
      );
    }

    final chunkCount =
        totalSize == 0 ? 0 : (totalSize + chunkSize - 1) ~/ chunkSize;
    final metadata = FileTransferMetadata(
      fileId: resolvedFileId,
      fileName: sanitizedName,
      totalSize: totalSize,
      chunkSize: chunkSize,
      chunkCount: chunkCount,
      sha256Digest: digest,
    );
    return (
      metadata: metadata,
      fileSize: totalSize,
      modifiedUtc: modifiedUtc,
    );
  }

  /// Encodes a `META` PDU inside a standard ChirpDrop CRC-32 wire packet.
  /// When [encryption] is supplied, seals the PDU inside Protocol v2 AEAD first.
  static Uint8List encodeMetaWirePacket(
    FileTransferMetadata meta, {
    int? transportPacketId,
    TransferEncryptionContext? encryption,
  }) {
    final nameBytes = utf8.encode(meta.fileName);
    if (nameBytes.isEmpty ||
        nameBytes.length > TransferProtocolConstants.maxFilenameBytes) {
      throw FileTransferProtocolException(
        'Filename UTF-8 byte length must be in '
        '1..${TransferProtocolConstants.maxFilenameBytes}.',
      );
    }

    final pdu = Uint8List(_metaFixedHeaderSize + nameBytes.length);
    final view = ByteData.sublistView(pdu);
    pdu[0] = TransferProtocolConstants.pduTypeMeta;
    view.setUint32(1, meta.fileId, Endian.big);
    _setUint64BigEndian(view, 5, meta.totalSize);
    view.setUint32(13, meta.chunkSize, Endian.big);
    view.setUint32(17, meta.chunkCount, Endian.big);
    pdu.setAll(21, meta.sha256Digest);
    view.setUint16(53, nameBytes.length, Endian.big);
    pdu.setAll(55, nameBytes);

    final pktId = transportPacketId ?? meta.fileId;
    if (encryption != null) {
      final sealed = encryption.sealPduSync(
        innerPdu: pdu,
        contextType: EncryptedContextType.fileMeta,
        outerPacketId: pktId,
      );
      ChirpCryptoUtils.zeroBytes(pdu);
      return encodePacket(sealed, packetId: pktId);
    }
    return encodePacket(pdu, packetId: pktId);
  }

  /// Encodes a `CHUNK` PDU inside a standard ChirpDrop CRC-32 wire packet.
  /// When [encryption] is supplied, seals the PDU inside Protocol v2 AEAD first.
  static Uint8List encodeChunkWirePacket(
    FileChunk chunk, {
    int? transportPacketId,
    TransferEncryptionContext? encryption,
  }) {
    final pdu = Uint8List(_chunkHeaderSize + chunk.data.length);
    final view = ByteData.sublistView(pdu);
    pdu[0] = TransferProtocolConstants.pduTypeChunk;
    view.setUint32(1, chunk.fileId, Endian.big);
    view.setUint32(5, chunk.sequenceNumber, Endian.big);
    pdu.setAll(9, chunk.data);

    final pktId = transportPacketId ?? (chunk.sequenceNumber + 1);
    if (encryption != null) {
      final sealed = encryption.sealPduSync(
        innerPdu: pdu,
        contextType: EncryptedContextType.fileChunk,
        outerPacketId: pktId,
      );
      ChirpCryptoUtils.zeroBytes(pdu);
      return encodePacket(sealed, packetId: pktId);
    }
    return encodePacket(pdu, packetId: pktId);
  }

  /// Encodes an `ACK` PDU inside a standard ChirpDrop CRC-32 wire packet.
  /// When [encryption] is supplied, seals with the dedicated `K_ack` context.
  static Uint8List encodeAckWirePacket(
    TransferAck ack, {
    int? transportPacketId,
    TransferEncryptionContext? encryption,
  }) {
    final isResume = ack.kind == AckKind.resumeAck;
    final inlineMissing = isResume &&
            ack.missingSequences.length > _maxInlineMissingInResumeAck
        ? const <int>[]
        : ack.missingSequences;
    final missingCount = inlineMissing.length;
    if (missingCount > 0xFFFF) {
      throw FileTransferProtocolException(
        'Too many missing sequences ($missingCount) for a single ACK packet.',
      );
    }

    int trailerLen = 0;
    Uint8List? bitmap;
    int chunkCount = 0;
    if (isResume) {
      chunkCount = ack.totalChunkCount ?? 0;
      bitmap =
          ack.recoveredChunkBitmap ??
          Uint8List((chunkCount + 7) ~/ 8);
      if (bitmap.length > 0xFFFF) {
        throw FileTransferProtocolException(
          'Resume bitmap too large (${bitmap.length} B).',
        );
      }
      trailerLen = _resumeAckTrailerHeaderSize + bitmap.length;
    }

    final baseLen = _ackFixedSize + missingCount * 4;
    final pdu = Uint8List(baseLen + trailerLen);
    final view = ByteData.sublistView(pdu);
    pdu[0] = TransferProtocolConstants.pduTypeAck;
    view.setUint32(1, ack.fileId, Endian.big);
    pdu[5] = ack.kind.wireCode;
    final rawContig = ack.highestContiguousSeq < 0
        ? TransferProtocolConstants.maxUint32
        : ack.highestContiguousSeq;
    view.setUint32(6, rawContig, Endian.big);
    view.setUint16(10, missingCount, Endian.big);
    for (int i = 0; i < missingCount; i++) {
      final seq = inlineMissing[i];
      if (seq < 0 || seq > TransferProtocolConstants.maxUint32) {
        throw FileTransferProtocolException(
          'Missing sequence number out of uint32 range: $seq.',
        );
      }
      view.setUint32(_ackFixedSize + i * 4, seq, Endian.big);
    }

    if (isResume) {
      pdu[baseLen] = ack.resumeProtocolVersion;
      view.setUint32(baseLen + 1, chunkCount, Endian.big);
      view.setUint16(baseLen + 5, bitmap!.length, Endian.big);
      pdu.setAll(baseLen + _resumeAckTrailerHeaderSize, bitmap);
    }

    final pktId = transportPacketId ?? ack.fileId;
    if (encryption != null) {
      final sealed = encryption.sealPduSync(
        innerPdu: pdu,
        contextType: EncryptedContextType.fileAck,
        outerPacketId: pktId,
      );
      ChirpCryptoUtils.zeroBytes(pdu);
      return encodePacket(sealed, packetId: pktId);
    }

    return encodePacket(
      pdu,
      packetId: pktId,
    );
  }

  /// Encodes a versioned [TransferCapabilityOffer] (`pduTypeCapabilityOffer = 0x04`)
  /// inside ChirpDrop CRC-32 framing (and optional AEAD envelope).
  static Uint8List encodeCapabilityOfferWirePacket(
    TransferCapabilityOffer offer, {
    int transportPacketId = 0x43415031,
    TransferEncryptionContext? encryption,
  }) {
    final exactPdu = Uint8List(28);
    final exactView = ByteData.sublistView(exactPdu);
    exactPdu[0] = TransferProtocolConstants.pduTypeCapabilityOffer;
    exactPdu[1] = offer.capabilityVersion;
    exactPdu[2] = offer.modulationMask;
    exactPdu[3] = offer.preferredModulation.wireId;
    exactPdu[4] = offer.chunkSizeMask;
    exactView.setUint16(5, offer.maxChunkSize, Endian.big);
    exactView.setUint16(7, offer.preferredChunkSize, Endian.big);
    exactPdu[9] = offer.ackWindowMask;
    exactPdu[10] = offer.preferredAckWindow;
    exactPdu[11] = offer.supportsSelectiveRepeat ? 1 : 0;
    exactPdu.setAll(12, offer.sessionNonce);

    if (encryption != null) {
      final sealed = encryption.sealPduSync(
        innerPdu: exactPdu,
        contextType: EncryptedContextType.capabilities,
        outerPacketId: transportPacketId,
      );
      ChirpCryptoUtils.zeroBytes(exactPdu);
      return encodePacket(sealed, packetId: transportPacketId);
    }
    return encodePacket(exactPdu, packetId: transportPacketId);
  }

  /// Encodes a versioned [TransferCapabilityAccept] (`pduTypeCapabilityAccept = 0x05`)
  /// inside ChirpDrop CRC-32 framing (and optional AEAD envelope).
  static Uint8List encodeCapabilityAcceptWirePacket(
    TransferCapabilityAccept accept, {
    int transportPacketId = 0x43415032,
    TransferEncryptionContext? encryption,
  }) {
    final tag = accept.authenticatedBindingTag;
    final tagLen = tag?.length ?? 0;
    final reasonBytes = accept.rejectionReason == null
        ? const <int>[]
        : utf8.encode(accept.rejectionReason!);
    final cappedReason = reasonBytes.length > 120
        ? reasonBytes.sublist(0, 120)
        : reasonBytes;
    final pdu = Uint8List(25 + tagLen + cappedReason.length);
    final view = ByteData.sublistView(pdu);
    pdu[0] = TransferProtocolConstants.pduTypeCapabilityAccept;
    pdu[1] = accept.capabilityVersion;
    pdu[2] = (accept.accepted ? 0x01 : 0x00) |
        ((accept.selectedMode.wireCode & 0x07) << 1);
    pdu[3] = accept.selectedModulation.wireId;
    view.setUint16(4, accept.selectedChunkSize, Endian.big);
    pdu[6] = accept.selectedAckWindow;
    pdu.setAll(7, accept.echoedSessionNonce); // 7..22
    pdu[23] = tagLen;
    if (tag != null) {
      pdu.setAll(24, tag);
    }
    pdu[24 + tagLen] = cappedReason.length;
    if (cappedReason.isNotEmpty) {
      pdu.setAll(25 + tagLen, cappedReason);
    }

    if (encryption != null) {
      final sealed = encryption.sealPduSync(
        innerPdu: pdu,
        contextType: EncryptedContextType.capabilities,
        outerPacketId: transportPacketId,
      );
      ChirpCryptoUtils.zeroBytes(pdu);
      return encodePacket(sealed, packetId: transportPacketId);
    }
    return encodePacket(pdu, packetId: transportPacketId);
  }

  /// Validates transport framing + IEEE CRC-32 via [decodePacket], optionally
  /// authenticates/decrypts Protocol v2 AEAD envelopes, then parses the inner PDU.
  static TransferPdu decodeTransferWirePacket(
    List<int> wirePacket, {
    TransferEncryptionContext? decryption,
    PeerSecuritySession? peerSession,
    bool allowLegacyPlaintext = true,
  }) {
    final DecodedPacket outer;
    try {
      outer = decodePacket(wirePacket);
    } catch (e) {
      throw FileTransferProtocolException(
        'Outer packet framing/CRC-32 validation failed.',
        e,
      );
    }

    final outerPayload = outer.payload;
    if (outerPayload.isEmpty) {
      throw const FileTransferProtocolException('Empty transfer PDU.');
    }

    Uint8List pdu = outerPayload;
    bool isEncrypted = false;
    EncryptedEnvelopeHeader? encHeader;

    if (EncryptedPacketCodec.isEncryptedEnvelope(outerPayload)) {
      TransferEncryptionContext? activeCtx = decryption;
      if (activeCtx == null && peerSession != null) {
        activeCtx = peerSession.resolveIncomingTransferContext(wirePacket);
      }
      if (activeCtx == null) {
        throw const ChirpSecurityException(
          'Received Protocol v2 encrypted transfer packet without active key context.',
        );
      }
      final opened = activeCtx.openPduSync(
        envelopeBytes: outerPayload,
        outerPacketId: outer.packetId,
      );
      pdu = opened.plaintext;
      encHeader = opened.header;
      isEncrypted = true;
      if (pdu.isEmpty) {
        ChirpCryptoUtils.zeroBytes(pdu);
        throw const FileTransferProtocolException(
          'Empty decrypted transfer PDU.',
        );
      }
      final expectedTypeMatch = switch (encHeader.contextType) {
        EncryptedContextType.fileMeta =>
          pdu[0] == TransferProtocolConstants.pduTypeMeta,
        EncryptedContextType.fileChunk =>
          pdu[0] == TransferProtocolConstants.pduTypeChunk,
        EncryptedContextType.fileAck =>
          pdu[0] == TransferProtocolConstants.pduTypeAck,
        EncryptedContextType.capabilities =>
          pdu[0] == TransferProtocolConstants.pduTypeCapabilityOffer ||
          pdu[0] == TransferProtocolConstants.pduTypeCapabilityAccept,
        _ => false,
      };
      if (!expectedTypeMatch) {
        ChirpCryptoUtils.zeroBytes(pdu);
        throw AuthenticationFailedException(
          'Envelope contextType ${encHeader.contextType.name} does not match '
          'decrypted inner PDU type 0x${pdu[0].toRadixString(16)}.',
        );
      }
    } else if (!allowLegacyPlaintext ||
        (decryption?.requireEncrypted ?? false)) {
      throw const SecurityDowngradeException(
        'Rejected unencrypted v1 transfer packet in encrypted mode.',
      );
    }

    try {
      final type = pdu[0];
      switch (type) {
        case TransferProtocolConstants.pduTypeMeta:
          return MetaTransferPdu(
            metadata: _parseMetaPdu(pdu),
            transportPacketId: outer.packetId,
            crc32: outer.crc32,
            isEncrypted: isEncrypted,
            encryptionHeader: encHeader,
          );
        case TransferProtocolConstants.pduTypeChunk:
          return ChunkTransferPdu(
            chunk: _parseChunkPdu(pdu),
            transportPacketId: outer.packetId,
            crc32: outer.crc32,
            isEncrypted: isEncrypted,
            encryptionHeader: encHeader,
          );
        case TransferProtocolConstants.pduTypeAck:
          return AckTransferPdu(
            ack: _parseAckPdu(pdu),
            transportPacketId: outer.packetId,
            crc32: outer.crc32,
            isEncrypted: isEncrypted,
            encryptionHeader: encHeader,
          );
        case TransferProtocolConstants.pduTypeCapabilityOffer:
          return CapabilityOfferPdu(
            offer: _parseCapabilityOfferPdu(pdu),
            transportPacketId: outer.packetId,
            crc32: outer.crc32,
            isEncrypted: isEncrypted,
            encryptionHeader: encHeader,
          );
        case TransferProtocolConstants.pduTypeCapabilityAccept:
          return CapabilityAcceptPdu(
            accept: _parseCapabilityAcceptPdu(pdu),
            transportPacketId: outer.packetId,
            crc32: outer.crc32,
            isEncrypted: isEncrypted,
            encryptionHeader: encHeader,
          );
        default:
          throw FileTransferProtocolException(
            'Unknown transfer PDU type 0x${type.toRadixString(16).padLeft(2, '0')}.',
          );
      }
    } finally {
      if (isEncrypted) {
        ChirpCryptoUtils.zeroBytes(pdu);
      }
    }
  }

  /// Convenience bridge encoding any transfer wire packet through [OfdmIntegratedModem].
  static IntegratedFrameTransmitResult encodeWirePacketToOfdmFrame(
    List<int> transferWirePacket, {
    OfdmIntegratedModem? modem,
    double amplitude = OfdmConfig.defaultAmplitude,
    OfdmModulation modulation = OfdmModulation.qpsk,
  }) {
    final outer = decodePacket(transferWirePacket);
    final activeModem = modem ?? OfdmIntegratedModem();
    return activeModem.encodeFrame(
      outer.payload,
      packetId: outer.packetId,
      amplitude: amplitude,
      modulation: modulation,
    );
  }

  /// Convenience bridge decoding an OFDM acoustic frame directly into a [TransferPdu].
  static ({TransferPdu pdu, IntegratedFrameDecodeResult frameDiagnostics})
  decodeOfdmFrameToTransferPdu(
    List<double> samples, {
    OfdmIntegratedModem? modem,
    int? expectedPayloadLength,
    OfdmModulation modulation = OfdmModulation.qpsk,
  }) {
    final activeModem = modem ?? OfdmIntegratedModem();
    final frameRes = activeModem.decodeFrame(
      samples,
      expectedPayloadLength: expectedPayloadLength,
      modulation: modulation,
    );
    final pdu = decodeTransferWirePacket(frameRes.wireBytes);
    return (pdu: pdu, frameDiagnostics: frameRes);
  }

  static TransferCapabilityOffer _parseCapabilityOfferPdu(Uint8List pdu) {
    if (pdu.length != 28) {
      throw FileTransferProtocolException(
        'Malformed CAPABILITY_OFFER PDU length ${pdu.length} (expected 28).',
      );
    }
    final view = ByteData.sublistView(pdu);
    final version = pdu[1];
    final modMask = pdu[2];
    final prefModId = pdu[3];
    final chunkMask = pdu[4];
    final maxChunk = view.getUint16(5, Endian.big);
    final prefChunk = view.getUint16(7, Endian.big);
    final winMask = pdu[9];
    final prefWin = pdu[10];
    final flags = pdu[11];
    if ((flags & ~0x01) != 0) {
      throw FileTransferProtocolException(
        'Invalid flags 0x${flags.toRadixString(16)} in CAPABILITY_OFFER.',
      );
    }
    final OfdmModulation prefMod;
    try {
      prefMod = OfdmModulation.fromWireId(prefModId);
    } on FormatException catch (e) {
      throw FileTransferProtocolException(e.message, e);
    }
    return TransferCapabilityOffer(
      capabilityVersion: version,
      supportedModulations: TransferCapabilityOffer.modulationsFromMask(modMask),
      preferredModulation: prefMod,
      supportedChunkSizes: TransferCapabilityOffer.chunkSizesFromMask(chunkMask),
      maxChunkSize: maxChunk,
      preferredChunkSize: prefChunk,
      supportedAckWindows: TransferCapabilityOffer.ackWindowsFromMask(winMask),
      preferredAckWindow: prefWin,
      supportsSelectiveRepeat: (flags & 0x01) != 0,
      sessionNonce: Uint8List.sublistView(pdu, 12, 28),
    );
  }

  static TransferCapabilityAccept _parseCapabilityAcceptPdu(Uint8List pdu) {
    if (pdu.length < 25) {
      throw FileTransferProtocolException(
        'Truncated CAPABILITY_ACCEPT PDU length ${pdu.length}.',
      );
    }
    final view = ByteData.sublistView(pdu);
    final version = pdu[1];
    final flags = pdu[2];
    final accepted = (flags & 0x01) != 0;
    final modeCode = (flags >>> 1) & 0x07;
    final mode = TransferMode.fromWireCode(modeCode);
    final OfdmModulation selectedMod;
    try {
      selectedMod = OfdmModulation.fromWireId(pdu[3]);
    } on FormatException catch (e) {
      throw FileTransferProtocolException(e.message, e);
    }
    final selectedChunk = view.getUint16(4, Endian.big);
    final selectedWindow = pdu[6];
    final echoedNonce = Uint8List.sublistView(pdu, 7, 23);
    final tagLen = pdu[23];
    if (tagLen != 0 && tagLen != 32) {
      throw FileTransferProtocolException(
        'Invalid CAPABILITY_ACCEPT binding tag length $tagLen.',
      );
    }
    if (pdu.length < 25 + tagLen) {
      throw FileTransferProtocolException(
        'Truncated CAPABILITY_ACCEPT binding/reason fields.',
      );
    }
    final tag = tagLen == 0 ? null : Uint8List.sublistView(pdu, 24, 24 + tagLen);
    final reasonLen = pdu[24 + tagLen];
    if (pdu.length != 25 + tagLen + reasonLen) {
      throw FileTransferProtocolException(
        'Malformed CAPABILITY_ACCEPT length ${pdu.length} (expected ${25 + tagLen + reasonLen}).',
      );
    }
    String? reason;
    if (reasonLen > 0) {
      try {
        reason = utf8.decode(
          Uint8List.sublistView(pdu, 25 + tagLen, 25 + tagLen + reasonLen),
        );
      } catch (e) {
        throw FileTransferProtocolException(
          'Invalid UTF-8 rejectionReason in CAPABILITY_ACCEPT.',
          e,
        );
      }
    }
    return TransferCapabilityAccept(
      capabilityVersion: version,
      accepted: accepted,
      selectedModulation: selectedMod,
      selectedChunkSize: selectedChunk,
      selectedAckWindow: selectedWindow,
      selectedMode: mode,
      echoedSessionNonce: echoedNonce,
      authenticatedBindingTag: tag,
      rejectionReason: reason,
    );
  }

  static FileTransferMetadata _parseMetaPdu(Uint8List pdu) {
    if (pdu.length < _metaFixedHeaderSize + 1) {
      throw FileTransferProtocolException(
        'Truncated META PDU: got ${pdu.length} bytes.',
      );
    }
    final view = ByteData.sublistView(pdu);
    final fileId = view.getUint32(1, Endian.big);
    final totalSize = _getUint64BigEndian(view, 5);
    final chunkSize = view.getUint32(13, Endian.big);
    final chunkCount = view.getUint32(17, Endian.big);
    final digest = Uint8List.sublistView(pdu, 21, 53);
    final nameLen = view.getUint16(53, Endian.big);

    if (nameLen == 0 ||
        nameLen > TransferProtocolConstants.maxFilenameBytes) {
      throw FileTransferProtocolException(
        'Invalid filename byte length $nameLen in META PDU.',
      );
    }
    if (pdu.length != _metaFixedHeaderSize + nameLen) {
      throw FileTransferProtocolException(
        'Malformed META PDU length: expected ${_metaFixedHeaderSize + nameLen}, '
        'got ${pdu.length}.',
      );
    }

    final String fileName;
    try {
      fileName = utf8.decode(Uint8List.sublistView(pdu, 55, 55 + nameLen));
    } catch (e) {
      throw FileTransferProtocolException('Invalid UTF-8 filename in META PDU.', e);
    }

    return FileTransferMetadata(
      fileId: fileId,
      fileName: fileName,
      totalSize: totalSize,
      chunkSize: chunkSize,
      chunkCount: chunkCount,
      sha256Digest: digest,
    );
  }

  static FileChunk _parseChunkPdu(Uint8List pdu) {
    if (pdu.length <= _chunkHeaderSize) {
      throw FileTransferProtocolException(
        'Truncated or empty CHUNK PDU: got ${pdu.length} bytes.',
      );
    }
    final view = ByteData.sublistView(pdu);
    final fileId = view.getUint32(1, Endian.big);
    final seq = view.getUint32(5, Endian.big);
    final data = Uint8List.sublistView(pdu, _chunkHeaderSize);
    return FileChunk(fileId: fileId, sequenceNumber: seq, data: data);
  }

  static TransferAck _parseAckPdu(Uint8List pdu) {
    if (pdu.length < _ackFixedSize) {
      throw FileTransferProtocolException(
        'Truncated ACK PDU: got ${pdu.length} bytes.',
      );
    }
    final view = ByteData.sublistView(pdu);
    final fileId = view.getUint32(1, Endian.big);
    final kind = AckKind.fromWireCode(pdu[5]);
    final rawContig = view.getUint32(6, Endian.big);
    final highestContiguousSeq =
        rawContig == TransferProtocolConstants.maxUint32
        ? TransferProtocolConstants.noContiguousSequence
        : rawContig;
    final missingCount = view.getUint16(10, Endian.big);
    final trailerOffset = _ackFixedSize + missingCount * 4;

    if (kind != AckKind.resumeAck) {
      if (pdu.length != trailerOffset) {
        throw FileTransferProtocolException(
          'Malformed ACK PDU length: expected $trailerOffset, got ${pdu.length}.',
        );
      }
      final missing = <int>[
        for (int i = 0; i < missingCount; i++)
          view.getUint32(_ackFixedSize + i * 4, Endian.big),
      ];
      return TransferAck(
        fileId: fileId,
        kind: kind,
        highestContiguousSeq: highestContiguousSeq,
        missingSequences: missing,
      );
    }

    if (pdu.length < trailerOffset + _resumeAckTrailerHeaderSize) {
      throw FileTransferProtocolException(
        'Truncated resume ACK PDU: got ${pdu.length} bytes.',
      );
    }
    final version = pdu[trailerOffset];
    if (version != TransferProtocolConstants.resumeProtocolVersion) {
      throw UnsupportedResumeVersionException(version);
    }
    final chunkCount = view.getUint32(trailerOffset + 1, Endian.big);
    final bitmapLen = view.getUint16(trailerOffset + 5, Endian.big);
    final expectedBitmapLen = (chunkCount + 7) ~/ 8;
    final expectedTotal =
        trailerOffset + _resumeAckTrailerHeaderSize + bitmapLen;
    if (bitmapLen != expectedBitmapLen || pdu.length != expectedTotal) {
      throw FileTransferProtocolException(
        'Malformed resume ACK bitmap: len=$bitmapLen (expected $expectedBitmapLen), '
        'total=${pdu.length} (expected $expectedTotal).',
      );
    }

    final bitmap = Uint8List.sublistView(
      pdu,
      trailerOffset + _resumeAckTrailerHeaderSize,
      pdu.length,
    );
    var missing = <int>[
      for (int i = 0; i < missingCount; i++)
        view.getUint32(_ackFixedSize + i * 4, Endian.big),
    ];
    if (missing.isEmpty && chunkCount > 0) {
      missing = <int>[
        for (int i = 0; i < chunkCount; i++)
          if ((bitmap[i >> 3] & (1 << (i & 7))) == 0) i,
      ];
    }

    return TransferAck(
      fileId: fileId,
      kind: kind,
      highestContiguousSeq: highestContiguousSeq,
      missingSequences: missing,
      resumeProtocolVersion: version,
      totalChunkCount: chunkCount,
      recoveredChunkBitmap: bitmap,
    );
  }

  static String _sanitizeFileName(String rawName) {
    final normalized = rawName.replaceAll('\\', '/').trim();
    final lastSlash = normalized.lastIndexOf('/');
    final base = lastSlash >= 0
        ? normalized.substring(lastSlash + 1).trim()
        : normalized;
    if (base.isEmpty || base == '.' || base == '..') {
      throw FileTransferProtocolException(
        'Invalid transfer fileName "$rawName".',
      );
    }
    return base;
  }

  static void _setUint64BigEndian(ByteData view, int offset, int value) {
    final hi = (value ~/ 0x100000000) & 0xFFFFFFFF;
    final lo = value & 0xFFFFFFFF;
    view.setUint32(offset, hi, Endian.big);
    view.setUint32(offset + 4, lo, Endian.big);
  }

  static int _getUint64BigEndian(ByteData view, int offset) {
    final hi = view.getUint32(offset, Endian.big);
    final lo = view.getUint32(offset + 4, Endian.big);
    return hi * 0x100000000 + lo;
  }
}
