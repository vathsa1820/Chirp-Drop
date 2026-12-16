import 'dart:io';

import 'package:chirpdrop/services/modem/channel_simulator.dart';
import 'package:chirpdrop/services/modem/ofdm_channel_benchmark.dart';

Future<void> main() async {
  const cfoValues = <double>[
    -20.0,
    -18.0,
    -15.0,
    -12.5,
    -12.0,
    -11.5,
    -10.0,
    -8.0,
    -5.0,
    -2.5,
    0.0,
    2.5,
    5.0,
    8.0,
    10.0,
    11.5,
    12.0,
    12.5,
    15.0,
    18.0,
    20.0,
  ];

  final baselineBench = OfdmChannelBenchmark(
    masterSeed: 20261213,
    enableWideCfoFallback: false,
  );
  final wideCfoBench = OfdmChannelBenchmark(
    masterSeed: 20261213,
    enableWideCfoFallback: true,
  );

  final conditions = <ChannelSimulationConfig>[
    for (int i = 0; i < cfoValues.length; i++)
      ChannelSimulationConfig(
        name: 'cfo_${cfoValues[i].toStringAsFixed(1)}Hz',
        snrDb: 22.0,
        cfoHz: cfoValues[i],
        leadingOffsetSamples: 400,
        seed: 20261213 + i * 100,
      ),
  ];

  final baseReport = baselineBench.runSuite(
    conditions: conditions,
    trialsPerCondition: 3,
    payloadBytes: 32,
  );
  final wideReport = wideCfoBench.runSuite(
    conditions: conditions,
    trialsPerCondition: 3,
    payloadBytes: 32,
  );

  stdout.writeln(
    'Matched-Seed CFO Sweep (-20 Hz to +20 Hz, 22 dB AWGN, 3 trials/point, 32 B)',
  );
  stdout.writeln(
    'TrueCFO | Base(PDR/CRCF/EstCFO/EffBps)     | WideCfoFallback(PDR/CRCF/EstCFO/ResCFO/EffBps)',
  );
  for (int i = 0; i < conditions.length; i++) {
    final b = baseReport.conditions[i];
    final w = wideReport.conditions[i];
    final bStr =
        '${(b.measured.packetDeliveryRatio * 100).toStringAsFixed(0).padLeft(3)}%/'
        '${b.measured.crcFailures}/'
        '${(b.estimated.meanEstimatedCfoHz?.toStringAsFixed(2) ?? "n/a").padLeft(6)}/'
        '${b.measured.effectivePayloadBytesPerSecond.toStringAsFixed(1).padLeft(5)}';
    final wStr =
        '${(w.measured.packetDeliveryRatio * 100).toStringAsFixed(0).padLeft(3)}%/'
        '${w.measured.crcFailures}/'
        '${(w.estimated.meanEstimatedCfoHz?.toStringAsFixed(2) ?? "n/a").padLeft(6)}/'
        '${(w.estimated.meanEstimatedResidualCfoHz?.toStringAsFixed(4) ?? "n/a").padLeft(7)}/'
        '${w.measured.effectivePayloadBytesPerSecond.toStringAsFixed(1).padLeft(5)}';

    stdout.writeln(
      '${cfoValues[i].toStringAsFixed(1).padLeft(7)} | ${bStr.padRight(34)} | $wStr',
    );
  }
}
