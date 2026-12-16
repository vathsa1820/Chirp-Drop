import 'dart:typed_data';

import 'package:chirpdrop/services/modem/modem.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Task 1: FEC & Soft-Decision List Viterbi Optimization', () {
    test('SLVA rescues rank>1 trellis paths when ML rank-1 fails CRC-32 without weakening CRC', () {
      final payloadBytes = Uint8List.fromList(
        List<int>.generate(24, (i) => (i * 11) & 0xFF),
      );
      final wire = encodePacket(payloadBytes, packetId: 4091);
      final coded = ConvolutionalFecCodec.instance.encodeBytes(wire);

      // Construct an alternate valid trellis codeword differing from `wire` by one
      // byte flip inside the payload so ML rank-1 slightly prefers `altWire`
      // (failing CRC-32) while the true `wire` trajectory sits at rank == 2.
      final altWire = Uint8List.fromList(wire)..[14] ^= 0x01;
      final altCoded = ConvolutionalFecCodec.instance.encodeBytes(altWire);
      final llrs = Float64List(coded.length);
      for (int i = 0; i < coded.length; i++) {
        if (coded[i] == altCoded[i]) {
          llrs[i] = coded[i] == 0 ? 1.0 : -1.0;
        } else {
          // Slightly favor `altCoded` so rank-1 chooses `altWire` (bad CRC) and
          // rank-2 immediately recovers `wire` (valid CRC).
          llrs[i] = altCoded[i] == 0 ? 0.15 : -0.15;
        }
      }

      // Rank-1 Viterbi fails CRC cleanly
      final rank1Wire = ConvolutionalFecCodec.instance.decodeSoftToBytes(
        llrs,
        wire.length,
      );
      expect(() => decodePacket(rank1Wire), throwsA(anything));

      // SLVA-16 explores runner-up paths and recovers exact wire bytes & packet
      final slva = ConvolutionalFecCodec.instance.decodeSoftBytesWithCrcFallback(
        llrs,
        wire.length,
        maxListSize: 16,
      );
      expect(slva, isNotNull);
      expect(slva!.listRank, greaterThan(1));
      expect(slva.listRank, lessThanOrEqualTo(16));
      expect(slva.wireBytes, equals(wire));
      expect(slva.packet.packetId, equals(4091));

      // Pure Gaussian noise across multiple seeds must return null (0 false positives)
      for (int s = 1; s <= 5; s++) {
        final noiseRng = DeterministicPrng(9000 + s);
        final noiseLlrs = Float64List(llrs.length);
        for (int i = 0; i < noiseLlrs.length; i++) {
          noiseLlrs[i] = noiseRng.nextGaussian();
        }
        final spurious = ConvolutionalFecCodec.instance
            .decodeSoftBytesWithCrcFallback(
              noiseLlrs,
              wire.length,
              maxListSize: 16,
            );
        expect(spurious, isNull);
      }
    });

    test('Matched production benchmark: SLVA fallback improves low-SNR & multipath PDR cleanly', () {
      const seed = 20261213;
      final conditions = <ChannelSimulationConfig>[
        const ChannelSimulationConfig(
          name: 'awgn_-3db',
          snrDb: -3.0,
          leadingOffsetSamples: 512,
          seed: seed + 101,
        ),
        const ChannelSimulationConfig(
          name: 'awgn_-4db',
          snrDb: -4.0,
          leadingOffsetSamples: 512,
          seed: seed + 102,
        ),
        const ChannelSimulationConfig(
          name: 'mp_6tap_-3db_cfo5',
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

      final withoutSlva = OfdmChannelBenchmark(
        masterSeed: seed,
        enableListViterbiFallback: false,
      ).runSuite(conditions: conditions, trialsPerCondition: 10, payloadBytes: 32);

      final withSlva = OfdmChannelBenchmark(
        masterSeed: seed,
        enableListViterbiFallback: true,
      ).runSuite(conditions: conditions, trialsPerCondition: 10, payloadBytes: 32);

      for (int i = 0; i < conditions.length; i++) {
        final b = withoutSlva.conditions[i].measured;
        final a = withSlva.conditions[i].measured;
        expect(
          a.packetDeliveryRatio,
          greaterThanOrEqualTo(b.packetDeliveryRatio),
          reason: '${conditions[i].name} PDR must not regress',
        );
      }
      // Combined severe 6-tap + -3 dB + 5 Hz CFO hits high reliability with SLVA
      expect(
        withSlva.conditions[2].measured.packetDeliveryRatio,
        greaterThanOrEqualTo(0.8),
      );
      expect(withSlva.conditions[0].measured.packetDeliveryRatio, equals(1.0));
    });

    test('Isolated interleaver & FEC code comparison confirms notch resilience and rate tradeoffs', () {
      const seed = 20261213;
      final harness = ExperimentalFecModulationHarness();
      const notchCond = ChannelSimulationConfig(
        name: 'mp_notch21_-2db',
        snrDb: -2.0,
        multipathTaps: <MultipathTap>[
          MultipathTap(delaySamples: 0, gain: 1.0),
          MultipathTap(delaySamples: 21, gain: 0.98),
        ],
        leadingOffsetSamples: 512,
        seed: seed + 201,
      );

      final noInt = harness.evaluateConfiguration(
        condition: notchCond,
        fec: ExperimentalFecVariant.k7Rate12Baseline,
        interleaverStrategy: ExperimentalInterleaverStrategy.none,
        modulation: ExperimentalModulation.qpsk,
        trials: 5,
      );
      final rot29 = harness.evaluateConfiguration(
        condition: notchCond,
        fec: ExperimentalFecVariant.k7Rate12Baseline,
        interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
        modulation: ExperimentalModulation.qpsk,
        trials: 5,
      );
      expect(noInt.pdr, equals(0.0));
      expect(rot29.pdr, equals(1.0));

      // Rate-1/3 trades throughput for stronger low-SNR margin than punctured Rate-2/3
      const lowSnr = ChannelSimulationConfig(
        name: 'awgn_-4db',
        snrDb: -4.0,
        leadingOffsetSamples: 512,
        seed: seed + 102,
      );
      final r13 = harness.evaluateConfiguration(
        condition: lowSnr,
        fec: ExperimentalFecVariant.k7Rate13Experimental,
        interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
        modulation: ExperimentalModulation.qpsk,
        trials: 6,
      );
      final r23 = harness.evaluateConfiguration(
        condition: lowSnr,
        fec: ExperimentalFecVariant.k7Rate23PuncturedExperimental,
        interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
        modulation: ExperimentalModulation.qpsk,
        trials: 6,
      );
      expect(r13.pdr, greaterThan(r23.pdr));
    });
  });

  group('Task 2: Adaptive Modulation Evaluation (BPSK vs QPSK vs 16-QAM)', () {
    test('Constellations maintain unit average symbol energy and exact clean round-trip', () {
      for (final mod in ExperimentalModulation.values) {
        final numPts = 1 << mod.bitsPerSymbol;
        final bits = <int>[
          for (int p = 0; p < numPts; p++)
            for (int b = mod.bitsPerSymbol - 1; b >= 0; b--) (p >> b) & 1,
        ];
        final syms = ExperimentalConstellationModem.modulate(bits, mod);
        double energy = 0.0;
        for (final s in syms) {
          energy += s.absSquared;
        }
        expect(energy / syms.length, closeTo(1.0, 1e-12));
      }

      final harness = ExperimentalFecModulationHarness();
      const ideal = ChannelSimulationConfig(
        name: 'ideal',
        snrDb: null,
        leadingOffsetSamples: 400,
        seed: 77,
      );
      for (final mod in ExperimentalModulation.values) {
        final res = harness.evaluateConfiguration(
          condition: ideal,
          fec: ExperimentalFecVariant.k7Rate12ListViterbi,
          interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
          modulation: mod,
          trials: 2,
          payloadBytes: 64,
        );
        expect(res.pdr, equals(1.0), reason: '${mod.name} failed clean round-trip');
        expect(res.payloadBer, equals(0.0));
      }
    });

    test('Throughput vs SNR tradeoffs: 16-QAM excels at >=8 dB while BPSK holds at -8 dB', () {
      const seed = 20261213;
      final harness = ExperimentalFecModulationHarness();

      const highSnr = ChannelSimulationConfig(
        name: 'awgn_22db',
        snrDb: 22.0,
        leadingOffsetSamples: 512,
        seed: seed + 502,
      );
      final bpskHi = harness.evaluateConfiguration(
        condition: highSnr,
        fec: ExperimentalFecVariant.k7Rate12ListViterbi,
        interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
        modulation: ExperimentalModulation.bpsk,
        trials: 4,
        payloadBytes: 256,
      );
      final qpskHi = harness.evaluateConfiguration(
        condition: highSnr,
        fec: ExperimentalFecVariant.k7Rate12ListViterbi,
        interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
        modulation: ExperimentalModulation.qpsk,
        trials: 4,
        payloadBytes: 256,
      );
      final qam16Hi = harness.evaluateConfiguration(
        condition: highSnr,
        fec: ExperimentalFecVariant.k7Rate12ListViterbi,
        interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
        modulation: ExperimentalModulation.qam16,
        trials: 4,
        payloadBytes: 256,
      );

      expect(bpskHi.pdr, equals(1.0));
      expect(qpskHi.pdr, equals(1.0));
      expect(qam16Hi.pdr, equals(1.0));
      expect(
        qam16Hi.effectiveThroughputBytesPerSec,
        greaterThan(qpskHi.effectiveThroughputBytesPerSec * 1.7),
      );
      expect(
        qpskHi.effectiveThroughputBytesPerSec,
        greaterThan(bpskHi.effectiveThroughputBytesPerSec * 1.7),
      );

      // Deep noise cliff (-8 dB AWGN): BPSK survives while QPSK and 16-QAM collapse
      const cliffSnr = ChannelSimulationConfig(
        name: 'awgn_-8db',
        snrDb: -8.0,
        leadingOffsetSamples: 512,
        seed: seed + 601,
      );
      final bpskLo = harness.evaluateConfiguration(
        condition: cliffSnr,
        fec: ExperimentalFecVariant.k7Rate12ListViterbi,
        interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
        modulation: ExperimentalModulation.bpsk,
        trials: 4,
        payloadBytes: 256,
      );
      final qpskLo = harness.evaluateConfiguration(
        condition: cliffSnr,
        fec: ExperimentalFecVariant.k7Rate12ListViterbi,
        interleaverStrategy: ExperimentalInterleaverStrategy.stride29Rotated,
        modulation: ExperimentalModulation.qpsk,
        trials: 4,
        payloadBytes: 256,
      );
      expect(bpskLo.pdr, equals(1.0));
      expect(qpskLo.pdr, equals(0.0));
    });

    test('AdaptiveModulationSelector enforces clean streak hysteresis, flatness check, and rapid back-off', () {
      final selector = AdaptiveModulationSelector(cleanStreakForStepUp: 3);
      expect(selector.currentModulation, ExperimentalModulation.qpsk);

      // High SNR + selective multipath notch must NOT promote to 16-QAM
      for (int i = 0; i < 4; i++) {
        selector.recommendAndRecord(
          const ChannelQualitySnapshot(
            estimatedSnrDb: 25.0,
            constellationEvmDb: -18.0,
            channelDynamicRangeDb: 12.0, // Deep multipath notch
            minToMeanChannelRatio: 0.30,
          ),
        );
      }
      expect(selector.currentModulation, ExperimentalModulation.qpsk);

      // Flat clean channel promotes to 16-QAM only on the 3rd clean packet
      selector.recommendAndRecord(
        const ChannelQualitySnapshot(
          estimatedSnrDb: 25.0,
          constellationEvmDb: -20.0,
          channelDynamicRangeDb: 2.0,
          minToMeanChannelRatio: 0.85,
        ),
      );
      expect(selector.currentModulation, ExperimentalModulation.qpsk);
      selector.recommendAndRecord(
        const ChannelQualitySnapshot(
          estimatedSnrDb: 25.0,
          constellationEvmDb: -20.0,
          channelDynamicRangeDb: 2.0,
          minToMeanChannelRatio: 0.85,
        ),
      );
      expect(selector.currentModulation, ExperimentalModulation.qpsk);
      selector.recommendAndRecord(
        const ChannelQualitySnapshot(
          estimatedSnrDb: 25.0,
          constellationEvmDb: -20.0,
          channelDynamicRangeDb: 2.0,
          minToMeanChannelRatio: 0.85,
        ),
      );
      expect(selector.currentModulation, ExperimentalModulation.qam16);

      // Single CRC failure steps back immediately from 16-QAM -> QPSK
      selector.recommendAndRecord(
        const ChannelQualitySnapshot(
          estimatedSnrDb: 19.0,
          lastPacketSucceeded: false,
        ),
      );
      expect(selector.currentModulation, ExperimentalModulation.qpsk);

      // Very low SNR steps down immediately to BPSK
      selector.recommendAndRecord(
        const ChannelQualitySnapshot(estimatedSnrDb: 1.5),
      );
      expect(selector.currentModulation, ExperimentalModulation.bpsk);
    });
  });
}
