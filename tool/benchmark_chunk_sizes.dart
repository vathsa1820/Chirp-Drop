import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/transfer/chunk_size_benchmark.dart';

void _writeSection(
  StringBuffer sb,
  String title,
  List<ChunkSizeBenchmarkResult> results,
) {
  sb.writeln(title);
  sb.writeln(
    'Chunk(B) | Chunks | Syms | Encode(ms) | Acoustic(s) | AckWait(ms) | Retries | RetryTime(s) | DecodeRate | SHA256 | Goodput(B/s)',
  );
  for (final r in results) {
    sb.writeln(
      '${r.chunkSize.toString().padLeft(8)} | '
      '${r.chunkCount.toString().padLeft(6)} | '
      '${r.totalOfdmSymbols.toString().padLeft(4)} | '
      '${r.encodingDurationMs.toStringAsFixed(1).padLeft(10)} | '
      '${r.acousticPlaybackDurationSeconds.toStringAsFixed(2).padLeft(11)} | '
      '${r.ackWaitDurationMs.toStringAsFixed(1).padLeft(11)} | '
      '${r.retransmissionCount.toString().padLeft(7)} | '
      '${r.retransmissionOverheadSeconds.toStringAsFixed(2).padLeft(12)} | '
      '${(r.decodingSuccessRate * 100).toStringAsFixed(1).padLeft(9)}% | '
      '${r.sha256Verified ? "  PASS" : "  FAIL"} | '
      '${r.effectiveGoodputBytesPerSecond.toStringAsFixed(2).padLeft(12)}',
    );
  }
  sb.writeln();
}

void main() {
  final payload = Uint8List.fromList(
    List<int>.generate(512, (i) => (i * 41 + 13) & 0xFF),
  );

  const baselineBench = ChunkSizeBenchmark.baselineSilence();
  const optimizedBench = ChunkSizeBenchmark();

  final baselineClean = baselineBench.run(
    payload: payload,
    chunkSizes: const [32, 64, 128, 256],
    includeAckOverhead: true,
  );
  final optimizedClean = optimizedBench.run(
    payload: payload,
    chunkSizes: const [32, 64, 128, 256],
    includeAckOverhead: true,
  );
  final optimizedLossy = optimizedBench.run(
    payload: payload,
    chunkSizes: const [32, 64, 128, 256],
    dropDataPacketIf: (txIdx, isMeta, seq) => txIdx == 1,
    includeAckOverhead: true,
  );

  final sb = StringBuffer();
  sb.writeln(
    'NOTE: Synthetic OFDM waveform/ARQ benchmark only (does not measure live dual-PC acoustic channel performance).',
  );
  sb.writeln();
  _writeSection(
    sb,
    '=== Baseline Silence Guards (512 B: pre=0.60s, lead=0.30s, post=0.50s, ackPre=0.45s, ackPost=0.25s, guard=0.15s) ===',
    baselineClean,
  );
  _writeSection(
    sb,
    '=== Reduced Tail/Guard Silence (512 B: pre=0.60s, lead=0.30s, post=0.22s, ackPre=0.30s, ackPost=0.20s, guard=0.08s) ===',
    optimizedClean,
  );
  _writeSection(
    sb,
    '=== Reduced Tail/Guard Silence + 1 Injected Packet Drop Retransmission (512 B) ===',
    optimizedLossy,
  );

  File('chunk_size_benchmark_report.txt').writeAsStringSync(sb.toString());
  stdout.write(sb.toString());
}
