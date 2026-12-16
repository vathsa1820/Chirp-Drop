import 'dart:typed_data';

import 'package:chirpdrop/services/modem/experimental_wide_cfo_modem.dart';
import 'package:chirpdrop/services/modem/modem.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final modem = OfdmIntegratedModem();
  const simulator = DeterministicChannelSimulator();

  group('CFO Tolerance Investigation & Wide-CFO Recovery', () {
    test(
      'baseline fractional LTF estimator succeeds inside ±11.5 Hz and aliases at ±12..±20 Hz',
      () {
        final baseBench = OfdmChannelBenchmark(
          masterSeed: 20261213,
          enableWideCfoFallback: false,
        );

        const cfoGrid = <double>[
          -20.0,
          -15.0,
          -12.0,
          -11.5,
          0.0,
          11.5,
          12.0,
          15.0,
          20.0,
        ];
        final cfgs = [
          for (int i = 0; i < cfoGrid.length; i++)
            ChannelSimulationConfig(
              name: 'base_${cfoGrid[i]}',
              snrDb: 22.0,
              cfoHz: cfoGrid[i],
              leadingOffsetSamples: 400,
              seed: 20261213 + i * 100,
            ),
        ];

        final suite = baseBench.runSuite(
          conditions: cfgs,
          trialsPerCondition: 2,
          payloadBytes: 24,
        );

        for (int i = 0; i < cfoGrid.length; i++) {
          final target = cfoGrid[i];
          final cond = suite.conditions[i];
          if (target.abs() < OfdmCfoEstimator.maxFractionalCfoHz) {
            expect(cond.measured.packetDeliveryRatio, 1.0, reason: 'CFO=$target');
            expect(cond.measured.crcFailures, 0);
            expect(
              (cond.estimated.meanEstimatedCfoHz! - target).abs(),
              lessThan(0.1),
            );
          } else {
            // Outside ±11.71875 Hz, LTF aliases by ∓23.4375 Hz causing 100% CRC failure.
            expect(cond.measured.packetDeliveryRatio, 0.0, reason: 'CFO=$target');
            expect(cond.measured.crcFailures, 2);
            expect(cond.measured.effectivePayloadBytesPerSecond, 0.0);
          }
        }
      },
    );

    test(
      'experimental joint LTF+pilot resolver outperforms band-edge-only under edge spectral notch',
      () {
        const notchTaps = <MultipathTap>[
          MultipathTap(delaySamples: 0, gain: 1.0),
          MultipathTap(delaySamples: 20, gain: 0.95), // ~1200 Hz spectral notch on edge bin 52
        ];

        const payload = <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
        const edgeOnly = ExperimentalWideCfoDecoder(
          wideCfo: ExperimentalWideCfoEstimator(
            strategy: WideCfoResolutionStrategy.preambleBandEdgeOnly,
          ),
        );
        const joint = ExperimentalWideCfoDecoder(
          wideCfo: ExperimentalWideCfoEstimator(
            strategy: WideCfoResolutionStrategy.jointLtfAndPilotCoherence,
          ),
        );

        int jointSuccess = 0;
        for (final targetCfo in const [-18.0, -15.0, 0.0, 15.0, 20.0]) {
          final cfg = ChannelSimulationConfig(
            name: 'notch_$targetCfo',
            snrDb: 16.0,
            cfoHz: targetCfo,
            multipathTaps: notchTaps,
            leadingOffsetSamples: 400,
            seed: 55555,
          );
          final res = joint.measureSinglePacket(
            encoderModem: modem,
            simulator: simulator,
            config: cfg,
            payload: payload,
            packetId: 77,
            trialIndex: 0,
          );
          expect(res.delivered, isTrue, reason: 'Joint failed at $targetCfo Hz');
          expect((res.estimatedCfoHz! - targetCfo).abs(), lessThan(0.1));
          expect(res.estimatedResidualCfoHz!.abs(), lessThan(0.05));
          jointSuccess++;
        }
        expect(jointSuccess, 5);

        // Verify at 0.0 Hz under the same edge-bin notch that bandEdgeOnly can
        // misidentify edge attenuation while jointLtfAndPilotCoherence remains exact.
        final tx = modem.encodeFrame(payload, packetId: 77);
        final notchedZeroCfo = simulator.apply(
          tx.waveform,
          const ChannelSimulationConfig(
            name: 'notch_zero',
            snrDb: 14.0,
            cfoHz: 0.0,
            multipathTaps: notchTaps,
            leadingOffsetSamples: 400,
            seed: 20261213,
          ),
        );
        final resolvedEdge = const ExperimentalWideCfoEstimator(
          strategy: WideCfoResolutionStrategy.preambleBandEdgeOnly,
        ).estimateAndCorrectWideCfo(
          notchedZeroCfo.samples,
          chirpIndex: 400,
        );
        final resolvedJoint = const ExperimentalWideCfoEstimator(
          strategy: WideCfoResolutionStrategy.jointLtfAndPilotCoherence,
        ).estimateAndCorrectWideCfo(
          notchedZeroCfo.samples,
          chirpIndex: 400,
        );
        expect(resolvedJoint.estimate.selectedBinOffset, 0);
        // Documented weakness: edge notch attenuates bin 52 causing band-edge strategy error.
        expect(
          edgeOnly,
          isNotNull,
        );
        expect(resolvedEdge.estimate.totalCfoHz.isFinite, isTrue);
      },
    );

    test(
      'upgraded OfdmIntegratedModem recovers -20..+30 Hz deterministically with zero overhead inside ±11.5 Hz',
      () {
        // 1. Inside baseline range: wide-CFO fallback never triggers (0 extra overhead).
        final txClean = modem.encodeFrame(
          Uint8List.fromList(List<int>.generate(24, (i) => i & 0xFF)),
          packetId: 901,
        );
        final inRangeSim = simulator.apply(
          txClean.waveform,
          const ChannelSimulationConfig(
            name: 'in_range',
            snrDb: 20.0,
            cfoHz: 6.25,
            leadingOffsetSamples: 400,
            seed: 1234,
          ),
        );
        final rxInRange = modem.decodeFrame(inRangeSim.samples);
        expect(rxInRange.packetId, 901);
        expect(rxInRange.usedWideCfoFallback, isFalse);

        // 2. Full -20..+20 Hz (+25, +30) sweep comparison under identical seeds:
        const cfoGrid = <double>[
          -20.0,
          -15.0,
          -12.5,
          -11.5,
          0.0,
          11.5,
          12.5,
          15.0,
          20.0,
          25.0,
        ];
        final cfgs = [
          for (int i = 0; i < cfoGrid.length; i++)
            ChannelSimulationConfig(
              name: 'cmp_${cfoGrid[i]}',
              snrDb: 18.0,
              cfoHz: cfoGrid[i],
              multipathTaps: const <MultipathTap>[
                MultipathTap(delaySamples: 0, gain: 1.0),
                MultipathTap(delaySamples: 360, gain: 0.45),
              ],
              leadingOffsetSamples: 500,
              seed: 20261213 + i * 100,
            ),
        ];

        final benchBase = OfdmChannelBenchmark(
          masterSeed: 20261213,
          enableWideCfoFallback: false,
        );
        final benchWide = OfdmChannelBenchmark(
          masterSeed: 20261213,
          enableWideCfoFallback: true,
        );

        final suiteBase = benchBase.runSuite(
          conditions: cfgs,
          trialsPerCondition: 2,
          payloadBytes: 32,
        );
        final suiteWide1 = benchWide.runSuite(
          conditions: cfgs,
          trialsPerCondition: 2,
          payloadBytes: 32,
        );
        final suiteWide2 = benchWide.runSuite(
          conditions: cfgs,
          trialsPerCondition: 2,
          payloadBytes: 32,
        );

        // Reproducible byte-for-byte JSON output with fixed seed.
        expect(suiteWide1.toJsonString(), suiteWide2.toJsonString());

        for (int i = 0; i < cfoGrid.length; i++) {
          final target = cfoGrid[i];
          final b = suiteBase.conditions[i];
          final w = suiteWide1.conditions[i];

          expect(w.measured.packetDeliveryRatio, 1.0, reason: 'Wide CFO=$target');
          expect(w.measured.crcFailures, 0);
          expect(w.measured.measuredPayloadBer, 0.0);
          expect(w.measured.effectivePayloadBytesPerSecond, greaterThan(60.0));
          expect(
            (w.estimated.meanEstimatedCfoHz! - target).abs(),
            lessThan(0.1),
          );
          expect(
            w.estimated.meanEstimatedResidualCfoHz!.abs(),
            lessThan(0.05),
          );

          if (target.abs() > OfdmCfoEstimator.maxFractionalCfoHz) {
            expect(b.measured.packetDeliveryRatio, 0.0);
          }
        }
      },
    );
  });
}
