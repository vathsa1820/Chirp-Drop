import 'dart:io';

import 'package:chirpdrop/services/modem/channel_simulator.dart';
import 'package:chirpdrop/services/modem/ofdm_channel_benchmark.dart';

Future<void> main() async {
  const seed = 20261213;
  final benchmark = OfdmChannelBenchmark(masterSeed: seed);

  // Extended AWGN down to -4 dB
  final awgnLow = <ChannelSimulationConfig>[
    for (final snr in const [4.0, 2.0, 1.0, 0.0, -1.0, -2.0, -4.0])
      ChannelSimulationConfig(
        name: 'awgn_${snr.toStringAsFixed(0)}dB',
        snrDb: snr,
        leadingOffsetSamples: 512,
        seed: seed + snr.round() * 17 + 1000,
      ),
  ];

  // Severe multipath + lower SNR + late delay beyond 960
  final hardMp = <ChannelSimulationConfig>[
    const ChannelSimulationConfig(
      name: 'mp_notch_21_0.98_6dB',
      snrDb: 6.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 21, gain: 0.98)],
      leadingOffsetSamples: 512,
      seed: seed + 300,
    ),
    const ChannelSimulationConfig(
      name: 'mp_notch_21_0.98_4dB',
      snrDb: 4.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 21, gain: 0.98)],
      leadingOffsetSamples: 512,
      seed: seed + 310,
    ),
    const ChannelSimulationConfig(
      name: 'mp_comb_480_0.95_6dB',
      snrDb: 6.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 480, gain: -0.95)],
      leadingOffsetSamples: 512,
      seed: seed + 400,
    ),
    const ChannelSimulationConfig(
      name: 'mp_comb_480_0.95_4dB',
      snrDb: 4.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 480, gain: -0.95)],
      leadingOffsetSamples: 512,
      seed: seed + 410,
    ),
    const ChannelSimulationConfig(
      name: 'mp_6tap_6dB_cfo4',
      snrDb: 6.0,
      cfoHz: 4.0,
      multipathTaps: [
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 35, gain: -0.55),
        MultipathTap(delaySamples: 170, gain: 0.60),
        MultipathTap(delaySamples: 390, gain: -0.50),
        MultipathTap(delaySamples: 620, gain: 0.45),
        MultipathTap(delaySamples: 820, gain: -0.35),
      ],
      leadingOffsetSamples: 512,
      seed: seed + 500,
    ),
    const ChannelSimulationConfig(
      name: 'mp_6tap_4dB_cfo4',
      snrDb: 4.0,
      cfoHz: 4.0,
      multipathTaps: [
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 35, gain: -0.55),
        MultipathTap(delaySamples: 170, gain: 0.60),
        MultipathTap(delaySamples: 390, gain: -0.50),
        MultipathTap(delaySamples: 620, gain: 0.45),
        MultipathTap(delaySamples: 820, gain: -0.35),
      ],
      leadingOffsetSamples: 512,
      seed: seed + 510,
    ),
    const ChannelSimulationConfig(
      name: 'mp_echo_5x_500_12dB',
      snrDb: 12.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 0.20), MultipathTap(delaySamples: 500, gain: 1.0)],
      leadingOffsetSamples: 512,
      seed: seed + 600,
    ),
    const ChannelSimulationConfig(
      name: 'mp_delay_1050_0.8_16dB',
      snrDb: 16.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 1050, gain: 0.8)],
      leadingOffsetSamples: 512,
      seed: seed + 700,
    ),
  ];

  void show(String title, OfdmBenchmarkSuiteReport s) {
    stdout.writeln('=== $title (5 trials, 32B) ===');
    for (final c in s.conditions) {
      final m = c.measured;
      final e = c.estimated;
      stdout.writeln(
        '${c.config.name.padRight(24)} | PDR=${(m.packetDeliveryRatio * 100).toStringAsFixed(0).padLeft(3)}% '
        '| SyncF=${m.syncFailures} LtfF=${m.ltfChannelFailures} PayF=${m.payloadSymbolFailures} CRCF=${m.crcFailures} '
        '| RawBER=${e.estimatedRawCodedBer?.toStringAsFixed(5) ?? "n/a"} | PilotFB=${e.pilotFallbackUsedCount}',
      );
      for (final f in c.trials.where((t) => !t.delivered).take(2)) {
        stdout.writeln('   fail[${f.trialIndex}] ${f.failureStage?.name}: ${f.failureMessage}');
      }
    }
    stdout.writeln();
  }

  show('Deep AWGN Threshold Probe', benchmark.runSuite(conditions: awgnLow, trialsPerCondition: 5, payloadBytes: 32));
  show('Low-SNR Severe Multipath Probe', benchmark.runSuite(conditions: hardMp, trialsPerCondition: 5, payloadBytes: 32));
}
