import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/modem.dart';
import 'package:flutter_test/flutter_test.dart';

double _nextGaussian(math.Random rng) {
  final u1 = math.max(rng.nextDouble(), 1e-12);
  final u2 = rng.nextDouble();
  return math.sqrt(-2.0 * math.log(u1)) * math.cos(2.0 * math.pi * u2);
}

Float64List _addAwgnToSignal(
  List<double> signal,
  double snrDb,
  math.Random rng, {
  double? referenceSignalRms,
}) {
  double rms;
  if (referenceSignalRms != null) {
    rms = referenceSignalRms;
  } else {
    double sumSq = 0.0;
    for (final s in signal) {
      sumSq += s * s;
    }
    rms = math.sqrt(sumSq / signal.length);
  }
  final noiseStd = rms / math.sqrt(math.pow(10.0, snrDb / 10.0));
  final out = Float64List(signal.length);
  for (int i = 0; i < signal.length; i++) {
    out[i] = signal[i] + _nextGaussian(rng) * noiseStd;
  }
  return out;
}

Float64List _applyMultipath(
  List<double> signal,
  List<(int delaySamples, double gain)> taps,
) {
  final out = Float64List(signal.length);
  for (final (delay, gain) in taps) {
    for (int i = delay; i < signal.length; i++) {
      out[i] += gain * signal[i - delay];
    }
  }
  return out;
}

void main() {
  const sync = OfdmSynchronizer();
  const cfo = OfdmCfoEstimator();
  const ltfEst = OfdmLtfEstimator();

  group('Hybrid Preamble Generator & Python Reference Compatibility', () {
    test('verifies exact 8544-sample preamble geometry and zero guard interval', () {
      expect(OfdmPreamble.chirpSamples, 2400);
      expect(OfdmPreamble.guardSamples, 1024);
      expect(OfdmPreamble.ltfSamples, 5120);
      expect(OfdmPreamble.preambleSamples, 8544);

      final preOut = OfdmPreamble.generateHybridPreamble();
      final pre = preOut.waveform;
      final stats = preOut.stats;

      expect(pre.length, 8544);
      expect(stats.sampleRate, 48000);
      expect(stats.totalSamples, 8544);
      expect(stats.durationSeconds, closeTo(0.178, 1e-9));
      expect(stats.chirpSamples, 2400);
      expect(stats.guardSamples, 1024);
      expect(stats.ltfSamples, 5120);

      // Chirp taper ends cleanly at 0.0
      expect(pre[0], 0.0);
      expect(pre[2399].abs(), lessThan(1e-7));

      // Guard interval strictly zero
      for (int i = 2400; i < 3424; i++) {
        expect(pre[i], 0.0);
      }

      // LTF CP (3424..4448) equals tail of LTF1 (5472..6496)
      for (int i = 0; i < 1024; i++) {
        expect(pre[3424 + i], pre[5472 + i]);
      }

      // LTF1 (4448..6496) and LTF2 (6496..8544) are identical repeated training symbols
      for (int i = 0; i < 2048; i++) {
        expect(pre[4448 + i], pre[6496 + i]);
      }
    });

    test('matches Python ofdm_preamble.py reference stats and sample vectors', () {
      final preOut = OfdmPreamble.generateHybridPreamble();
      final stats = preOut.stats;
      final chirp = OfdmPreamble.generateSyncChirp();
      final ltf = OfdmPreamble.generateLtf();

      expect(stats.chirpPeak, closeTo(0.4999995, 1e-6));
      expect(stats.ltfPeak, closeTo(0.4999995, 1e-6));
      expect(stats.ltfRms, closeTo(0.271426, 1e-6));
      expect(stats.ltfPaprDb, closeTo(5.30636, 1e-4));
      expect(stats.preambleRms, closeTo(0.2735994, 1e-6));

      const expChirpFirst8 = <double>[
        0.0, 3.4e-6, 2.65e-5, 8.76e-5, 0.0002017, 0.0003791, 0.0006245, 0.0009359,
      ];
      const expChirpMid8 = <double>[
        0.3535531, 0.2298781, 0.084551, -0.0687857, -0.2157082, -0.3423676, -0.4367982, -0.4900506,
      ];
      const expChirpLast8 = <double>[
        -0.0005207, -4.8e-5, 0.000206, 0.0002579, 0.0001862, 8.4e-5, 1.7e-5, 0.0,
      ];
      const expLtfFirst8 = <double>[
        0.2712971, 0.1784471, 0.0722185, -0.0381123, -0.1432053, -0.2343533, -0.3040942, -0.3467255,
      ];
      const expLtf1First8 = <double>[
        0.2712971, 0.1763774, 0.0681818, -0.0368926, -0.123274, -0.1791493, -0.198687, -0.18311,
      ];

      for (int i = 0; i < 8; i++) {
        expect(chirp[i], closeTo(expChirpFirst8[i], 1e-6));
        expect(chirp[1200 + i], closeTo(expChirpMid8[i], 1e-6));
        expect(chirp[2400 - 8 + i], closeTo(expChirpLast8[i], 1e-6));
        expect(ltf[i], closeTo(expLtfFirst8[i], 1e-6));
        expect(ltf[1024 + i], closeTo(expLtf1First8[i], 1e-6));
      }
    });
  });

  group('Chirp Synchronization Detector', () {
    final pre = OfdmPreamble.generateHybridPreamble().waveform;

    test('detects preamble accurately at multiple leading sample offsets and bursts', () {
      for (final offset in <int>[0, 128, 5000, 16000]) {
        final buf = Float64List(offset + pre.length + 1000);
        for (int i = 0; i < pre.length; i++) {
          buf[offset + i] = pre[i];
        }
        final hit = sync.detectChirp(buf);
        expect(hit, isNotNull);
        expect((hit!.sampleIndex - offset).abs(), lessThanOrEqualTo(1));
        expect(hit.confidence, greaterThan(0.99));
      }

      // Multiple distinct bursts in one recording
      const off1 = 400;
      const off2 = 15000;
      final multi = Float64List(off2 + pre.length + 500);
      for (int i = 0; i < pre.length; i++) {
        multi[off1 + i] = pre[i];
        multi[off2 + i] = pre[i];
      }
      final hits = sync.detectChirps(multi);
      expect(hits.length, 2);
      expect((hits[0].sampleIndex - off1).abs(), lessThanOrEqualTo(1));
      expect((hits[1].sampleIndex - off2).abs(), lessThanOrEqualTo(1));
    });

    test('detects chirp under AWGN and selects direct path despite stronger echo', () {
      final rng = math.Random(2026);
      const offset = 1500;
      final padded = Float64List(offset + pre.length + 1000);
      for (int i = 0; i < pre.length; i++) {
        padded[offset + i] = pre[i];
      }

      // AWGN detection at 20 dB and 8 dB SNR (measured relative to preamble RMS)
      final preRms = OfdmPreamble.generateHybridPreamble().stats.preambleRms;
      for (final snrDb in <double>[20.0, 8.0]) {
        final noisy = _addAwgnToSignal(
          padded,
          snrDb,
          rng,
          referenceSignalRms: preRms,
        );
        final hit = sync.detectChirp(noisy);
        expect(hit, isNotNull, reason: 'SNR $snrDb dB');
        expect((hit!.sampleIndex - offset).abs(), lessThanOrEqualTo(3));
      }

      // Stronger echo (gain 1.0 at +280 samples) than direct path (gain 0.55 at +0)
      final mpStrongerEcho = _applyMultipath(padded, <(int, double)>[
        (0, 0.55),
        (280, 1.0),
      ]);
      final hitMp = sync.detectChirp(mpStrongerEcho);
      expect(hitMp, isNotNull);
      expect((hitMp!.sampleIndex - offset).abs(), lessThanOrEqualTo(2));
      expect(
        (hitMp.clusterPeakIndex - (offset + 280)).abs(),
        lessThanOrEqualTo(5),
      );
    });

    test('rejects silence, pure white noise, 400 Hz tone, and invalid inputs', () {
      final rng = math.Random(7);
      final silence = Float64List(12000);
      expect(sync.detectChirp(silence), isNull);

      final noise = Float64List.fromList(
        List<double>.generate(12000, (_) => 0.1 * _nextGaussian(rng)),
      );
      expect(sync.detectChirp(noise), isNull);

      final tone400Hz = Float64List.fromList(
        List<double>.generate(
          12000,
          (n) => 0.4 * math.sin(2.0 * math.pi * 400.0 * n / 48000.0),
        ),
      );
      expect(sync.detectChirp(tone400Hz), isNull);

      expect(
        () => sync.detectChirp(Float64List(100)),
        throwsA(isA<OfdmSyncException>()),
      );
      expect(
        () => sync.detectChirp(silence, threshold: 0.0),
        throwsA(isA<OfdmSyncException>()),
      );
      expect(
        () => sync.detectChirp(Float64List.fromList(<double>[...silence, double.nan])),
        throwsA(isA<OfdmSyncException>()),
      );
    });
  });

  group('CFO Estimator, Correction & LTF Channel Estimation', () {
    final pre = OfdmPreamble.generateHybridPreamble().waveform;

    test('matches Python ofdm_cfo.py and ofdm_ltf_estimator.py golden vector at +2.5 Hz', () {
      const offset = 500;
      final sigOff = Float64List(offset + pre.length + 1000);
      for (int i = 0; i < pre.length; i++) {
        sigOff[offset + i] = pre[i];
      }

      final sigCfo = cfo.applyCfo(sigOff, 2.5);
      final hit = sync.detectChirp(sigCfo)!;
      expect(hit.sampleIndex, 498);
      expect(hit.confidence, closeTo(0.999528, 1e-4));

      final cfoOut = cfo.estimateAndCorrectCfo(
        sigCfo,
        chirpIndex: hit.sampleIndex,
        cpBackoff: OfdmCfoEstimator.defaultCpBackoff,
      );
      expect(cfoOut.result.estimatedCfoHz, closeTo(2.502958, 1e-3));
      expect(cfoOut.result.residualCfoHz, closeTo(-0.002957, 1e-3));
      expect(cfoOut.result.phaseDiffBeforeRad, closeTo(0.670999, 1e-3));
      expect(cfoOut.result.ltfRelErrorBefore, closeTo(0.65847, 1e-3));
      expect(cfoOut.result.ltfRelErrorAfter, closeTo(0.000793, 1e-3));

      final ch = ltfEst.estimateChannel(
        cfoOut.corrected,
        chirpIndex: hit.sampleIndex,
        cpBackoff: OfdmCfoEstimator.defaultCpBackoff,
      );
      expect(ch.meanMagnitude, closeTo(1.0, 1e-3));
      expect(ch.dynamicRangeDb, closeTo(0.004221, 1e-2));
      expect(ch.inbandEnergyRatio, closeTo(1.0, 1e-4));
      expect(ch.ltfPairConsistency, closeTo(0.00079276, 1e-3));

      const expectedFirst4 = <(double, double)>[
        (0.948379, -0.316111),
        (0.946549, -0.321999),
        (0.944628, -0.327859),
        (0.942654, -0.333703),
      ];
      for (int i = 0; i < 4; i++) {
        expect(ch.hComplex[i].real, closeTo(expectedFirst4[i].$1, 1e-3));
        expect(ch.hComplex[i].imag, closeTo(expectedFirst4[i].$2, 1e-3));
      }
    });

    test('estimates and corrects positive and negative CFO within +-11.71875 Hz', () {
      expect(OfdmCfoEstimator.maxFractionalCfoHz, closeTo(11.71875, 1e-9));

      const offset = 600;
      final sig = Float64List(offset + pre.length + 600);
      for (int i = 0; i < pre.length; i++) {
        sig[offset + i] = pre[i];
      }

      for (final targetCfo in <double>[0.0, 0.5, -0.5, 2.5, -2.5, 8.0, -8.0]) {
        final impaired = cfo.applyCfo(sig, targetCfo);
        final res = cfo.estimateAndCorrectCfo(
          impaired,
          chirpIndex: offset,
          cpBackoff: OfdmCfoEstimator.defaultCpBackoff,
        );
        expect(
          (res.result.estimatedCfoHz - targetCfo).abs(),
          lessThan(0.05),
          reason: 'CFO $targetCfo Hz estimation error must be < 0.05 Hz',
        );
        expect(res.result.residualCfoHz.abs(), lessThan(0.02));
        if (targetCfo != 0.0) {
          expect(
            res.result.ltfRelErrorAfter,
            lessThan(res.result.ltfRelErrorBefore * 0.05),
          );
        }
      }
    });

    test('dense LTF estimator recovers true multipath channel & survives combined CFO+multipath+AWGN', () {
      final taps = <(int, double)>[(0, 1.0), (180, 0.45), (420, 0.25)];
      final hTrue = ltfEst.trueChannelActiveResponse(taps);

      // 1. Exact aligned multipath channel check (NMSE should be near machine precision)
      const offset = 1000;
      final cleanBuf = Float64List(offset + pre.length + 1000);
      for (int i = 0; i < pre.length; i++) {
        cleanBuf[offset + i] = pre[i];
      }
      final mpOnly = _applyMultipath(cleanBuf, taps);
      final chMp = ltfEst.estimateChannel(
        mpOnly,
        chirpIndex: offset,
        cpBackoff: OfdmCfoEstimator.defaultCpBackoff,
      );
      expect(ltfEst.computeChannelNmse(chMp.hComplex, hTrue), lessThan(1e-5));
      expect(chMp.dynamicRangeDb, greaterThan(3.0));

      // 2. Combined multipath + CFO (+3.5 Hz) + 20 dB AWGN with automatic sync
      final rng = math.Random(12345);
      final mpCfo = cfo.applyCfo(mpOnly, 3.5);
      final preRms = OfdmPreamble.generateHybridPreamble().stats.preambleRms;
      final combined = _addAwgnToSignal(
        mpCfo,
        20.0,
        rng,
        referenceSignalRms: preRms,
      );

      final hit = sync.detectChirp(combined);
      expect(hit, isNotNull);
      // Linear FM chirp exhibits range-Doppler shift (~-1 sample/Hz CFO), remaining
      // well inside DEFAULT_CP_BACKOFF=64.
      expect((hit!.sampleIndex - offset).abs(), lessThanOrEqualTo(6));

      final cfoCorrected = cfo.estimateAndCorrectCfo(
        combined,
        chirpIndex: hit.sampleIndex,
        cpBackoff: OfdmCfoEstimator.defaultCpBackoff,
      );
      expect((cfoCorrected.result.estimatedCfoHz - 3.5).abs(), lessThan(0.25));
      expect(cfoCorrected.result.residualCfoHz.abs(), lessThan(0.15));

      final chCombined = ltfEst.estimateChannel(
        cfoCorrected.corrected,
        chirpIndex: hit.sampleIndex,
        cpBackoff: OfdmCfoEstimator.defaultCpBackoff,
      );
      expect(chCombined.inbandEnergyRatio, greaterThan(0.8));
      final deltaIdx = hit.sampleIndex - offset;
      final hShifted = List<Complex>.generate(96, (m) {
        final bin = OfdmConfig.activeBins[m];
        final ang = 2.0 * math.pi * bin * deltaIdx / OfdmConfig.fftSize;
        return hTrue[m] * Complex(math.cos(ang), math.sin(ang));
      });
      expect(ltfEst.computeChannelNmse(chCombined.hComplex, hShifted), lessThan(0.02));
      for (int m = 0; m < 96; m++) {
        expect((chCombined.magnitude[m] - hTrue[m].abs).abs(), lessThan(0.20));
      }
    });
  });
}
