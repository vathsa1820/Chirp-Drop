import 'dart:io';

import 'package:chirpdrop/services/modem/channel_simulator.dart';
import 'package:chirpdrop/services/modem/experimental_fec_modulation.dart';

Future<void> main() async {
  const seed = 20261213;
  final harness = ExperimentalFecModulationHarness();

  final fecConditions = <ChannelSimulationConfig>[
    const ChannelSimulationConfig(
      name: 'awgn_-3dB',
      snrDb: -3.0,
      leadingOffsetSamples: 512,
      seed: seed + 101,
    ),
    const ChannelSimulationConfig(
      name: 'awgn_-4dB',
      snrDb: -4.0,
      leadingOffsetSamples: 512,
      seed: seed + 102,
    ),
    const ChannelSimulationConfig(
      name: 'awgn_-5dB',
      snrDb: -5.0,
      leadingOffsetSamples: 512,
      seed: seed + 103,
    ),
    const ChannelSimulationConfig(
      name: 'awgn_-6dB',
      snrDb: -6.0,
      leadingOffsetSamples: 512,
      seed: seed + 104,
    ),
    const ChannelSimulationConfig(
      name: 'mp_notch21_-2dB',
      snrDb: -2.0,
      multipathTaps: <MultipathTap>[
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 21, gain: 0.98),
      ],
      leadingOffsetSamples: 512,
      seed: seed + 201,
    ),
    const ChannelSimulationConfig(
      name: 'mp_6tap_-2dB_cfo5',
      snrDb: -2.0,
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
      seed: seed + 202,
    ),
    const ChannelSimulationConfig(
      name: 'impulsive_burst_awgn_2dB',
      snrDb: 2.0,
      cfoHz: 3.0,
      multipathTaps: <MultipathTap>[
        MultipathTap(delaySamples: 0, gain: 1.0),
        MultipathTap(delaySamples: 240, gain: 0.6),
      ],
      leadingOffsetSamples: 512,
      seed: seed + 203,
    ),
  ];

  stdout.writeln('=== TASK 1A: FEC Codec & Decoder Comparison (20 trials, QPSK, 32B) ===');
  stdout.writeln(
    'Condition               | K7-Base(PDR/ms) | K7-SLVA16(PDR/L>1/ms) | K7-WClipSLVA(PDR/ms) | K9-1/2(PDR/ms) | K7-1/3(PDR/Bps) | K7-2/3(PDR/Bps)',
  );

  for (final c in fecConditions) {
    final base = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12Baseline,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
    );
    final slva = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
      slvaListSize: 16,
    );
    final wclip = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12WeightedClippedSlva,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
      slvaListSize: 16,
    );
    final k9 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k9Rate12Experimental,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
    );
    final r13 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate13Experimental,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
    );
    final r23 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate23PuncturedExperimental,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
    );

    String pct(double v) => '${(v * 100).toStringAsFixed(0)}%';
    stdout.writeln(
      '${c.name.padRight(23)} | '
      '${pct(base.pdr).padLeft(4)} / ${base.avgDecodeMs.toStringAsFixed(1).padLeft(5)}ms | '
      '${pct(slva.pdr).padLeft(4)} / +${slva.listRecoveredCount.toString().padLeft(2)} / ${slva.avgDecodeMs.toStringAsFixed(1).padLeft(4)}ms | '
      '${pct(wclip.pdr).padLeft(4)} / ${wclip.avgDecodeMs.toStringAsFixed(1).padLeft(5)}ms     | '
      '${pct(k9.pdr).padLeft(4)} / ${k9.avgDecodeMs.toStringAsFixed(1).padLeft(4)}ms | '
      '${pct(r13.pdr).padLeft(4)} / ${r13.effectiveThroughputBytesPerSec.toStringAsFixed(1).padLeft(5)} | '
      '${pct(r23.pdr).padLeft(4)} / ${r23.effectiveThroughputBytesPerSec.toStringAsFixed(1).padLeft(5)}',
    );
  }

  stdout.writeln('\n=== TASK 1B: Interleaver Strategy Comparison (K7 R1/2, 20 trials, 32B) ===');
  stdout.writeln('Condition               | None(PDR) | SingleSym29(PDR) | Rotated29(PDR) | FullCoprime(PDR)');
  for (final c in fecConditions.take(6)) {
    final none = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12Baseline,
      interleaverStrategy: ExperimentalInterleaverStrategy.none,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
    );
    final single = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12Baseline,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29SingleSymbol,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
    );
    final rot29 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12Baseline,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
    );
    final coprime = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12Baseline,
      interleaverStrategy: ExperimentalInterleaverStrategy.fullFrameCoprime,
      modulation: ExperimentalModulation.qpsk,
      trials: 20,
    );
    String pct(double v) => '${(v * 100).toStringAsFixed(0)}%';
    stdout.writeln(
      '${c.name.padRight(23)} | '
      '${pct(none.pdr).padLeft(9)} | '
      '${pct(single.pdr).padLeft(16)} | '
      '${pct(rot29.pdr).padLeft(14)} | '
      '${pct(coprime.pdr).padLeft(16)}',
    );
  }

  stdout.writeln('\n=== TASK 2: Modulation Comparison (BPSK vs QPSK vs 16-QAM, 12 trials, 256B Chunk) ===');
  final modConditions = <ChannelSimulationConfig>[
    const ChannelSimulationConfig(name: 'ideal_clean', snrDb: null, leadingOffsetSamples: 512, seed: seed + 501),
    const ChannelSimulationConfig(name: 'awgn_25dB', snrDb: 25.0, leadingOffsetSamples: 512, seed: seed + 502),
    const ChannelSimulationConfig(name: 'awgn_20dB', snrDb: 20.0, leadingOffsetSamples: 512, seed: seed + 503),
    const ChannelSimulationConfig(name: 'awgn_14dB', snrDb: 14.0, leadingOffsetSamples: 512, seed: seed + 504),
    const ChannelSimulationConfig(name: 'awgn_8dB', snrDb: 8.0, leadingOffsetSamples: 512, seed: seed + 505),
    const ChannelSimulationConfig(name: 'awgn_2dB', snrDb: 2.0, leadingOffsetSamples: 512, seed: seed + 506),
    const ChannelSimulationConfig(name: 'awgn_-3dB', snrDb: -3.0, leadingOffsetSamples: 512, seed: seed + 507),
    const ChannelSimulationConfig(name: 'awgn_-5dB', snrDb: -5.0, leadingOffsetSamples: 512, seed: seed + 508),
    const ChannelSimulationConfig(
      name: 'mp_moderate_18dB',
      snrDb: 18.0,
      cfoHz: 2.0,
      multipathTaps: <MultipathTap>[MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 240, gain: 0.45)],
      leadingOffsetSamples: 512,
      seed: seed + 509,
    ),
    const ChannelSimulationConfig(
      name: 'mp_notch21_18dB',
      snrDb: 18.0,
      multipathTaps: <MultipathTap>[MultipathTap(delaySamples: 0, gain: 1.0), MultipathTap(delaySamples: 21, gain: 0.90)],
      leadingOffsetSamples: 512,
      seed: seed + 510,
    ),
  ];

  stdout.writeln(
    'Condition          | BPSK (PDR / RawBER / Eff B/s) | QPSK (PDR / RawBER / Eff B/s) | 16-QAM (PDR / RawBER / Eff B/s)',
  );
  for (final c in modConditions) {
    final bpsk = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.bpsk,
      trials: 12,
      payloadBytes: 256,
    );
    final qpsk = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qpsk,
      trials: 12,
      payloadBytes: 256,
    );
    final qam16 = harness.evaluateConfiguration(
      condition: c,
      fec: ExperimentalFecVariant.k7Rate12ListViterbi,
      interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
      modulation: ExperimentalModulation.qam16,
      trials: 12,
      payloadBytes: 256,
    );

    String fmt(({
      double pdr,
      double codedBer,
      double payloadBer,
      double effectiveThroughputBytesPerSec,
      int syncFailures,
      int crcFailures,
      int listRecoveredCount,
      double avgDecodeMs,
    }) r) =>
        '${(r.pdr * 100).toStringAsFixed(0).padLeft(4)}% / ${(r.codedBer * 100).toStringAsFixed(2).padLeft(5)}% / ${r.effectiveThroughputBytesPerSec.toStringAsFixed(1).padLeft(5)}';

    stdout.writeln(
      '${c.name.padRight(18)} | ${fmt(bpsk).padRight(29)} | ${fmt(qpsk).padRight(29)} | ${fmt(qam16)}',
    );
  }
}
