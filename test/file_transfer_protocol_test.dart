import 'dart:convert';
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/packet_framing.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _deterministicBytes(int length) {
  final out = Uint8List(length);
  for (int i = 0; i < length; i++) {
    out[i] = (i * 73 + 19) & 0xFF;
  }
  return out;
}

void main() {
  group('Pure Dart SHA-256', () {
    test('matches FIPS 180-4 test vectors and constant-time equality', () {
      expect(
        computeSha256Hex(const <int>[]),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        computeSha256Hex(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        computeSha256Hex(
          utf8.encode(
            'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq',
          ),
        ),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );

      final d1 = computeSha256(utf8.encode('ChirpDrop 2.0'));
      final d2 = computeSha256(utf8.encode('ChirpDrop 2.0'));
      final d3 = computeSha256(utf8.encode('ChirpDrop 2.1'));
      expect(digestsEqual(d1, d2), isTrue);
      expect(digestsEqual(d1, d3), isFalse);
      expect(digestsEqual(d1, d1.sublist(0, 31)), isFalse);
    });
  });

  group('File chunking and wire codec', () {
    test('splits varied binary data cleanly with final partial chunk', () {
      final data = _deterministicBytes(100);
      final prepared = FileTransferCodec.prepareTransfer(
        fileName: r'dir\nested\sample.bin',
        fileBytes: data,
        fileId: 0x12345678,
        chunkSize: 32,
      );

      expect(prepared.metadata.fileId, 0x12345678);
      expect(prepared.metadata.fileName, 'sample.bin');
      expect(prepared.metadata.totalSize, 100);
      expect(prepared.metadata.chunkSize, 32);
      expect(prepared.metadata.chunkCount, 4);
      expect(prepared.chunks.length, 4);
      expect(prepared.chunks.map((c) => c.sequenceNumber).toList(), [0, 1, 2, 3]);
      expect(prepared.chunks.map((c) => c.data.length).toList(), [32, 32, 32, 4]);
      expect(
        prepared.metadata.expectedChunkLength(3),
        4,
      );
    });

    test('round-trips META, CHUNK, and ACK wire packets inside CRC-32 framing', () {
      final data = _deterministicBytes(70);
      final prepared = FileTransferCodec.prepareTransfer(
        fileName: 'report.pdf',
        fileBytes: data,
        fileId: 42,
        chunkSize: 32,
      );

      final metaWire = FileTransferCodec.encodeMetaWirePacket(prepared.metadata);
      final decodedMeta = FileTransferCodec.decodeTransferWirePacket(metaWire);
      expect(decodedMeta, isA<MetaTransferPdu>());
      final metaOut = (decodedMeta as MetaTransferPdu).metadata;
      expect(metaOut.fileId, 42);
      expect(metaOut.fileName, 'report.pdf');
      expect(metaOut.totalSize, 70);
      expect(metaOut.chunkSize, 32);
      expect(metaOut.chunkCount, 3);
      expect(digestsEqual(metaOut.sha256Digest, prepared.metadata.sha256Digest), isTrue);

      final chunkWire = FileTransferCodec.encodeChunkWirePacket(prepared.chunks[1]);
      final decodedChunk = FileTransferCodec.decodeTransferWirePacket(chunkWire);
      expect(decodedChunk, isA<ChunkTransferPdu>());
      final chunkOut = (decodedChunk as ChunkTransferPdu).chunk;
      expect(chunkOut.fileId, 42);
      expect(chunkOut.sequenceNumber, 1);
      expect(chunkOut.data, prepared.chunks[1].data);

      final ack = TransferAck(
        fileId: 42,
        kind: AckKind.selectiveAck,
        highestContiguousSeq: 0,
        missingSequences: const [1, 2],
      );
      final ackWire = FileTransferCodec.encodeAckWirePacket(ack);
      final decodedAck = FileTransferCodec.decodeTransferWirePacket(ackWire);
      expect(decodedAck, isA<AckTransferPdu>());
      final ackOut = (decodedAck as AckTransferPdu).ack;
      expect(ackOut.fileId, 42);
      expect(ackOut.kind, AckKind.selectiveAck);
      expect(ackOut.highestContiguousSeq, 0);
      expect(ackOut.missingSequences, [1, 2]);
    });

    test('rejects single-bit corruption in META, CHUNK, and ACK packets', () {
      final prepared = FileTransferCodec.prepareTransfer(
        fileName: 'corrupt.bin',
        fileBytes: _deterministicBytes(40),
        fileId: 7,
        chunkSize: 32,
      );
      final metaWire = Uint8List.fromList(
        FileTransferCodec.encodeMetaWirePacket(prepared.metadata),
      );
      metaWire[metaWire.length ~/ 2] ^= 0x01;
      expect(
        () => FileTransferCodec.decodeTransferWirePacket(metaWire),
        throwsA(isA<FileTransferProtocolException>()),
      );

      final chunkWire = Uint8List.fromList(
        FileTransferCodec.encodeChunkWirePacket(prepared.chunks[0]),
      );
      chunkWire[chunkWire.length - 5] ^= 0x80;
      expect(
        () => FileTransferCodec.decodeTransferWirePacket(chunkWire),
        throwsA(isA<FileTransferProtocolException>()),
      );

      final ackWire = Uint8List.fromList(
        FileTransferCodec.encodeAckWirePacket(
          TransferAck(
            fileId: 7,
            kind: AckKind.metaAcknowledged,
            highestContiguousSeq: -1,
            missingSequences: const [],
          ),
        ),
      );
      ackWire[ackWire.length - 2] ^= 0x04;
      expect(
        () => FileTransferCodec.decodeTransferWirePacket(ackWire),
        throwsA(isA<FileTransferProtocolException>()),
      );
    });
  });

  group('ARQ file transfer sessions', () {
    test('delivers out-of-order chunks even when CHUNK arrives before META', () {
      final original = _deterministicBytes(150);
      final sender = FileTransferSenderSession.fromFileBytes(
        fileName: 'archive.zip',
        fileBytes: original,
        fileId: 1001,
        chunkSize: 32,
      );
      final receiver = FileTransferReceiverSession(expectedFileId: 1001);

      final outgoing = sender.drainOutgoingWirePackets();
      expect(outgoing.length, 6); // 1 META + 5 CHUNKs

      // Deliver chunks in reverse order before META.
      for (int i = outgoing.length - 1; i >= 1; i--) {
        final res = receiver.ingestWirePacket(outgoing[i]);
        expect(res.status, PacketIngestStatus.accepted);
        expect(res.isCompleteAndVerified, isFalse);
      }

      // META missing until sent -> ACK indicates metaMissing.
      final preMetaAck = receiver.buildAck();
      expect(preMetaAck.kind, AckKind.metaMissing);

      final metaRes = receiver.ingestWirePacket(outgoing[0]);
      expect(metaRes.status, PacketIngestStatus.accepted);
      expect(metaRes.isCompleteAndVerified, isTrue);
      expect(metaRes.hasIntegrityError, isFalse);
      expect(receiver.isCompleteAndVerified, isTrue);
      expect(receiver.completedTransfer, isNotNull);
      expect(receiver.completedTransfer!.bytes, original);
      expect(
        digestsEqual(
          receiver.completedTransfer!.sha256Digest,
          computeSha256(original),
        ),
        isTrue,
      );

      final completeAckWire = receiver.buildAckWirePacket();
      sender.ingestAckWirePacket(completeAckWire);
      expect(sender.isCompleted, isTrue);
      expect(sender.progress, 1.0);
    });

    test('detects missing, duplicate, and corrupted packets and recovers via selective retransmission', () {
      final original = _deterministicBytes(140);
      final sender = FileTransferSenderSession.fromFileBytes(
        fileName: 'photo.png',
        fileBytes: original,
        fileId: 2050,
        chunkSize: 32,
      );
      final receiver = FileTransferReceiverSession(expectedFileId: 2050);

      final packets = sender.drainOutgoingWirePackets();
      expect(packets.length, 6); // META + chunks 0..4

      // Round 1: META succeeds, chunk 0 succeeds, chunk 1 dropped, chunk 2 corrupted,
      // chunk 3 duplicated, chunk 4 succeeds.
      expect(receiver.ingestWirePacket(packets[0]).status, PacketIngestStatus.accepted);
      expect(receiver.ingestWirePacket(packets[1]).status, PacketIngestStatus.accepted);

      final corruptedChunk2 = Uint8List.fromList(packets[3]);
      corruptedChunk2[14] ^= 0x55;
      final badRes = receiver.ingestWirePacket(corruptedChunk2);
      expect(badRes.status, PacketIngestStatus.corrupted);

      expect(receiver.ingestWirePacket(packets[4]).status, PacketIngestStatus.accepted);
      expect(receiver.ingestWirePacket(packets[4]).status, PacketIngestStatus.duplicate);
      expect(receiver.ingestWirePacket(packets[5]).status, PacketIngestStatus.accepted);

      expect(receiver.duplicatePacketsCount, 1);
      expect(receiver.corruptedPacketsCount, 1);
      expect(receiver.missingChunkSequences, [1, 2]);
      expect(receiver.highestContiguousSequence, 0);
      expect(receiver.isCompleteAndVerified, isFalse);

      final ack = receiver.buildAck();
      final selectiveAckWire = receiver.buildAckWirePacket();
      sender.ingestAckWirePacket(selectiveAckWire);
      expect(ack.kind, AckKind.selectiveAck);
      expect(ack.missingSequences, [1, 2]);
      expect(sender.isCompleted, isFalse);

      // Sender selectively retransmits only chunks 1 and 2.
      final retransmissions = sender.drainOutgoingWirePackets();
      expect(retransmissions.length, 2);
      expect(sender.retransmissionCount, 2);

      // Duplicate META arrives too -> flagged as duplicate, not overwriting.
      expect(receiver.ingestWirePacket(packets[0]).status, PacketIngestStatus.duplicate);
      expect(receiver.duplicatePacketsCount, 2);

      final r1 = receiver.ingestWirePacket(retransmissions[0]);
      expect(r1.status, PacketIngestStatus.accepted);
      expect(r1.isCompleteAndVerified, isFalse);

      final r2 = receiver.ingestWirePacket(retransmissions[1]);
      expect(r2.status, PacketIngestStatus.accepted);
      expect(r2.isCompleteAndVerified, isTrue);
      expect(receiver.completedTransfer!.bytes, original);

      sender.ingestAckWirePacket(receiver.buildAckWirePacket());
      expect(sender.isCompleted, isTrue);
    });

    test('supports empty 0-byte files cleanly', () {
      final sender = FileTransferSenderSession.fromFileBytes(
        fileName: 'empty.txt',
        fileBytes: Uint8List(0),
        fileId: 9,
        chunkSize: 32,
      );
      final receiver = FileTransferReceiverSession();

      final packets = sender.drainOutgoingWirePackets();
      expect(packets.length, 1); // Only META
      final res = receiver.ingestWirePacket(packets[0]);
      expect(res.status, PacketIngestStatus.accepted);
      expect(res.isCompleteAndVerified, isTrue);
      expect(receiver.completedTransfer!.bytes, isEmpty);
      expect(
        receiver.completedTransfer!.metadata.sha256Hex,
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });

    test('rejects transfer when valid CRC packets fail full-file SHA-256 verification', () {
      final original = _deterministicBytes(64);
      final wrongDigest = Uint8List.fromList(computeSha256(original));
      wrongDigest[0] ^= 0xFF;

      final forgedMeta = FileTransferMetadata(
        fileId: 88,
        fileName: 'tampered.bin',
        totalSize: original.length,
        chunkSize: 32,
        chunkCount: 2,
        sha256Digest: wrongDigest,
      );
      final chunks = FileTransferCodec.splitFileIntoChunks(
        original,
        fileId: 88,
        chunkSize: 32,
      );

      final receiver = FileTransferReceiverSession(expectedFileId: 88);
      expect(
        receiver
            .ingestWirePacket(FileTransferCodec.encodeMetaWirePacket(forgedMeta))
            .status,
        PacketIngestStatus.accepted,
      );
      expect(
        receiver
            .ingestWirePacket(FileTransferCodec.encodeChunkWirePacket(chunks[0]))
            .status,
        PacketIngestStatus.accepted,
      );
      final finalRes = receiver.ingestWirePacket(
        FileTransferCodec.encodeChunkWirePacket(chunks[1]),
      );

      expect(finalRes.status, PacketIngestStatus.integrityFailed);
      expect(finalRes.isCompleteAndVerified, isFalse);
      expect(finalRes.hasIntegrityError, isTrue);
      expect(receiver.hashVerificationFailed, isTrue);
      expect(receiver.completedTransfer, isNull);
      expect(receiver.buildAck().kind, AckKind.hashMismatchReject);

      final sender = FileTransferSenderSession.fromFileBytes(
        fileName: 'tampered.bin',
        fileBytes: original,
        fileId: 88,
        chunkSize: 32,
      );
      sender.drainOutgoingWirePackets();
      sender.ingestAckWirePacket(receiver.buildAckWirePacket());
      expect(sender.integrityRejected, isTrue);
      expect(sender.pendingPacketCount, 3); // Re-queued META + 2 chunks
    });

    test('integrates cleanly with OfdmIntegratedModem in software loopback', () {
      final original = _deterministicBytes(64);
      final sender = FileTransferSenderSession.fromFileBytes(
        fileName: 'loopback.bin',
        fileBytes: original,
        fileId: 3001,
        chunkSize: 32,
      );
      final receiver = FileTransferReceiverSession(expectedFileId: 3001);

      final packets = sender.drainOutgoingWirePackets();
      for (final wire in packets) {
        final tx = FileTransferCodec.encodeWirePacketToOfdmFrame(wire);
        final decoded = FileTransferCodec.decodeOfdmFrameToTransferPdu(
          tx.waveform,
          expectedPayloadLength: wire.length - overheadSize,
        );
        final res = receiver.ingestValidatedPdu(decoded.pdu);
        expect(res.status, PacketIngestStatus.accepted);
      }

      expect(receiver.isCompleteAndVerified, isTrue);
      expect(receiver.completedTransfer!.bytes, original);
    });
  });
}
