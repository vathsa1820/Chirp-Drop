import 'dart:math' as math;
import 'dart:typed_data';

import 'fft.dart';
import 'ofdm_config.dart';
import 'ofdm_preamble.dart';

/// Exception thrown on invalid CFO estimation/correction inputs or low active energy.
class OfdmCfoException implements Exception {
  const OfdmCfoException(this.message);

  final String message;

  @override
  String toString() => 'OfdmCfoException: $message';
}

/// Telemetry returned by [OfdmCfoEstimator.estimateAndCorrectCfo].
class CfoResult {
  const CfoResult({
    required this.estimatedCfoHz,
    required this.residualCfoHz,
    required this.phaseDiffBeforeRad,
    required this.phaseDiffAfterRad,
    required this.ltfRelErrorBefore,
    required this.ltfRelErrorAfter,
  });

  final double estimatedCfoHz;
  final double residualCfoHz;
  final double phaseDiffBeforeRad;
  final double phaseDiffAfterRad;
  final double ltfRelErrorBefore;
  final double ltfRelErrorAfter;
}

/// Carrier-frequency offset (CFO) estimator and corrector matching
/// `ChirpDrop_OFDM_Lab/ofdm_cfo.py`:
/// - Uses repeated 2048-sample LTF symbols across the 96 active subcarriers.
/// - Preserves exact `angle(vdot(y1, y2)) * fs / (2*pi*N)` sign convention.
/// - Applies Hilbert analytic mixing with 2x FFT padding to limit circular edge wrap.
/// - Unambiguous fractional CFO range: `±11.71875 Hz` at `48 kHz` (`fs / (2 * 2048)`).
class OfdmCfoEstimator {
  const OfdmCfoEstimator();

  static const int defaultCpBackoff = 64;
  static const double minActiveEnergy = 1e-12;
  static const double maxFractionalCfoHz =
      OfdmConfig.sampleRate / (2.0 * OfdmConfig.fftSize); // 11.71875 Hz

  void _validateSamples(List<double> samples, int minLength) {
    if (samples.isEmpty || samples.length < minLength) {
      throw OfdmCfoException(
        'samples length (${samples.length}) is shorter than required '
        '$minLength samples.',
      );
    }
    for (int i = 0; i < samples.length; i++) {
      if (!samples[i].isFinite) {
        throw OfdmCfoException('samples contains NaN or Infinity at $i.');
      }
    }
  }

  double _validateSampleRate(int sampleRate) {
    if (sampleRate <= 0) {
      throw OfdmCfoException(
        'sampleRate must be positive, got $sampleRate.',
      );
    }
    return sampleRate.toDouble();
  }

  /// Computes complex analytic signal via a 2x-padded frequency-domain Hilbert transform.
  List<Complex> hilbertAnalytic(List<double> signal) {
    _validateSamples(signal, 2);
    final length = signal.length;
    final nfft = _nextPow2(math.max(4, 2 * length));
    final fft = Radix2Fft.forSize(nfft);

    final re = Float64List(nfft);
    final im = Float64List(nfft);
    for (int i = 0; i < length; i++) {
      re[i] = signal[i];
    }
    fft.transformInPlace(re, im, inverse: false);

    final half = nfft ~/ 2;
    for (int k = 1; k < half; k++) {
      re[k] *= 2.0;
      im[k] *= 2.0;
    }
    for (int k = half + 1; k < nfft; k++) {
      re[k] = 0.0;
      im[k] = 0.0;
    }
    fft.transformInPlace(re, im, inverse: true);

    return List<Complex>.generate(
      length,
      (i) => Complex(re[i], im[i]),
      growable: false,
    );
  }

  /// Shifts a real signal by `+cfoHz` using an analytic Hilbert mixer (test/sim helper).
  Float64List applyCfo(
    List<double> samples,
    double cfoHz, {
    int sampleRate = OfdmConfig.sampleRate,
  }) {
    _validateSamples(samples, 2);
    if (!cfoHz.isFinite) {
      throw OfdmCfoException('cfoHz must be finite, got $cfoHz.');
    }
    final rate = _validateSampleRate(sampleRate);
    if (cfoHz == 0.0) {
      return Float64List.fromList(samples);
    }

    final analytic = hilbertAnalytic(samples);
    final out = Float64List(samples.length);
    final omega = 2.0 * math.pi * cfoHz / rate;
    for (int n = 0; n < samples.length; n++) {
      final a = analytic[n];
      final angle = omega * n;
      final c = math.cos(angle);
      final s = math.sin(angle);
      out[n] = a.real * c - a.imag * s;
    }
    return out;
  }

  /// Removes estimated carrier-frequency offset [cfoHz] via analytic mixing.
  Float64List correctCfo(
    List<double> samples,
    double cfoHz, {
    int sampleRate = OfdmConfig.sampleRate,
  }) {
    if (!cfoHz.isFinite) {
      throw OfdmCfoException('cfoHz must be finite, got $cfoHz.');
    }
    return applyCfo(samples, -cfoHz, sampleRate: sampleRate);
  }

  /// Extracts the two repeated 2048-sample LTF windows following chirp + guard + CP - [cpBackoff].
  ({Float64List ltf1, Float64List ltf2}) extractLtfSymbols(
    List<double> samples, {
    int chirpIndex = 0,
    int cpBackoff = 0,
  }) {
    _validateSamples(samples, OfdmPreamble.preambleSamples);
    if (chirpIndex < 0) {
      throw OfdmCfoException(
        'chirpIndex must be non-negative, got $chirpIndex.',
      );
    }
    if (cpBackoff < 0 || cpBackoff > OfdmConfig.cpLen ~/ 2) {
      throw OfdmCfoException(
        'cpBackoff must be in [0, ${OfdmConfig.cpLen ~/ 2}], got $cpBackoff.',
      );
    }

    final ltf1Start =
        chirpIndex +
        OfdmPreamble.chirpSamples +
        OfdmPreamble.guardSamples +
        OfdmConfig.cpLen -
        cpBackoff;
    final ltf2Start = ltf1Start + OfdmConfig.fftSize;
    final ltf2End = ltf2Start + OfdmConfig.fftSize;
    if (ltf2End > samples.length) {
      throw OfdmCfoException(
        'Insufficient samples for LTF extraction: need index $ltf2End, '
        'got ${samples.length}.',
      );
    }

    final ltf1 = Float64List(OfdmConfig.fftSize);
    final ltf2 = Float64List(OfdmConfig.fftSize);
    for (int i = 0; i < OfdmConfig.fftSize; i++) {
      ltf1[i] = samples[ltf1Start + i];
      ltf2[i] = samples[ltf2Start + i];
    }
    return (ltf1: ltf1, ltf2: ltf2);
  }

  /// Estimates fractional CFO (Hz) and active-bin phase difference (rad) from two LTF symbols.
  ({double cfoHz, double phaseDiffRad}) estimateCfo(
    Float64List ltf1,
    Float64List ltf2, {
    int sampleRate = OfdmConfig.sampleRate,
  }) {
    _validateSamples(ltf1, OfdmConfig.fftSize);
    _validateSamples(ltf2, OfdmConfig.fftSize);
    if (ltf1.length != OfdmConfig.fftSize || ltf2.length != OfdmConfig.fftSize) {
      throw OfdmCfoException(
        'Expected ${OfdmConfig.fftSize}-sample LTF symbols, '
        'got ${ltf1.length} and ${ltf2.length}.',
      );
    }
    final rate = _validateSampleRate(sampleRate);

    final fft = Radix2Fft.forSize(OfdmConfig.fftSize);
    final y1Spec = fft.fftReal(ltf1);
    final y2Spec = fft.fftReal(ltf2);

    double e1 = 0.0;
    double e2 = 0.0;
    double dotRe = 0.0;
    double dotIm = 0.0;

    // NumPy `np.vdot(y1, y2)` = sum(conj(y1[k]) * y2[k]) across ACTIVE_BINS.
    for (final bin in OfdmConfig.activeBins) {
      final a = y1Spec[bin];
      final b = y2Spec[bin];
      e1 += a.absSquared;
      e2 += b.absSquared;
      final prod = a.conj * b;
      dotRe += prod.real;
      dotIm += prod.imag;
    }

    if (e1 <= minActiveEnergy || e2 <= minActiveEnergy) {
      throw const OfdmCfoException(
        'Insufficient active-subcarrier energy in LTF symbols for CFO estimation.',
      );
    }

    final phaseDiff = math.atan2(dotIm, dotRe);
    final cfoHz = phaseDiff * rate / (2.0 * math.pi * OfdmConfig.fftSize);
    return (cfoHz: cfoHz, phaseDiffRad: phaseDiff);
  }

  /// Measures normalized RMS discrepancy `||ltf2 - ltf1|| / ||ltf1||`.
  double measureLtfRelativeError(Float64List ltf1, Float64List ltf2) {
    double sumSq1 = 0.0;
    double sumSqDiff = 0.0;
    for (int i = 0; i < ltf1.length; i++) {
      final v1 = ltf1[i];
      final diff = ltf2[i] - v1;
      sumSq1 += v1 * v1;
      sumSqDiff += diff * diff;
    }
    final norm1 = math.sqrt(sumSq1);
    if (norm1 <= 0.0) return double.infinity;
    return math.sqrt(sumSqDiff) / norm1;
  }

  /// Extracts repeated LTF windows at [chirpIndex], estimates fractional CFO,
  /// and corrects [samples].
  ({Float64List corrected, CfoResult result}) estimateAndCorrectCfo(
    List<double> samples, {
    int chirpIndex = 0,
    int cpBackoff = defaultCpBackoff,
    int sampleRate = OfdmConfig.sampleRate,
  }) {
    _validateSamples(samples, OfdmPreamble.preambleSamples);
    final before = extractLtfSymbols(
      samples,
      chirpIndex: chirpIndex,
      cpBackoff: cpBackoff,
    );
    final est = estimateCfo(
      before.ltf1,
      before.ltf2,
      sampleRate: sampleRate,
    );
    final relErrBefore = measureLtfRelativeError(before.ltf1, before.ltf2);

    final corrected = correctCfo(
      samples,
      est.cfoHz,
      sampleRate: sampleRate,
    );
    final after = extractLtfSymbols(
      corrected,
      chirpIndex: chirpIndex,
      cpBackoff: cpBackoff,
    );
    final residual = estimateCfo(
      after.ltf1,
      after.ltf2,
      sampleRate: sampleRate,
    );
    final relErrAfter = measureLtfRelativeError(after.ltf1, after.ltf2);

    return (
      corrected: corrected,
      result: CfoResult(
        estimatedCfoHz: est.cfoHz,
        residualCfoHz: residual.cfoHz,
        phaseDiffBeforeRad: est.phaseDiffRad,
        phaseDiffAfterRad: residual.phaseDiffRad,
        ltfRelErrorBefore: relErrBefore,
        ltfRelErrorAfter: relErrAfter,
      ),
    );
  }

  static int _nextPow2(int value) {
    int n = 1;
    while (n < value) {
      n <<= 1;
    }
    return n;
  }
}
