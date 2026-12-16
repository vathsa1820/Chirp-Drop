import 'dart:io';

import 'package:chirpdrop/services/modem/channel_simulator.dart';
import 'package:chirpdrop/services/modem/ofdm_channel_benchmark.dart';

Future<void> main() async {
  const seed = 20261213;
  final benchmark = OfdmChannelBenchmark(masterSeed: seed);

  // 1. AWGN sweep: 25 dB down to 0 dB
  const snrLevels = <double>[25.0, 20.0, 15.0, 12.0, 10.0, 8.0, 6.0, 4.0, 2.0, 0.0];
  final awgnConditions = <ChannelSimulationConfig>[
    for (int i = 0; i < snrLevels.length; i++)
      ChannelSimulationConfig(
        name: 'awgn_${snrLevels[i].toStringAsFixed(0)}dB',
        snrDb: snrLevels[i],
        leadingOffsetSamples: 512,
        seed: seed + i * 100,
      ),
  ];

  // 2. Diverse multipath sweep (constructive, destructive, notches, strong echoes, long delays)
  final multipathConditions = <ChannelSimulationConfig>[
    const ChannelSimulationConfig(
      name: 'mp_mild_240_0.3',
      snrDb: 18.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 240, gain: 0.3)],
      leadingOffsetSamples: 512,
      seed: seed + 2000,
    ),
    const ChannelSimulationConfig(
      name: 'mp_destructive_20_0.95',
      snrDb: 18.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 20, gain: -0.95)],
      leadingOffsetSamples: 512,
      seed: seed + 2100,
    ),
    const ChannelSimulationConfig(
      name: 'mp_deep_notch_21_0.98',
      snrDb: 18.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 21, gain: 0.98)],
      leadingOffsetSamples: 512,
      seed: seed + 2200,
    ),
    const ChannelSimulationConfig(
      name: 'mp_comb_480_0.85',
      snrDb: 18.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 480, gain: 0.85)],
      leadingOffsetSamples: 512,
      seed: seed + 2300,
    ),
    const ChannelSimulationConfig(
      name: 'mp_echo_stronger_0.7_1.0',
      snrDb: 18.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 0.7), MultipathTap(delaySamples: 320, gain: 1.0)],
      leadingOffsetSamples: 512,
      seed: seed + 2400,
    ),
    const ChannelSimulationConfig(
      name: 'mp_delay_720_0.8',
      snrDb: 18.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 720, gain: 0.8)],
      leadingOffsetSamples: 512,
      seed: seed + 2500,
    ),
    const ChannelSimulationConfig(
      name: 'mp_near_cp_940_0.65',
      snrDb: 18.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 940, gain: 0.65)],
      leadingOffsetSamples: 512,
      seed: seed + 2600,
    ),
    const ChannelSimulationConfig(
      name: 'mp_near_cp_980_0.65',
      snrDb: 18.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 980, gain: 0.65)],
      leadingOffsetSamples: 512,
      seed: seed + 2700,
    ),
    const ChannelSimulationConfig(
      name: 'mp_5tap_dense_low_snr',
      snrDb: 12.0,
      cfoHz: 4.0,
      multipathTaps: [
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 48, gain: -0.45),
        MultipathTap(delaySamples: 192, gain: 0.55),
        MultipathTap(delaySamples: 480, gain: -0.50),
        MultipathTap(delaySamples: 720, gain: 0.40),
      ],
      leadingOffsetSamples: 512,
      seed: seed + 2800,
    ),
  ];

  void printReport(String title, OfdmBenchmarkSuiteReport suite) {
    stdout.writeln('=== $title (trials=${suite.trialsPerCondition}, 32B) ===');
    stdout.writeln(
      'Condition                | TrueSNR | EstSNR |  PDR | SyncF | LtfF | PayF | CRCF | RawBER(est) | EffBps',
    );
    for (final c in suite.conditions) {
      final m = c.measured;
      final e = c.estimated;
      stdout.writeln(
        '${c.config.name.padRight(24)} | '
        '${(m.meanTrueChannelSnrDb?.toStringAsFixed(1) ?? "n/a").padLeft(7)} | '
        '${(e.meanEstimatedSnrDb?.toStringAsFixed(1) ?? "n/a").padLeft(6)} | '
        '${(m.packetDeliveryRatio * 100).toStringAsFixed(0).padLeft(3)}% | '
        '${m.syncFailures.toString().padLeft(5)} | '
        '${m.ltfChannelFailures.toString().padLeft(4)} | '
        '${m.payloadSymbolFailures.toString().padLeft(4)} | '
        '${m.crcFailures.toString().padLeft(4)} | '
        '${(e.estimatedRawCodedBer?.toStringAsFixed(5) ?? "n/a").padLeft(11)} | '
        '${m.effectivePayloadBytesPerSecond.toStringAsFixed(1).padLeft(6)}',
      );
      for (final t in c.trials.where((x) => !x.delivered).take(2)) {
        stdout.writeln('   fail[${t.trialIndex}] stage=${t.failureStage?.name}: ${t.failureMessage}');
      }
    }
    stdout.writeln();
  }

  final awgnSuite = benchmark.runSuite(conditions: awgnConditions, trialsPerCondition: 5, payloadBytes: 32);
  final mpSuite = benchmark.runSuite(conditions: multipathConditions, trialsPerCondition: 5, payloadBytes: 32);
  printReport('AWGN Sweep (25 -> 0 dB)', awgnSuite);
  printReport('Multipath Robustness Sweep', mpSuite);
}
