import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/ofdm_config.dart';
import 'package:chirpdrop/services/modem/ofdm_integrated_modem.dart';
import 'package:chirpdrop/services/transfer/chunk_size_benchmark.dart';
import 'package:chirpdrop/services/transfer/file_transfer_codec.dart';
import 'package:chirpdrop/services/transfer/file_transfer_session.dart';
import 'package:chirpdrop/services/transfer/transfer_models.dart';

Future<void> main() async {
  final modem = OfdmIntegratedModem();
  final payload2k = Uint8List.fromList(
    List<int>.generate(2048, (i) => (i * 37 + 11) & 0xFF),
  );

  stdout.writeln('=== BASELINE 1: Acoustic Chunk Size Sweep (2048 B, Stop-and-Wait ARQ, 0% Loss) ===');
  stdout.writeln('ChunkB | Chunks | TxPkts | Symbols | EncodeMs | AckWaitMs | Airtime(s) | Goodput(B/s)');
  final baseBench = ChunkSizeBenchmark(modem: modem).run(
    payload: payload2k,
    chunkSizes: const [32, 64, 128, 256, 512, 960],
  );
  for (final r in baseBench) {
    stdout.writeln(
      '${r.chunkSize.toString().padLeft(6)} | '
      '${r.chunkCount.toString().padLeft(6)} | '
      '${r.totalPacketsSent.toString().padLeft(6)} | '
      '${r.totalOfdmSymbols.toString().padLeft(7)} | '
      '${r.encodingDurationMs.toStringAsFixed(1).padLeft(8)} | '
      '${r.ackWaitDurationMs.toStringAsFixed(1).padLeft(9)} | '
      '${r.acousticPlaybackDurationSeconds.toStringAsFixed(2).padLeft(10)} | '
      '${r.effectiveGoodputBytesPerSecond.toStringAsFixed(2).padLeft(12)}',
    );
  }

  stdout.writeln('\n=== BASELINE 2: Stop-and-Wait ARQ under 10% Synthetic Packet Drops (2048 B) ===');
  for (final size in const [32, 128, 256, 512]) {
    final res = ChunkSizeBenchmark(modem: modem).run(
      payload: payload2k,
      chunkSizes: [size],
      dropDataPacketIf: (txIdx, isMeta, seq) => txIdx % 10 == 3,
    ).single;
    stdout.writeln(
      'chunk=${size.toString().padLeft(3)}B: pkts=${res.totalPacketsSent}, retries=${res.retransmissionCount}, '
      'PDR=${(res.decodingSuccessRate * 100).toStringAsFixed(1)}%, goodput=${res.effectiveGoodputBytesPerSecond.toStringAsFixed(2)} B/s, '
      'retryOverhead=${res.retransmissionOverheadSeconds.toStringAsFixed(2)}s',
    );
  }

  stdout.writeln('\n=== BASELINE 3: Protocol Bookkeeping Scaling (1 MB, 5 MB disk-backed chunking @ 512 B) ===');
  final tmpDir = Directory(r'E:\flutter_temp\bench_baseline_stress')
    ..createSync(recursive: true);
  try {
    for (final mb in const [1, 5]) {
      final sizeBytes = mb * 1024 * 1024;
      final srcFile = File('${tmpDir.path}\\src_${mb}mb.bin');
      final raf = srcFile.openSync(mode: FileMode.write);
      final block = Uint8List.fromList(List<int>.generate(65536, (i) => (i * 19 + 3) & 0xFF));
      int written = 0;
      while (written < sizeBytes) {
        final take = (sizeBytes - written) < block.length ? (sizeBytes - written) : block.length;
        raf.writeFromSync(block, 0, take);
        written += take;
      }
      raf.closeSync();

      final rssStart = ProcessInfo.currentRss;
      final sw = Stopwatch()..start();
      final sender = await FileTransferSenderSession.fromFile(
        srcFile,
        chunkSize: 512,
      );
      final stageFile = File('${tmpDir.path}\\stage_${mb}mb.part');
      final receiver = FileTransferReceiverSession.diskBacked(
        stagingFileResolver: (_) => stageFile,
        autoFinalizeOnLastChunk: false,
      );

      final metaWire = await sender.nextOutgoingWirePacketAsync();
      receiver.ingestWirePacket(metaWire!);
      sender.ingestAckWirePacket(receiver.buildAckWirePacket());

      int count = 0;
      int maxRss = ProcessInfo.currentRss;
      while (!sender.isCompleted) {
        final chunkWire = await sender.nextOutgoingWirePacketAsync();
        if (chunkWire == null) break;
        receiver.ingestWirePacket(chunkWire);
        // Batch-simulate ARQ ACKs every 256 chunks here ONLY to avoid waiting minutes on baseline O(N^2) per-chunk scan;
        // measure exact cost of 100 per-chunk selectiveAck calls separately below.
        count++;
        if (count % 256 == 0 || count == sender.metadata.chunkCount) {
          sender.ingestAckWirePacket(receiver.buildAckWirePacket());
          final rssNow = ProcessInfo.currentRss;
          if (rssNow > maxRss) maxRss = rssNow;
        }
      }
      final finalRes = await receiver.finalizeDiskTransferAsync();
      sender.ingestAckWirePacket(receiver.buildAckWirePacket());
      await sender.close();
      sw.stop();

      stdout.writeln(
        '${mb}MB (512B chunks, ${sender.metadata.chunkCount} chunks): '
        'elapsed=${sw.elapsedMilliseconds}ms, shaOK=${finalRes.isCompleteAndVerified}, '
        'rssStart=${(rssStart / (1024 * 1024)).toStringAsFixed(1)}MB, '
        'rssPeak=${(maxRss / (1024 * 1024)).toStringAsFixed(1)}MB',
      );
      if (stageFile.existsSync()) stageFile.deleteSync();
      if (srcFile.existsSync()) srcFile.deleteSync();
    }

    // Also measure raw encodeFrame CPU speed for 20 chunks of 256 B
    final encSw = Stopwatch()..start();
    final chunkPdu = await _createTempChunk(tmpDir);
    final rawChunkPayload = Uint8List.fromList(List<int>.generate(256, (i) => i & 0xFF));
    final samplePduBytes = FileTransferCodec.encodeChunkWirePacket(chunkPdu).sublist(12);
    for (int i = 0; i < 20; i++) {
      modem.encodeFrame(samplePduBytes);
    }
    encSw.stop();
    stdout.writeln(
      '\nBASELINE 4: encodeFrame(256B chunk, ${rawChunkPayload.length}B) x 20 avg = ${(encSw.elapsedMilliseconds / 20.0).toStringAsFixed(2)} ms '
      '(${OfdmConfig.sampleRate} Hz mono)',
    );

    // Measure per-chunk selectiveAck bookkeeping cost at 20,000 chunks (first 500 ACKs)
    final bigFile = File('${tmpDir.path}\\ack_scale.bin')..writeAsBytesSync(Uint8List(20000 * 256));
    final bigSender = await FileTransferSenderSession.fromFile(bigFile, chunkSize: 256);
    final bigStage = File('${tmpDir.path}\\ack_scale.part');
    final bigRx = FileTransferReceiverSession.diskBacked(
      stagingFileResolver: (_) => bigStage,
      autoFinalizeOnLastChunk: false,
    );
    bigRx.ingestWirePacket(bigSender.nextOutgoingWirePacket()!);
    bigSender.ingestAckWirePacket(bigRx.buildAckWirePacket());
    final ackSw = Stopwatch()..start();
    for (int i = 0; i < 300; i++) {
      bigRx.ingestWirePacket(bigSender.nextOutgoingWirePacket()!);
      bigSender.ingestAckWirePacket(bigRx.buildAckWirePacket());
    }
    ackSw.stop();
    await bigSender.close();
    await bigRx.discardStaging();
    bigFile.deleteSync();
    stdout.writeln(
      'BASELINE 5: 300 per-chunk Stop-and-Wait ACK rounds at 20,000 chunks (5 MB) = ${ackSw.elapsedMilliseconds} ms '
      '(${(ackSw.elapsedMilliseconds / 300.0).toStringAsFixed(2)} ms/ACK)',
    );
  } finally {
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  }
}

Future<FileChunk> _createTempChunk(Directory dir) async {
  final f = File('${dir.path}\\dummy.bin')..writeAsBytesSync(Uint8List(256));
  final s = await FileTransferSenderSession.fromFile(f, chunkSize: 256);
  await s.nextOutgoingWirePacketAsync(); // skip meta
  final chunkWire = await s.nextOutgoingWirePacketAsync();
  await s.close();
  f.deleteSync();
  final pdu = FileTransferCodec.decodeTransferWirePacket(chunkWire!) as ChunkTransferPdu;
  return pdu.chunk;
}
