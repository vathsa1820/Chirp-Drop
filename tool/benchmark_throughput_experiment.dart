import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/ofdm_integrated_modem.dart';
import 'package:chirpdrop/services/transfer/experimental_pipelined_transfer.dart';

Future<void> main() async {
  final modem = OfdmIntegratedModem();
  final payload = Uint8List.fromList(
    List<int>.generate(4096, (i) => (i * 41 + 7) & 0xFF),
  );
  final expBench = ExperimentalWindowedTransferBenchmark(modem: modem);

  stdout.writeln('=== EXPERIMENT A: Stop-and-Wait (W=1) vs Batch-ACK Selective Repeat (W=4, W=8) (4096 B, 0% Loss) ===');
  stdout.writeln('ChunkB | W=1 (Goodput / ACKs / Time) | W=4 (Goodput / ACKs / Time) | W=8 (Goodput / ACKs / Time)');
  for (final size in const [64, 128, 256, 512, 960]) {
    final w1 = expBench.run(payload: payload, chunkSize: size, windowSize: 1);
    final w4 = expBench.run(payload: payload, chunkSize: size, windowSize: 4);
    final w8 = expBench.run(payload: payload, chunkSize: size, windowSize: 8);
    String fmt(WindowedBenchmarkResult r) =>
        '${r.effectiveGoodputBytesPerSecond.toStringAsFixed(1).padLeft(5)} B/s / ${r.ackPacketsSent.toString().padLeft(2)} / ${r.acousticDurationSeconds.toStringAsFixed(1).padLeft(5)}s';
    stdout.writeln(
      '${size.toString().padLeft(6)} | ${fmt(w1)} | ${fmt(w4)} | ${fmt(w8)}',
    );
  }

  stdout.writeln('\n=== EXPERIMENT B: Batch-ACK Selective Repeat under 10% Synthetic Drops (4096 B) ===');
  for (final size in const [128, 256, 512]) {
    for (final w in const [1, 4, 8]) {
      final res = expBench.run(
        payload: payload,
        chunkSize: size,
        windowSize: w,
        dropDataPacketIf: (txIdx, isMeta, seq) => txIdx % 10 == 3,
      );
      stdout.writeln(
        'chunk=${size.toString().padLeft(3)}B W=$w: sha=${res.sha256Verified} pkts=${res.totalPacketsSent} retries=${res.retransmissionCount} '
        'ACKs=${res.ackPacketsSent} PDR=${(res.decodingSuccessRate * 100).toStringAsFixed(1)}% goodput=${res.effectiveGoodputBytesPerSecond.toStringAsFixed(1)} B/s',
      );
    }
  }
}
