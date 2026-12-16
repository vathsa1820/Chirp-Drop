import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/channel_quality_metrics.dart';
import 'package:chirpdrop/services/modem/channel_simulator.dart';
import 'package:chirpdrop/services/modem/experimental_robust_receiver.dart';
import 'package:chirpdrop/services/modem/ofdm_channel_benchmark.dart';
import 'package:chirpdrop/services/modem/ofdm_integrated_modem.dart';

Future<void> main() async {
  const seed = 20261213;
  const trials = 10;
  const payloadBytes = 32;

  final baseline = OfdmChannelBenchmark(
    masterSeed: seed,
    enableRobustNoiseFallback: false,
  );
  final encoder = OfdmIntegratedModem();
  const sim = DeterministicChannelSimulator();

  final candBpOnly = ExperimentalRobustOfdmReceiver(
    enableBandpassFrontEnd: true,
    enableAdaptiveInbandGate: true,
    enableCausalLtfDenoising: false,
    enableDecisionDirectedFallback: false,
  );
  final candBpCausal = ExperimentalRobustOfdmReceiver(
    enableBandpassFrontEnd: true,
    enableAdaptiveInbandGate: true,
    enableCausalLtfDenoising: true,
    enableDecisionDirectedFallback: false,
  );
  final candFull = ExperimentalRobustOfdmReceiver(
    enableBandpassFrontEnd: true,
    enableAdaptiveInbandGate: true,
    enableCausalLtfDenoising: true,
    enableDecisionDirectedFallback: true,
  );

  ChannelConditionReport runExp(
    ExperimentalRobustOfdmReceiver rx,
    ChannelSimulationConfig cfg,
  ) {
    final res = <OfdmPacketTrialResult>[];
    for (int t = 0; t < trials; t++) {
      final prng = DeterministicPrng(seed ^ (cfg.seed * 131) ^ (t * 977));
      final payload = Uint8List(payloadBytes);
      for (int i = 0; i < payloadBytes; i++) {
        payload[i] = prng.nextUint32() & 0xFF;
      }
      res.add(
        rx.measureSinglePacket(
          encoderModem: encoder,
          simulator: sim,
          config: cfg,
          payload: payload,
          packetId: 3000 + t,
          trialIndex: t,
        ),
      );
    }
    return ChannelQualityAggregator.aggregateCondition(cfg, res);
  }

  final awgnConditions = <ChannelSimulationConfig>[
    for (final snr in const [10.0, 6.0, 4.0, 2.0, 0.0, -2.0, -4.0, -6.0])
      ChannelSimulationConfig(
        name: 'awgn_${snr.toStringAsFixed(0)}dB',
        snrDb: snr,
        leadingOffsetSamples: 512,
        seed: seed + snr.round() * 17 + 1000,
      ),
  ];

  final mpConditions = <ChannelSimulationConfig>[
    const ChannelSimulationConfig(
      name: 'mp_notch_21_0.98_2dB',
      snrDb: 2.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 21, gain: 0.98)],
      leadingOffsetSamples: 512,
      seed: seed + 300,
    ),
    const ChannelSimulationConfig(
      name: 'mp_notch_21_0.98_0dB',
      snrDb: 0.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 21, gain: 0.98)],
      leadingOffsetSamples: 512,
      seed: seed + 310,
    ),
    const ChannelSimulationConfig(
      name: 'mp_comb_480_0.95_2dB',
      snrDb: 2.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 480, gain: -0.95)],
      leadingOffsetSamples: 512,
      seed: seed + 400,
    ),
    const ChannelSimulationConfig(
      name: 'mp_comb_480_0.95_0dB',
      snrDb: 0.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 480, gain: -0.95)],
      leadingOffsetSamples: 512,
      seed: seed + 410,
    ),
    const ChannelSimulationConfig(
      name: 'mp_6tap_2dB_cfo4',
      snrDb: 2.0,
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
      name: 'mp_6tap_0dB_cfo15',
      snrDb: 0.0,
      cfoHz: 15.0,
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
      name: 'mp_delay_940_0.7_4dB',
      snrDb: 4.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 940, gain: 0.7)],
      leadingOffsetSamples: 512,
      seed: seed + 600,
    ),
    const ChannelSimulationConfig(
      name: 'mp_echo_5x_500_4dB',
      snrDb: 4.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 0.20), MultipathTap(delaySamples: 500, gain: 1.0)],
      leadingOffsetSamples: 512,
      seed: seed + 700,
    ),
  ];

  void compare(String title, List<ChannelSimulationConfig> cfgs) {
    final baseSuite = baseline.runSuite(conditions: cfgs, trialsPerCondition: trials, payloadBytes: payloadBytes);
    stdout.writeln('=== $title ($trials trials, 32B) ===');
    stdout.writeln(
      'Condition              | Base(PDR/Fail) | BP+Gate(PDR) | +Causal(PDR) | +DD-Full(PDR/Sync/CRC/EffBps)',
    );
    for (int i = 0; i < cfgs.length; i++) {
      final cfg = cfgs[i];
      final b = baseSuite.conditions[i];
      final e1 = runExp(candBpOnly, cfg);
      final e2 = runExp(candBpCausal, cfg);
      final e3 = runExp(candFull, cfg);

      String p(ChannelConditionReport r) =>
          '${(r.measured.packetDeliveryRatio * 100).toStringAsFixed(0).padLeft(3)}%';
      stdout.writeln(
        '${cfg.name.padRight(22)} | '
        '${p(b)} (S${b.measured.syncFailures}/L${b.measured.ltfChannelFailures}/P${b.measured.payloadSymbolFailures}/C${b.measured.crcFailures}) | '
        '${p(e1).padRight(12)} | '
        '${p(e2).padRight(12)} | '
        '${p(e3)} / S${e3.measured.syncFailures} C${e3.measured.crcFailures} / ${e3.measured.effectivePayloadBytesPerSecond.toStringAsFixed(1)} B/s',
      );
    }
    stdout.writeln();
  }

  compare('AWGN Ablation (10 dB down to -6 dB)', awgnConditions);
  compare('Severe Multipath + Low SNR Ablation', mpConditions);
}
