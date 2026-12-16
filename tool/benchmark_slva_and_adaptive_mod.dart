import 'dart:io';

import 'package:chirpdrop/services/modem/channel_simulator.dart';
import 'package:chirpdrop/services/modem/experimental_fec_modulation.dart';

Future<void> main() async {
  const seed = 20261213;
  final harness = ExperimentalFecModulationHarness();

  // 1. SLVA list-size ablation (L=1 vs 4 vs 8 vs 16 vs 32) on low-SNR + multipath cliff
  stdout.writeln('=== SLVA List-Size Ablation (25 trials, 32B QPSK) ===');
  final cliffConds = <ChannelSimulationConfig>[
    const ChannelSimulationConfig(name: 'awgn_-3dB', snrDb: -3.0, leadingOffsetSamples: 512, seed: seed + 101),
    const ChannelSimulationConfig(name: 'awgn_-4dB', snrDb: -4.0, leadingOffsetSamples: 512, seed: seed + 102),
    const ChannelSimulationConfig(name: 'awgn_-5dB', snrDb: -5.0, leadingOffsetSamples: 512, seed: seed + 103),
    const ChannelSimulationConfig(
      name: 'mp_6tap_-3dB_cfo5',
      snrDb: -3.0,
      cfoHz: 5.0,
      multipathTaps: <MultipathTap>[
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 37, gain: -0.55),
        MultipathTap(delaySamples: 113, gain: 0.42),
        MultipathTap(delaySamples: 241, gain: 0.35),
        MultipathTap(delaySamples: 479, gain: -0.28),
        MultipathTap(delaySamples: 701, gain: 0.22),
      ],
      leadingOffsetSamples: 512,
      seed: seed + 204,
    ),
  ];

  stdout.writeln('Condition            | L=1(PDR/ms)  | L=4(PDR/ms)  | L=8(PDR/ms)  | L=16(PDR/ms) | L=32(PDR/ms)');
  for (final c in cliffConds) {
    final r1 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12Baseline,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 25,
    );
    final r4 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 25,
      slvaListSize: 4,
    );
    final r8 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 25,
      slvaListSize: 8,
    );
    final r16 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 25,
      slvaListSize: 16,
    );
    final r32 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 25,
      slvaListSize: 32,
    );
    String fmt(({double pdr, double avgDecodeMs, double codedBer, double payloadBer, double effectiveThroughputBytesPerSec, int syncFailures, int crcFailures, int listRecoveredCount}) r) =>
        '${(r.pdr * 100).toStringAsFixed(0).padLeft(3)}%/${r.avgDecodeMs.toStringAsFixed(1).padLeft(4)}ms';
    stdout.writeln(
      '${c.name.padRight(20)} | ${fmt(r1).padRight(12)} | ${fmt(r4).padRight(12)} | ${fmt(r8).padRight(12)} | ${fmt(r16).padRight(12)} | ${fmt(r32)}',
    );
  }

  // 2. BPSK vs QPSK vs 16-QAM extreme SNR (-8..-4 dB), strong multipath, and gain sensitivity (256B chunks)
  stdout.writeln('\n=== Task 2 Deep Edge Sweep (BPSK vs QPSK vs 16-QAM, 12 trials, 256B) ===');
  final edgeModConds = <ChannelSimulationConfig>[
    const ChannelSimulationConfig(name: 'awgn_-8dB', snrDb: -8.0, leadingOffsetSamples: 512, seed: seed + 601),
    const ChannelSimulationConfig(name: 'awgn_-6dB', snrDb: -6.0, leadingOffsetSamples: 512, seed: seed + 602),
    const ChannelSimulationConfig(name: 'awgn_-4dB', snrDb: -4.0, leadingOffsetSamples: 512, seed: seed + 603),
    const ChannelSimulationConfig(
      name: 'mp_notch21_0.98_12dB',
      snrDb: 12.0,
      multipathTaps: <MultipathTap>[MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 21, gain: 0.98)],
      leadingOffsetSamples: 512,
      seed: seed + 604,
    ),
    const ChannelSimulationConfig(
      name: 'mp_6tap_6dB_cfo15',
      snrDb: 6.0,
      cfoHz: 15.0,
      multipathTaps: <MultipathTap>[
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 37, gain: -0.55),
        MultipathTap(delaySamples: 113, gain: 0.42),
        MultipathTap(delaySamples: 241, gain: 0.35),
        MultipathTap(delaySamples: 479, gain: -0.28),
        MultipathTap(delaySamples: 701, gain: 0.22),
      ],
      leadingOffsetSamples: 512,
      seed: seed + 605,
    ),
  ];

  stdout.writeln('Condition            | BPSK (PDR / SyncF / B/s) | QPSK (PDR / SyncF / B/s) | 16-QAM (PDR / SyncF / B/s)');
  for (final c in edgeModConds) {
    final b = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.bpsk,
      trials: 12,
      payloadBytes: 256,
    );
    final q = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 12,
      payloadBytes: 256,
    );
    final q16 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qam16,
      trials: 12,
      payloadBytes: 256,
    );
    String fmt(({double pdr, int syncFailures, double effectiveThroughputBytesPerSec, double codedBer, double payloadBer, int crcFailures, int listRecoveredCount, double avgDecodeMs}) r) =>
        '${(r.pdr * 100).toStringAsFixed(0).padLeft(4)}% / S${r.syncFailures.toString().padLeft(2)} / ${r.effectiveThroughputBytesPerSec.toStringAsFixed(1).padLeft(5)}';
    stdout.writeln(
      '${c.name.padRight(20)} | ${fmt(b).padRight(24)} | ${fmt(q).padRight(24)} | ${fmt(q16)}',
    );
  }
}
