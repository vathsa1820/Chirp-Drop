import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/modem.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Noise & Multipath Robustness Improvements (Before vs After)', () {
    const masterSeed = 20261213;

    test('AWGN sweep (10 down to -4 dB) extends reliable 100% PDR down to -2 dB and recovers -4 dB', () {
      const trials = 5;
      final snrLevels = <double>[10.0, 6.0, 4.0, 2.0, 0.0, -2.0, -4.0];

      final conditions = <ChannelSimulationConfig>[
        for (int i = 0; i < snrLevels.length; i++)
          ChannelSimulationConfig(
            name: 'awgn_${snrLevels[i].toStringAsFixed(0)}db',
            snrDb: snrLevels[i],
            leadingOffsetSamples: 512,
            seed: masterSeed + (i + 1) * 100,
          ),
      ];

      final baselineBench = OfdmChannelBenchmark(
        masterSeed: masterSeed,
        enableRobustNoiseFallback: false,
      );
      final upgradedBench = OfdmChannelBenchmark(
        masterSeed: masterSeed,
        enableRobustNoiseFallback: true,
      );

      final before = baselineBench.runSuite(
        conditions: conditions,
        trialsPerCondition: trials,
        payloadBytes: 32,
      );
      final after = upgradedBench.runSuite(
        conditions: conditions,
        trialsPerCondition: trials,
        payloadBytes: 32,
      );

      final beforeMap = {
        for (final c in before.conditions) c.config.name: c,
      };
      final afterMap = {
        for (final c in after.conditions) c.config.name: c,
      };

      // Baseline passes high SNR (10..4 dB) via primary path, then drops to 0% at <= 2 dB.
      expect(beforeMap['awgn_10db']!.measured.packetDeliveryRatio, 1.0);
      expect(beforeMap['awgn_6db']!.measured.packetDeliveryRatio, 1.0);
      expect(beforeMap['awgn_4db']!.measured.packetDeliveryRatio, 1.0);
      expect(beforeMap['awgn_2db']!.measured.packetDeliveryRatio, 0.0);
      expect(beforeMap['awgn_0db']!.measured.packetDeliveryRatio, 0.0);
      expect(beforeMap['awgn_-2db']!.measured.packetDeliveryRatio, 0.0);
      expect(beforeMap['awgn_-4db']!.measured.packetDeliveryRatio, 0.0);

      // Upgraded receiver preserves 100% PDR through 4 dB and recovers 100% down to -2 dB.
      for (final name in <String>[
        'awgn_10db',
        'awgn_6db',
        'awgn_4db',
        'awgn_2db',
        'awgn_0db',
        'awgn_-2db',
      ]) {
        final report = afterMap[name]!;
        expect(
          report.measured.packetDeliveryRatio,
          1.0,
          reason: '$name should achieve 100% PDR after robust fallback',
        );
        expect(report.measured.packetErrorRate, 0.0);
        expect(report.measured.measuredPayloadBer, 0.0);
        expect(report.measured.effectivePayloadBytesPerSecond, greaterThan(50.0));
      }

      // Severe -4 dB wideband AWGN (~+5.5 dB active-band SNR) still recovers >= 60%.
      final minus4 = afterMap['awgn_-4db']!;
      expect(minus4.measured.packetDeliveryRatio, greaterThanOrEqualTo(0.6));
      expect(
        minus4.measured.effectivePayloadBytesPerSecond,
        greaterThan(beforeMap['awgn_-4db']!.measured.effectivePayloadBytesPerSecond),
      );

      // Verify identical JSON/CSV reproducibility across repeated benchmark runs.
      final afterRepeat = upgradedBench.runSuite(
        conditions: conditions,
        trialsPerCondition: trials,
        payloadBytes: 32,
      );
      expect(after.toJsonString(), equals(afterRepeat.toJsonString()));
      expect(after.toCsv(), equals(afterRepeat.toCsv()));
    });

    test('severe multipath, deep notches, comb fading, near-CP echoes, and combined multipath+noise+wide-CFO', () {
      const trials = 5;

      final conditions = <ChannelSimulationConfig>[
        const ChannelSimulationConfig(
          name: 'deep_notch_21_0db',
          snrDb: 0.0,
          multipathTaps: <MultipathTap>[
            MultipathTap(delaySamples: 0, gain: 1.0),
            MultipathTap(delaySamples: 21, gain: 0.98),
          ],
          leadingOffsetSamples: 512,
          seed: masterSeed + 2001,
        ),
        const ChannelSimulationConfig(
          name: 'comb_fading_480_0db',
          snrDb: 0.0,
          multipathTaps: <MultipathTap>[
            MultipathTap(delaySamples: 0, gain: 1.0),
            MultipathTap(delaySamples: 480, gain: -0.95),
          ],
          leadingOffsetSamples: 512,
          seed: masterSeed + 2002,
        ),
        const ChannelSimulationConfig(
          name: 'stronger_echo_dominant_6db',
          snrDb: 6.0,
          multipathTaps: <MultipathTap>[
            MultipathTap(delaySamples: 0, gain: 0.20),
            MultipathTap(delaySamples: 48, gain: 1.0),
          ],
          leadingOffsetSamples: 512,
          seed: masterSeed + 2003,
        ),
        const ChannelSimulationConfig(
          name: 'near_cp_940_12db',
          snrDb: 12.0,
          multipathTaps: <MultipathTap>[
            MultipathTap(delaySamples: 0, gain: 1.0),
            MultipathTap(delaySamples: 940, gain: 0.70),
          ],
          leadingOffsetSamples: 512,
          seed: masterSeed + 2004,
        ),
        const ChannelSimulationConfig(
          name: 'six_tap_0db_wide_cfo_15hz',
          snrDb: 0.0,
          cfoHz: 15.0,
          amplitudeGain: 0.75,
          multipathTaps: <MultipathTap>[
            MultipathTap(delaySamples: 0, gain: 1.0),
            MultipathTap(delaySamples: 37, gain: -0.55),
            MultipathTap(delaySamples: 113, gain: 0.42),
            MultipathTap(delaySamples: 241, gain: 0.35),
            MultipathTap(delaySamples: 479, gain: -0.28),
            MultipathTap(delaySamples: 701, gain: 0.22),
          ],
          leadingOffsetSamples: 600,
          seed: masterSeed + 2005,
        ),
      ];

      final baselineBench = OfdmChannelBenchmark(
        masterSeed: masterSeed,
        enableRobustNoiseFallback: false,
      );
      final upgradedBench = OfdmChannelBenchmark(
        masterSeed: masterSeed,
        enableRobustNoiseFallback: true,
      );

      final before = baselineBench.runSuite(
        conditions: conditions,
        trialsPerCondition: trials,
        payloadBytes: 32,
      );
      final after = upgradedBench.runSuite(
        conditions: conditions,
        trialsPerCondition: trials,
        payloadBytes: 32,
      );

      final beforeMap = {
        for (final c in before.conditions) c.config.name: c,
      };
      final afterMap = {
        for (final c in after.conditions) c.config.name: c,
      };

      expect(beforeMap['deep_notch_21_0db']!.measured.packetDeliveryRatio, 0.0);
      expect(beforeMap['comb_fading_480_0db']!.measured.packetDeliveryRatio, 0.0);
      expect(
        beforeMap['six_tap_0db_wide_cfo_15hz']!.measured.packetDeliveryRatio,
        0.0,
      );

      expect(afterMap['deep_notch_21_0db']!.measured.packetDeliveryRatio, 1.0);
      expect(afterMap['comb_fading_480_0db']!.measured.packetDeliveryRatio, 1.0);
      expect(
        afterMap['stronger_echo_dominant_6db']!.measured.packetDeliveryRatio,
        1.0,
      );
      expect(afterMap['near_cp_940_12db']!.measured.packetDeliveryRatio, 1.0);
      expect(
        afterMap['six_tap_0db_wide_cfo_15hz']!.measured.packetDeliveryRatio,
        1.0,
      );
    });

    test('causal delay-subspace LTF projector reduces channel NMSE without blurring within-CP notches', () {
      final receiver = ExperimentalRobustOfdmReceiver();
      final prng = DeterministicPrng(987654);

      // Construct exact frequency-domain response of a strong within-CP 3-tap channel.
      final taps = <(int delay, double gain)>[
        (0, 1.0),
        (48, -0.65),
        (320, 0.45),
      ];

      final hTrue = List<Complex>.generate(OfdmConfig.numActiveCarriers, (m) {
        final bin = OfdmConfig.activeBins[m];
        double re = 0.0;
        double im = 0.0;
        for (final (d, g) in taps) {
          final angle = -2.0 * math.pi * bin * d / OfdmConfig.fftSize;
          re += g * math.cos(angle);
          im += g * math.sin(angle);
        }
        return Complex(re, im);
      }, growable: false);

      final hNoisy = List<Complex>.generate(OfdmConfig.numActiveCarriers, (m) {
        return Complex(
          hTrue[m].real + 0.18 * prng.nextGaussian(),
          hTrue[m].imag + 0.18 * prng.nextGaussian(),
        );
      }, growable: false);

      final hDenoised = receiver.denoiseChannelCausal(hNoisy);

      double trueEnergy = 0.0;
      double errRaw = 0.0;
      double errDenoised = 0.0;
      for (int m = 0; m < OfdmConfig.numActiveCarriers; m++) {
        trueEnergy += hTrue[m].absSquared;
        errRaw += (hNoisy[m] - hTrue[m]).absSquared;
        errDenoised += (hDenoised[m] - hTrue[m]).absSquared;
      }

      final nmseRaw = errRaw / trueEnergy;
      final nmseDenoised = errDenoised / trueEnergy;
      expect(nmseDenoised, lessThan(nmseRaw * 0.75));
    });

    test('rejects pure noise, pure 400 Hz tone, and CRC-corrupted payloads while rescuing tone-masked frames', () {
      final modem = OfdmIntegratedModem();
      final prng = DeterministicPrng(424242);

      // 1. Pure white noise must never yield a packet.
      final whiteNoise = Float64List(32000);
      for (int i = 0; i < whiteNoise.length; i++) {
        whiteNoise[i] = 0.25 * prng.nextGaussian();
      }
      expect(
        () => modem.decodeFrame(whiteNoise),
        throwsA(isA<OfdmIntegratedException>()),
      );

      // 2. Pure out-of-band 400 Hz tone must be rejected.
      final toneOnly = Float64List(32000);
      for (int i = 0; i < toneOnly.length; i++) {
        toneOnly[i] = 0.8 * math.sin(2.0 * math.pi * 400.0 * i / 48000.0);
      }
      expect(
        () => modem.decodeFrame(toneOnly),
        throwsA(isA<OfdmIntegratedException>()),
      );

      // 3. Real frame masked by strong 400 Hz tone fails primary broadband sync,
      //    but passes cleanly via robust bandpass fallback with exact CRC verification.
      final payload = utf8.encode('Robust Tone Test!');
      final tx = modem.encodeFrame(payload, packetId: 7788);
      final masked = Float64List(tx.waveform.length + 1200);
      for (int i = 0; i < masked.length; i++) {
        masked[i] = 0.8 * math.sin(2.0 * math.pi * 400.0 * i / 48000.0);
      }
      for (int i = 0; i < tx.waveform.length; i++) {
        masked[600 + i] += tx.waveform[i];
      }

      expect(
        () => modem.decodeFrame(masked, enableRobustNoiseFallback: false),
        throwsA(isA<OfdmStageDecodeException>()),
      );
      final rescued = modem.decodeFrame(masked);
      expect(rescued.usedRobustNoiseFallback, isTrue);
      expect(rescued.packetId, 7788);
      expect(rescued.payload, payload);

      // 4. Severe payload corruption still fails CRC strictly even with DD & robust fallback.
      final corrupted = Float64List.fromList(tx.waveform);
      for (int i = tx.preambleSamples; i < corrupted.length; i++) {
        corrupted[i] = 1.5 * prng.nextGaussian();
      }
      expect(
        () => modem.decodeFrame(corrupted),
        throwsA(isA<OfdmIntegratedException>()),
      );
    });
  });
}
