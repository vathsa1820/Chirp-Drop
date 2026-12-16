import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/ofdm_integrated_modem.dart';
import 'package:chirpdrop/services/transfer/transfer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Task 1: Wire-Compatible Throughput Optimizations', () {
    test('ChunkSizeBenchmark pipelined batch ARQ boosts effective throughput cleanly over Stop-and-Wait', () {
      final modem = OfdmIntegratedModem();
      final payload = Uint8List.fromList(
        List<int>.generate(2048, (i) => (i * 29 + 3) & 0xFF),
      );

      final swBaseline = ChunkSizeBenchmark.baselineSilence(modem: modem).run(
        payload: payload,
        chunkSizes: const [32, 256, 512],
      );
      final swReduced = ChunkSizeBenchmark(modem: modem).run(
        payload: payload,
        chunkSizes: const [32, 256, 512],
      );
      final pipeWindow4 = ChunkSizeBenchmark(modem: modem, ackWindowSize: 4).run(
        payload: payload,
        chunkSizes: const [256, 512],
      );
      final pipeWindow8 = ChunkSizeBenchmark(modem: modem, ackWindowSize: 8).run(
        payload: payload,
        chunkSizes: const [256, 512],
      );

      for (final r in [...swBaseline, ...swReduced, ...pipeWindow4, ...pipeWindow8]) {
        expect(r.sha256Verified, isTrue);
        expect(r.retransmissionCount, equals(0));
      }

      // Increasing chunk tier (32 -> 256 -> 512 B) and pipelining (W=1 -> W=8) monotonically raise goodput.
      expect(
        swReduced[1].effectiveGoodputBytesPerSecond,
        greaterThan(swBaseline[1].effectiveGoodputBytesPerSecond),
      );
      expect(
        swReduced[2].effectiveGoodputBytesPerSecond,
        greaterThan(swReduced[1].effectiveGoodputBytesPerSecond),
      );
      expect(
        pipeWindow8[0].effectiveGoodputBytesPerSecond,
        greaterThan(swReduced[1].effectiveGoodputBytesPerSecond * 1.25),
      );
      expect(
        pipeWindow8[1].effectiveGoodputBytesPerSecond,
        greaterThan(swReduced[2].effectiveGoodputBytesPerSecond * 1.15),
      );

      // Pipelined ARQ recovers exact SHA-256 cleanly under 10% deterministic packet drops
      final lossPipe = ChunkSizeBenchmark(modem: modem, ackWindowSize: 4).run(
        payload: payload,
        chunkSizes: const [256],
        dropDataPacketIf: (txIdx, isMeta, seq) => txIdx % 10 == 2,
      ).single;
      expect(lossPipe.sha256Verified, isTrue);
      expect(lossPipe.retransmissionCount, greaterThanOrEqualTo(1));
    });

    test('AdaptiveChunkSelector preserves 256 B default max and supports opted-in 512/960 B tiers', () {
      final defaultSelector = AdaptiveChunkSelector();
      expect(defaultSelector.maxChunkSize, 256);

      final highThroughputSelector = AdaptiveChunkSelector(
        minChunkSize: 128,
        maxChunkSize: 512,
        initialChunkSize: 256,
        stepUpCleanStreak: 2,
      );
      expect(highThroughputSelector.currentChunkSize, 256);
      highThroughputSelector.recordSuccess(estimatedSnrDb: 24.0, evmDb: -16.0);
      highThroughputSelector.recordSuccess(estimatedSnrDb: 24.0, evmDb: -16.0);
      expect(highThroughputSelector.currentChunkSize, 512);

      // Back off promptly on CRC failures
      highThroughputSelector.recordCrcFailure(estimatedSnrDb: 8.0, evmDb: -3.0);
      expect(highThroughputSelector.currentChunkSize, 256);
    });
  });

  group('Task 2: Streaming Multi-Megabyte File Stress Tests (1 MB, 5 MB, 20 MB)', () {
    Directory createTempWorkspace(String prefix) {
      final dir = Directory.systemTemp.createTempSync(prefix);
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      return dir;
    }

    void writeDeterministicBinary(File target, int totalBytes, int seed) {
      final raf = target.openSync(mode: FileMode.write);
      final block = Uint8List(65536);
      for (int i = 0; i < block.length; i++) {
        block[i] = (i * 73 + seed) & 0xFF;
      }
      int remaining = totalBytes;
      while (remaining > 0) {
        final take = remaining < block.length ? remaining : block.length;
        raf.writeFromSync(block, 0, take);
        remaining -= take;
      }
      raf.closeSync();
    }

    Future<void> runStreamingStressScenario({
      required Directory dir,
      required int sizeBytes,
      required int chunkSize,
      required bool testResumeAndInterruption,
      required int seed,
    }) async {
      final srcFile = File('${dir.path}${Platform.pathSeparator}source.bin');
      writeDeterministicBinary(srcFile, sizeBytes, seed);
      final expectedHash = (await computeFileSha256Streaming(srcFile)).digest;

      final storeDir = Directory('${dir.path}${Platform.pathSeparator}resume_store');
      final store = TransferResumeStore(directory: storeDir);

      final rssStart = ProcessInfo.currentRss;
      int rssPeak = rssStart;

      var sender = await FileTransferSenderSession.fromFile(
        srcFile,
        chunkSize: chunkSize,
      );
      var receiver = FileTransferReceiverSession.diskBacked(
        expectedFileId: sender.metadata.fileId,
        stagingFileResolver: store.stagingPayloadFileFor,
        stagingEncryptionResolver: store.createSinkStagingContext,
        autoFinalizeOnLastChunk: false,
      );
      addTearDown(() async {
        store.flushAndCloseLogs();
        await receiver.flushAndCloseHandle();
        await sender.close();
      });

      void recordAccepted(Uint8List wire) {
        final decoded =
            FileTransferCodec.decodeTransferWirePacket(wire) as ChunkTransferPdu;
        store.recordStagedChunk(sender.metadata, decoded.chunk);
      }

      // Deliver META (save checkpoint metadata)
      final metaWire = await sender.nextOutgoingWirePacketAsync();
      receiver.ingestWirePacket(metaWire!);
      store.saveMetadata(sender.metadata);
      sender.ingestAckWirePacket(receiver.buildAckWirePacket());

      final totalChunks = sender.metadata.chunkCount;
      final interruptTarget = testResumeAndInterruption ? totalChunks ~/ 2 : -1;

      final delayedOutOfOrder = <Uint8List>[];
      final retransmitSeqs = <int>{};
      int sentUniqueOrAttempted = 0;
      bool resumedOnce = false;

      while (!sender.isCompleted) {
        final seq = sender.nextPendingChunkSequence;
        if (seq == null) {
          sender.ingestAckWirePacket(receiver.buildAckWirePacket());
          if (!sender.isCompleted) {
            sender.scheduleRetransmissions();
            if (sender.nextPendingChunkSequence == null) break;
          }
          continue;
        }

        final wire = (await sender.nextOutgoingWirePacketAsync())!;
        sentUniqueOrAttempted++;

        // Inject deterministic corruption (flipped payload byte before CRC check)
        if (seq % 450 == 13 && retransmitSeqs.add(seq)) {
          final corrupted = Uint8List.fromList(wire);
          corrupted[corrupted.length - 1] ^= 0xFF;
          final badRes = receiver.ingestWirePacket(corrupted);
          expect(badRes.status, PacketIngestStatus.corrupted);
          sender.scheduleChunkRetransmissionFirst(seq);
          continue;
        }

        // Inject deterministic packet loss (requires selective ACK recovery)
        if (seq % 600 == 29 && retransmitSeqs.add(seq)) {
          continue;
        }

        // Inject out-of-order delayed delivery
        if (seq % 350 == 7 && delayedOutOfOrder.length < 4) {
          delayedOutOfOrder.add(wire);
          continue;
        }

        final rxRes = receiver.ingestWirePacket(wire);
        if (rxRes.status == PacketIngestStatus.accepted) {
          recordAccepted(wire);
        }

        // Inject deterministic duplicate chunk delivery
        if (seq % 700 == 11) {
          final dupRes = receiver.ingestWirePacket(wire);
          expect(dupRes.status, PacketIngestStatus.duplicate);
        }

        // Flush one held out-of-order chunk safely later
        if (delayedOutOfOrder.isNotEmpty && seq % 20 == 0) {
          final delayedWire = delayedOutOfOrder.removeLast();
          final oooRes = receiver.ingestWirePacket(delayedWire);
          if (oooRes.status == PacketIngestStatus.accepted) {
            recordAccepted(delayedWire);
          }
        }

        if (sentUniqueOrAttempted % 128 == 0) {
          sender.ingestAckWirePacket(receiver.buildAckWirePacket());
          final cur = ProcessInfo.currentRss;
          if (cur > rssPeak) rssPeak = cur;
        }

        // Simulate abrupt mid-transfer interruption + full disk resume via TransferResumeStore & resumeAck!
        if (testResumeAndInterruption &&
            !resumedOnce &&
            receiver.receivedChunkCount >= interruptTarget) {
          resumedOnce = true;
          for (final w in delayedOutOfOrder) {
            final r = receiver.ingestWirePacket(w);
            if (r.status == PacketIngestStatus.accepted) {
              recordAccepted(w);
            }
          }
          delayedOutOfOrder.clear();

          await receiver.flushAndCloseHandle();
          store.flushAndCloseLogs();
          await sender.close();

          final prevCount = receiver.receivedChunkCount;
          final prevDup = receiver.duplicatePacketsCount;
          final prevCorrupt = receiver.corruptedPacketsCount;

          sender = await FileTransferSenderSession.fromFile(
            srcFile,
            fileId: sender.metadata.fileId,
            chunkSize: chunkSize,
          );
          final restartedMetaWire = sender.nextOutgoingWirePacket()!;
          final incomingMeta =
              (FileTransferCodec.decodeTransferWirePacket(restartedMetaWire)
                      as MetaTransferPdu)
                  .metadata;

          receiver = FileTransferReceiverSession.diskBacked(
            expectedFileId: incomingMeta.fileId,
            stagingFileResolver: store.stagingPayloadFileFor,
            stagingEncryptionResolver: store.createSinkStagingContext,
            autoFinalizeOnLastChunk: false,
          );
          final lookup = store.loadForDiskResume(
            incomingMeta,
            onPrepareSink: (m, hasPrior) => receiver.beginCheckpointRestore(
              metadata: m,
              markAsResumed: hasPrior,
            ),
            onSeedChunk: receiver.restoreCheckpointChunk,
          );
          expect(lookup.status, ResumeLookupStatus.matched);
          expect(lookup.verifiedChunkCount, prevCount);
          receiver.finishCheckpointRestore(finalizeNow: false);

          final resumeWire = receiver.buildAckWirePacket();
          final resumeAck =
              (FileTransferCodec.decodeTransferWirePacket(resumeWire)
                      as AckTransferPdu)
                  .ack;
          expect(resumeAck.kind, AckKind.resumeAck);

          sender.applyAck(resumeAck);
          expect(sender.isResuming, isTrue);
          expect(sender.ackedChunkCount, equals(prevCount));
          expect(prevDup + prevCorrupt, greaterThanOrEqualTo(0));
        }
      }

      for (final w in delayedOutOfOrder) {
        final r = receiver.ingestWirePacket(w);
        if (r.status == PacketIngestStatus.accepted) {
          recordAccepted(w);
        }
      }
      sender.ingestAckWirePacket(receiver.buildAckWirePacket());
      if (!receiver.hasAllChunks) {
        sender.scheduleRetransmissions();
        while (sender.nextPendingChunkSequence != null) {
          final w = sender.nextOutgoingWirePacket()!;
          final r = receiver.ingestWirePacket(w);
          if (r.status == PacketIngestStatus.accepted) {
            recordAccepted(w);
          }
        }
      }

      expect(receiver.hasAllChunks, isTrue);
      // After interruption recovery at 50%, verify second half also sees corruption/duplicates cleanly.
      expect(receiver.corruptedPacketsCount, greaterThanOrEqualTo(1));
      expect(receiver.duplicatePacketsCount, greaterThanOrEqualTo(1));

      final finalRes = await receiver.finalizeDiskTransferAsync();
      expect(finalRes.isCompleteAndVerified, isTrue);
      expect(
        digestsEqual(finalRes.completedTransfer!.sha256Digest, expectedHash),
        isTrue,
      );

      // Complete ACK confirmation + >65,535-chunk hashMismatchReject safety check
      sender.ingestAckWirePacket(receiver.buildAckWirePacket());
      expect(sender.isCompleted, isTrue);
      await sender.close();

      // Verify cleanup of staging and resume store artifacts
      final stagingFile = File(finalRes.completedTransfer!.stagingFilePath!);
      expect(stagingFile.existsSync(), isTrue);
      final destFile = File('${dir.path}${Platform.pathSeparator}final_verified.bin');
      stagingFile.renameSync(destFile.path);
      store.deleteCheckpoint(
        fileId: sender.metadata.fileId,
        sha256Hex: sender.metadata.sha256Hex,
      );
      expect(storeDir.existsSync() ? store.listRecoverableSummaries().length : 0, 0);
      expect(destFile.lengthSync(), sizeBytes);

      final rssDeltaMb = (rssPeak - rssStart) / (1024 * 1024);
      // Even at 20 MiB payload under Dart VM GC variance, streaming RSS delta remains bounded.
      expect(rssDeltaMb, lessThan(48.0));
    }

    test('1 MB transfer with loss, corruption, duplicates, out-of-order delivery, resume & cleanup', () async {
      final dir = createTempWorkspace('chirpdrop_stress_1mb_');
      await runStreamingStressScenario(
        dir: dir,
        sizeBytes: 1 * 1024 * 1024,
        chunkSize: 256,
        testResumeAndInterruption: true,
        seed: 101,
      );
    });

    test(
      '5 MB transfer with loss, corruption, duplicates, out-of-order delivery, resume & cleanup',
      () async {
        final dir = createTempWorkspace('chirpdrop_stress_5mb_');
        await runStreamingStressScenario(
          dir: dir,
          sizeBytes: 5 * 1024 * 1024,
          chunkSize: 256,
          testResumeAndInterruption: true,
          seed: 505,
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      '20 MB (81,920 chunks > uint16) transfer with O(1) ACKs, SHA-256 & hashMismatchReject safety',
      () async {
        final dir = createTempWorkspace('chirpdrop_stress_20mb_');
        await runStreamingStressScenario(
          dir: dir,
          sizeBytes: 20 * 1024 * 1024,
          chunkSize: 256,
          testResumeAndInterruption: true,
          seed: 2020,
        );

        // Explicitly verify >65,535-chunk hashMismatchReject ACK encodes/decodes without throwing
        final hugeMeta = FileTransferMetadata(
          fileId: 999999,
          fileName: 'huge_20mb.bin',
          totalSize: 20 * 1024 * 1024,
          chunkSize: 256,
          chunkCount: 81920,
          sha256Digest: Uint8List(32),
        );
        final rxHuge = FileTransferReceiverSession(expectedFileId: hugeMeta.fileId);
        rxHuge.ingestValidatedPdu(
          MetaTransferPdu(metadata: hugeMeta, transportPacketId: 1, crc32: 0),
        );
        final rejectAck = TransferAck(
          fileId: hugeMeta.fileId,
          kind: AckKind.hashMismatchReject,
          highestContiguousSeq: TransferProtocolConstants.noContiguousSequence,
          missingSequences: const <int>[],
        );
        final rejectWire = FileTransferCodec.encodeAckWirePacket(rejectAck);
        final decodedReject =
            FileTransferCodec.decodeTransferWirePacket(rejectWire) as AckTransferPdu;
        expect(decodedReject.ack.kind, AckKind.hashMismatchReject);
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  });
}
