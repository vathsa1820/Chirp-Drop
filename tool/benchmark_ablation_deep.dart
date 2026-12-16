import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/channel_quality_metrics.dart';
import 'package:chirpdrop/services/modem/channel_simulator.dart';
import 'package:chirpdrop/services/modem/experimental_robust_receiver.dart';
import 'package:chirpdrop/services/modem/ofdm_integrated_modem.dart';

Future<void> main() async {
  const seed = 20261213;
  const trials = 15;
  const payloadBytes = 32;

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
          packetId: 4000 + t,
          trialIndex: t,
        ),
      );
    }
    return ChannelQualityAggregator.aggregateCondition(cfg, res);
  }

  final hardConditions = <ChannelSimulationConfig>[
    for (final snr in const [-3.0, -4.0, -5.0, -6.0])
      ChannelSimulationConfig(
        name: 'awgn_${snr.toStringAsFixed(0)}dB',
        snrDb: snr,
        leadingOffsetSamples: 512,
        seed: seed + snr.round() * 31 + 2000,
      ),
    const ChannelSimulationConfig(
      name: 'mp_notch_21_0.98_-2dB',
      snrDb: -2.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 21, gain: 0.98)],
      leadingOffsetSamples: 512,
      seed: seed + 320,
    ),
    const ChannelSimulationConfig(
      name: 'mp_comb_480_0.95_-2dB',
      snrDb: -2.0,
      multipathTaps: [MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 480, gain: -0.95)],
      leadingOffsetSamples: 512,
      seed: seed + 420,
    ),
    const ChannelSimulationConfig(
      name: 'mp_6tap_-2dB_cfo4',
      snrDb: -2.0,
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
      seed: seed + 520,
    ),
  ];

  stdout.writeln('Condition               | BP+Gate(PDR) | +Causal(PDR) | +DD-Full(PDR)');
  for (final cfg in hardConditions) {
    final e1 = runExp(candBpOnly, cfg);
    final e2 = runExp(candBpCausal, cfg);
    final e3 = runExp(candFull, cfg);
    String f(ChannelConditionReport r) =>
        '${(r.measured.packetDeliveryRatio * 100).toStringAsFixed(0).padLeft(3)}% (${r.measured.deliveredPackets}/$trials)';
    stdout.writeln(
      '${cfg.name.padRight(23)} | ${f(e1).padRight(12)} | ${f(e2).padRight(12)} | ${f(e3)}',
    );
  }
}
