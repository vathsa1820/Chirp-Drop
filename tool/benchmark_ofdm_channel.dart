import 'dart:io';

import 'package:chirpdrop/services/modem/ofdm_channel_benchmark.dart';

Future<void> main(List<String> args) async {
  int trials = 5;
  int payloadBytes = 32;
  int seed = 20261213;
  Directory outDir = Directory('E:${Platform.pathSeparator}flutter_temp');

  for (int i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--trials' && i + 1 < args.length) {
      trials = int.parse(args[++i]);
    } else if (arg == '--payload-bytes' && i + 1 < args.length) {
      payloadBytes = int.parse(args[++i]);
    } else if (arg == '--seed' && i + 1 < args.length) {
      seed = int.parse(args[++i]);
    } else if (arg == '--out-dir' && i + 1 < args.length) {
      outDir = Directory(args[++i]);
    }
  }

  final benchmark = OfdmChannelBenchmark(masterSeed: seed);
  final report = benchmark.runSuite(
    trialsPerCondition: trials,
    payloadBytes: payloadBytes,
  );

  final files = await report.writeReports(outDir);

  stdout.writeln(
    'ChirpDrop 2.0 OFDM Software Channel Quality Benchmark '
    '(trials=$trials, payload=${payloadBytes}B, seed=$seed)',
  );
  stdout.writeln(
    'NOTE: Simulated via DeterministicChannelSimulator (NOT physical acoustic hardware).',
  );
  stdout.writeln();
  stdout.writeln(
    'Condition                |   TrueSNR |  EstSNR |  PDR | SyncF | CRCF | RawBER(est) | EffBps',
  );
  for (final c in report.conditions) {
    final m = c.measured;
    final e = c.estimated;
    final trueSnr = m.meanTrueChannelSnrDb?.toStringAsFixed(1) ?? 'noiseless';
    final estSnr = e.meanEstimatedSnrDb != null
        ? e.meanEstimatedSnrDb!.toStringAsFixed(1)
        : (e.infiniteSnrSampleCount > 0 ? 'Inf' : 'n/a');
    final rawBer = e.estimatedRawCodedBer != null
        ? e.estimatedRawCodedBer!.toStringAsFixed(5)
        : 'n/a';
    stdout.writeln(
      '${c.config.name.padRight(24)} | '
      '${trueSnr.padLeft(9)} | '
      '${estSnr.padLeft(7)} | '
      '${(m.packetDeliveryRatio * 100).toStringAsFixed(0).padLeft(3)}% | '
      '${m.syncFailures.toString().padLeft(5)} | '
      '${m.crcFailures.toString().padLeft(4)} | '
      '${rawBer.padLeft(11)} | '
      '${m.effectivePayloadBytesPerSecond.toStringAsFixed(1).padLeft(6)}',
    );
  }
  stdout.writeln();
  stdout.writeln('JSON report: ${files.jsonFile.path}');
  stdout.writeln('CSV report:  ${files.csvFile.path}');
}
