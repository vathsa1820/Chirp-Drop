import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/ofdm_integrated_modem.dart';
import 'package:chirpdrop/services/transfer/chunk_size_benchmark.dart';
import 'package:chirpdrop/services/transfer/file_transfer_session.dart';
import 'package:chirpdrop/services/transfer/sha256.dart';

Future<void> main() async {
  final modem = OfdmIntegratedModem();
  final payload = Uint8List.fromList(
    List<int>.generate(4096, (i) => (i * 41 + 7) & 0xFF),
  );

  stdout.writeln('=== TASK 1: Acoustic Throughput Before vs After (4096 B, 0% and 10% drops) ===');
  stdout.writeln('ChunkB | SW-Base(B/s) | SW-Opt(B/s) | Pipe-W4(B/s) | Pipe-W8(B/s) | W8-10%Loss(B/s)');
  for (final size in const [32, 64, 128, 256, 512, 960]) {
    final baseSw = ChunkSizeBenchmark.baselineSilence(modem: modem).run(
      payload: payload,
      chunkSizes: [size],
    ).single;
    final optSw = ChunkSizeBenchmark(modem: modem).run(
      payload: payload,
      chunkSizes: [size],
    ).single;
    final pipe4 = ChunkSizeBenchmark(modem: modem, ackWindowSize: 4).run(
      payload: payload,
      chunkSizes: [size],
    ).single;
    final pipe8 = ChunkSizeBenchmark(modem: modem, ackWindowSize: 8).run(
      payload: payload,
      chunkSizes: [size],
    ).single;
    final pipe8Loss = ChunkSizeBenchmark(modem: modem, ackWindowSize: 8).run(
      payload: payload,
      chunkSizes: [size],
      dropDataPacketIf: (txIdx, isMeta, seq) => txIdx % 10 == 3,
    ).single;
    stdout.writeln(
      '${size.toString().padLeft(6)} | '
      '${baseSw.effectiveGoodputBytesPerSecond.toStringAsFixed(1).padLeft(12)} | '
      '${optSw.effectiveGoodputBytesPerSecond.toStringAsFixed(1).padLeft(11)} | '
      '${pipe4.effectiveGoodputBytesPerSecond.toStringAsFixed(1).padLeft(12)} | '
      '${pipe8.effectiveGoodputBytesPerSecond.toStringAsFixed(1).padLeft(12)} | '
      '${pipe8Loss.effectiveGoodputBytesPerSecond.toStringAsFixed(1).padLeft(15)}',
    );
  }

  stdout.writeln('\n=== TASK 2: Large-File Stress Benchmark (1 MB, 5 MB, 20 MB, 32 MB) ===');
  final tmpDir = Directory(r'E:\flutter_temp\bench_stress_large')
    ..createSync(recursive: true);
  try {
    final configs = <({int mb, int chunkSize, bool resumeTest})>[
      (mb: 1, chunkSize: 256, resumeTest: true),
      (mb: 5, chunkSize: 256, resumeTest: true),
      (mb: 20, chunkSize: 512, resumeTest: false),
      (mb: 20, chunkSize: 256, resumeTest: true),
      (mb: 32, chunkSize: 512, resumeTest: false),
    ];

    for (final cfg in configs) {
      final sizeBytes = cfg.mb * 1024 * 1024;
      final runDir = Directory('${tmpDir.path}\\run_${cfg.mb}mb_${cfg.chunkSize}')
        ..createSync(recursive: true);
      final srcFile = File('${runDir.path}\\src.bin');
      _writeDeterministicFile(srcFile, sizeBytes, seed: cfg.mb * 97 + cfg.chunkSize);

      final stageDir = Directory('${runDir.path}\\stage')..createSync(recursive: true);
      final rssBefore = ProcessInfo.currentRss;
      int rssPeak = rssBefore;
      final sw = Stopwatch()..start();

      var sender = await FileTransferSenderSession.fromFile(
        srcFile,
        chunkSize: cfg.chunkSize,
      );
      var receiver = FileTransferReceiverSession.diskBacked(
        expectedFileId: sender.metadata.fileId,
        stagingDirectory: stageDir,
        autoFinalizeOnLastChunk: false,
      );

      final metaWire = await sender.nextOutgoingWirePacketAsync();
      receiver.ingestWirePacket(metaWire!);
      sender.ingestAckWirePacket(receiver.buildAckWirePacket());

      final totalChunks = sender.metadata.chunkCount;
      final interruptAt = cfg.resumeTest ? totalChunks ~/ 2 : -1;
      int deliveredCount = 0;

      // Phase 1 (up to interruptAt if testing resume, else full transfer with loss/dup/out-of-order)
      final oooBuffer = <Uint8List>[];
      while (!sender.isCompleted) {
        final nextSeq = sender.nextPendingChunkSequence;
        if (nextSeq == null) {
          sender.ingestAckWirePacket(receiver.buildAckWirePacket());
          sender.scheduleRetransmissions();
          if (sender.nextPendingChunkSequence == null) break;
          continue;
        }
        final wire = (await sender.nextOutgoingWirePacketAsync())!;

        // Inject deterministic loss every 400th chunk
        if (nextSeq % 400 == 17 && sender.retransmissionCount == 0) {
          sender.scheduleChunkRetransmissionFirst(nextSeq);
          continue;
        }
        // Inject deterministic out-of-order swap every 500th chunk
        if (nextSeq % 500 == 10 && oooBuffer.length < 4) {
          oooBuffer.add(wire);
          continue;
        }

        receiver.ingestWirePacket(wire);
        // Occasionally test duplicate delivery
        if (nextSeq % 1000 == 5) {
          receiver.ingestWirePacket(wire);
        }
        if (oooBuffer.isNotEmpty) {
          final delayed = oooBuffer.removeLast();
          receiver.ingestWirePacket(delayed);
        }
        deliveredCount++;

        if (deliveredCount % 128 == 0) {
          sender.ingestAckWirePacket(receiver.buildAckWirePacket());
          final curRss = ProcessInfo.currentRss;
          if (curRss > rssPeak) rssPeak = curRss;
        }

        if (cfg.resumeTest && deliveredCount == interruptAt) {
          // Simulate abrupt interruption before final chunks and resume via bitmap
          for (final w in oooBuffer) {
            receiver.ingestWirePacket(w);
          }
          oooBuffer.clear();
          final resumeAck = receiver.buildResumeAck();
          await sender.close();

          sender = await FileTransferSenderSession.fromFile(
            srcFile,
            fileId: sender.metadata.fileId,
            chunkSize: cfg.chunkSize,
          );
          sender.nextOutgoingWirePacket(); // META
          sender.applyAck(resumeAck);
        }
      }

      for (final w in oooBuffer) {
        receiver.ingestWirePacket(w);
      }
      sender.ingestAckWirePacket(receiver.buildAckWirePacket());

      final fin = await receiver.finalizeDiskTransferAsync();
      sender.ingestAckWirePacket(receiver.buildAckWirePacket());
      await sender.close();
      final stagedPath = fin.completedTransfer!.stagingFilePath!;
      final finalOut = File('${runDir.path}\\verified.bin');
      File(stagedPath).renameSync(finalOut.path);
      sw.stop();

      final curRss = ProcessInfo.currentRss;
      if (curRss > rssPeak) rssPeak = curRss;
      final srcHash = (await computeFileSha256Streaming(srcFile)).digest;
      final shaMatch =
          fin.isCompleteAndVerified &&
          digestsEqual(srcHash, fin.completedTransfer!.sha256Digest);

      stdout.writeln(
        '${cfg.mb.toString().padLeft(2)}MB @ ${cfg.chunkSize}B '
        '(chunks=$totalChunks, resume=${cfg.resumeTest}): '
        'elapsed=${sw.elapsedMilliseconds}ms, shaMatch=$shaMatch, '
        'dups=${receiver.duplicatePacketsCount}, retries=${sender.retransmissionCount}, '
        'rssStart=${(rssBefore / (1024 * 1024)).toStringAsFixed(1)}MB, '
        'rssPeak=${(rssPeak / (1024 * 1024)).toStringAsFixed(1)}MB '
        '(delta=+${((rssPeak - rssBefore) / (1024 * 1024)).toStringAsFixed(1)}MB), '
        'cleanStaging=${!File(stagedPath).existsSync()}',
      );
      runDir.deleteSync(recursive: true);
    }
  } finally {
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  }
}

void _writeDeterministicFile(File file, int sizeBytes, {required int seed}) {
  final raf = file.openSync(mode: FileMode.write);
  final buf = Uint8List(65536);
  for (int i = 0; i < buf.length; i++) {
    buf[i] = (i * 131 + seed) & 0xFF;
  }
  int remaining = sizeBytes;
  while (remaining > 0) {
    final take = remaining < buf.length ? remaining : buf.length;
    raf.writeFromSync(buf, 0, take);
    remaining -= take;
  }
  raf.closeSync();
}
