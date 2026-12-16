import 'dart:io';
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/channel_quality_metrics.dart';
import 'package:chirpdrop/services/modem/channel_simulator.dart';
import 'package:chirpdrop/services/modem/experimental_wide_cfo_modem.dart';
import 'package:chirpdrop/services/modem/ofdm_channel_benchmark.dart';
import 'package:chirpdrop/services/modem/ofdm_integrated_modem.dart';

Future<void> main() async {
  const cfoValues = <double>[
    -20.0,
    -18.0,
    -15.0,
    -12.5,
    -12.0,
    -11.5,
    -8.0,
    -5.0,
    0.0,
    5.0,
    8.0,
    11.5,
    12.0,
    12.5,
    15.0,
    18.0,
    20.0,
    25.0,
    30.0,
  ];

  const masterSeed = 20261213;
  const trials = 3;
  const payloadBytes = 32;

  final baselineBench = OfdmChannelBenchmark(masterSeed: masterSeed);
  final encoderModem = OfdmIntegratedModem();
  const simulator = DeterministicChannelSimulator();

  const candBandEdge = ExperimentalWideCfoDecoder(
    wideCfo: ExperimentalWideCfoEstimator(
      strategy: WideCfoResolutionStrategy.preambleBandEdgeOnly,
    ),
  );
  const candJoint = ExperimentalWideCfoDecoder(
    wideCfo: ExperimentalWideCfoEstimator(
      strategy: WideCfoResolutionStrategy.jointLtfAndPilotCoherence,
    ),
  );

  ChannelConditionReport runExp(
    ExperimentalWideCfoDecoder dec,
    ChannelSimulationConfig cfg,
  ) {
    final res = <OfdmPacketTrialResult>[];
    for (int t = 0; t < trials; t++) {
      final prng = DeterministicPrng(masterSeed ^ (cfg.seed * 131) ^ (t * 977));
      final payload = Uint8List(payloadBytes);
      for (int i = 0; i < payloadBytes; i++) {
        payload[i] = prng.nextUint32() & 0xFF;
      }
      res.add(
        dec.measureSinglePacket(
          encoderModem: encoderModem,
          simulator: simulator,
          config: cfg,
          payload: payload,
          packetId: 1000 + t,
          trialIndex: t,
        ),
      );
    }
    return ChannelQualityAggregator.aggregateCondition(cfg, res);
  }

  for (final scenario in [
    (
      title: 'AWGN 20 dB (Direct Path)',
      taps: const <MultipathTap>[MultipathTap(delaySamples: 0, gain: 1.0)],
      snr: 20.0,
    ),
    (
      title: 'AWGN 10 dB + Strong Multipath (480/0.65, 720/0.55)',
      taps: const <MultipathTap>[
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 480, gain: 0.65),
        MultipathTap(delaySamples: 720, gain: 0.55),
      ],
      snr: 10.0,
    ),
    (
      title: 'AWGN 14 dB + Edge-Bin Notch (delay=20, gain=0.95)',
      taps: const <MultipathTap>[
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 20, gain: 0.95),
      ],
      snr: 14.0,
    ),
  ]) {
    final cfgs = [
      for (int i = 0; i < cfoValues.length; i++)
        ChannelSimulationConfig(
          name: 'cfo_${cfoValues[i].toStringAsFixed(1)}Hz',
          snrDb: scenario.snr,
          cfoHz: cfoValues[i],
          multipathTaps: scenario.taps,
          leadingOffsetSamples: 400,
          seed: masterSeed + i * 100,
        ),
    ];
    final baseSuite = baselineBench.runSuite(
      conditions: cfgs,
      trialsPerCondition: trials,
      payloadBytes: payloadBytes,
    );

    stdout.writeln('=== ${scenario.title} ===');
    stdout.writeln(
      'TrueCFO | Base(PDR/CRCF/EstCFO) | BandEdgeOnly(PDR/CRCF/EstCFO) | JointLtfPilot(PDR/CRCF/EstCFO/ResCFO)',
    );
    for (int i = 0; i < cfgs.length; i++) {
      final cfg = cfgs[i];
      final b = baseSuite.conditions[i];
      final a = runExp(candBandEdge, cfg);
      final j = runExp(candJoint, cfg);
      String fmt(ChannelConditionReport r, {bool showRes = false}) {
        final pdr = '${(r.measured.packetDeliveryRatio * 100).toStringAsFixed(0)}%'
            .padLeft(4);
        final crc = '${r.measured.crcFailures}'.padLeft(1);
        final cfo = (r.estimated.meanEstimatedCfoHz?.toStringAsFixed(2) ?? 'n/a')
            .padLeft(6);
        if (!showRes) return '$pdr/$crc/$cfo';
        final res =
            (r.estimated.meanEstimatedResidualCfoHz?.toStringAsFixed(4) ?? 'n/a')
                .padLeft(7);
        return '$pdr/$crc/$cfo/$res';
      }

      stdout.writeln(
        '${cfoValues[i].toStringAsFixed(1).padLeft(7)} | '
        '${fmt(b).padRight(21)} | '
        '${fmt(a).padRight(29)} | '
        '${fmt(j, showRes: true)}',
      );
    }
    stdout.writeln();
  }
}
