import 'dart:math' as math;
import 'dart:typed_data';

import 'fft.dart';
import 'ofdm_cfo.dart';
import 'ofdm_config.dart';
import 'ofdm_preamble.dart';

/// Exception thrown when LTF channel estimation inputs or active-band ratios fail.
class OfdmChannelEstimationException implements Exception {
  const OfdmChannelEstimationException(this.message);

  final String message;

  @override
  String toString() => 'OfdmChannelEstimationException: $message';
}

/// Complex channel frequency response and diagnostics across all 96 active bins,
/// matching `LtfChannelEstimate` in `ChirpDrop_OFDM_Lab/ofdm_ltf_estimator.py`.
class LtfChannelEstimate {
  const LtfChannelEstimate({
    required this.activeBins,
    required this.frequenciesHz,
    required this.hComplex,
    required this.magnitude,
    required this.phaseRad,
    required this.unwrappedPhaseRad,
    required this.hLtf1,
    required this.hLtf2,
    required this.averaged,
    required this.cpBackoff,
    required this.meanMagnitude,
    required this.minMagnitude,
    required this.maxMagnitude,
    required this.dynamicRangeDb,
    required this.ltfPairConsistency,
    required this.estimatedSnrDb,
    required this.inbandEnergyRatio,
  });

  final List<int> activeBins;
  final Float64List frequenciesHz;
  final List<Complex> hComplex;
  final Float64List magnitude;
  final Float64List phaseRad;
  final Float64List unwrappedPhaseRad;
  final List<Complex> hLtf1;
  final List<Complex> hLtf2;
  final bool averaged;
  final int cpBackoff;
  final double meanMagnitude;
  final double minMagnitude;
  final double maxMagnitude;
  final double dynamicRangeDb;
  final double ltfPairConsistency;
  final double estimatedSnrDb;
  final double inbandEnergyRatio;
}

/// Dense 96-subcarrier LTF channel estimator matching
/// `ChirpDrop_OFDM_Lab/ofdm_ltf_estimator.py`.
class OfdmLtfEstimator {
  const OfdmLtfEstimator();

  static const double minInbandEnergyRatio = 0.5;
  static const double minActiveEnergy = 1e-12;
  static const OfdmCfoEstimator _cfo = OfdmCfoEstimator();

  static final List<Complex> _cachedDefaultRefSpectrum =
      _computeReferenceLtfActiveSpectrum(OfdmConfig.defaultAmplitude);

  /// Returns exact transmitted LTF FFT bins on [OfdmConfig.activeBins] for
  /// unit-gain calibration at [amplitude].
  List<Complex> getReferenceLtfActiveSpectrum({
    double amplitude = OfdmConfig.defaultAmplitude,
  }) {
    if (!amplitude.isFinite || amplitude <= 0.0 || amplitude > 1.0) {
      throw OfdmChannelEstimationException(
        'amplitude must be in (0.0, 1.0], got $amplitude.',
      );
    }
    if (amplitude == OfdmConfig.defaultAmplitude) {
      return _cachedDefaultRefSpectrum;
    }
    return _computeReferenceLtfActiveSpectrum(amplitude);
  }

  static List<Complex> _computeReferenceLtfActiveSpectrum(double amplitude) {

    final refLtf = OfdmPreamble.generateLtf(amplitude: amplitude);
    final useful = Float64List(OfdmConfig.fftSize);
    for (int i = 0; i < OfdmConfig.fftSize; i++) {
      useful[i] = refLtf[OfdmConfig.cpLen + i];
    }
    final spec = Radix2Fft.forSize(OfdmConfig.fftSize).fftReal(useful);
    return List<Complex>.generate(
      OfdmConfig.activeBins.length,
      (i) => spec[OfdmConfig.activeBins[i]],
      growable: false,
    );
  }

  /// Estimates dense complex `H[k]` across all 96 active subcarriers from two
  /// extracted 2048-sample LTF symbols, compensating for [cpBackoff] sample advance.
  LtfChannelEstimate estimateChannelFromSymbols(
    Float64List ltf1,
    Float64List ltf2, {
    int cpBackoff = OfdmCfoEstimator.defaultCpBackoff,
    bool average = true,
    double referenceAmplitude = OfdmConfig.defaultAmplitude,
    double minInbandRatio = minInbandEnergyRatio,
  }) {
    if (ltf1.length != OfdmConfig.fftSize || ltf2.length != OfdmConfig.fftSize) {
      throw OfdmChannelEstimationException(
        'Expected ${OfdmConfig.fftSize}-sample LTF symbols, '
        'got ${ltf1.length} and ${ltf2.length}.',
      );
    }
    for (int i = 0; i < OfdmConfig.fftSize; i++) {
      if (!ltf1[i].isFinite || !ltf2[i].isFinite) {
        throw OfdmChannelEstimationException(
          'LTF symbols contain NaN or Infinity at $i.',
        );
      }
    }
    if (cpBackoff < 0 || cpBackoff > OfdmConfig.cpLen ~/ 2) {
      throw OfdmChannelEstimationException(
        'cpBackoff must be in [0, ${OfdmConfig.cpLen ~/ 2}], got $cpBackoff.',
      );
    }
    if (!minInbandRatio.isFinite ||
        minInbandRatio < 0.0 ||
        minInbandRatio > 1.0) {
      throw OfdmChannelEstimationException(
        'minInbandRatio must be in [0.0, 1.0], got $minInbandRatio.',
      );
    }

    final fft = Radix2Fft.forSize(OfdmConfig.fftSize);
    final spec1 = fft.fftReal(ltf1);
    final spec2 = fft.fftReal(ltf2);

    final ratio1 = _computeInbandRatio(spec1);
    final ratio2 = _computeInbandRatio(spec2);
    final inbandRatio = 0.5 * (ratio1 + ratio2);

    final numActive = OfdmConfig.activeBins.length;
    final y1 = List<Complex>.filled(numActive, Complex.zero);
    final y2 = List<Complex>.filled(numActive, Complex.zero);
    double e1 = 0.0;
    double e2 = 0.0;
    for (int m = 0; m < numActive; m++) {
      final b = OfdmConfig.activeBins[m];
      y1[m] = spec1[b];
      y2[m] = spec2[b];
      e1 += y1[m].absSquared;
      e2 += y2[m].absSquared;
    }

    if (e1 <= minActiveEnergy || e2 <= minActiveEnergy) {
      throw const OfdmChannelEstimationException(
        'LTF symbols contain insufficient active-subcarrier energy.',
      );
    }
    if (inbandRatio < minInbandRatio) {
      throw OfdmChannelEstimationException(
        'Invalid LTF spectrum: inbandEnergyRatio=${inbandRatio.toStringAsFixed(3)} '
        'is below minimum $minInbandRatio.',
      );
    }

    final refActive = getReferenceLtfActiveSpectrum(
      amplitude: referenceAmplitude,
    );
    final h1 = List<Complex>.filled(numActive, Complex.zero);
    final h2 = List<Complex>.filled(numActive, Complex.zero);
    final hAvg = List<Complex>.filled(numActive, Complex.zero);

    for (int m = 0; m < numActive; m++) {
      final binIdx = OfdmConfig.activeBins[m];
      final angle = 2.0 * math.pi * binIdx * cpBackoff / OfdmConfig.fftSize;
      final phaseComp = Complex(math.cos(angle), math.sin(angle));

      final est1 = (y1[m] / refActive[m]) * phaseComp;
      final est2 = (y2[m] / refActive[m]) * phaseComp;
      h1[m] = est1;
      h2[m] = est2;
      hAvg[m] = Complex(
        0.5 * (est1.real + est2.real),
        0.5 * (est1.imag + est2.imag),
      );
    }

    final hComplex = average ? hAvg : h1;
    final magnitude = Float64List(numActive);
    final phaseRad = Float64List(numActive);
    final frequenciesHz = Float64List(numActive);

    double sumMag = 0.0;
    double minMag = double.infinity;
    double maxMag = 0.0;
    double avgNormSq = 0.0;
    double diffSumSq = 0.0;
    double totalPowerSum = 0.0;

    for (int m = 0; m < numActive; m++) {
      final h = hComplex[m];
      final mag = h.abs;
      magnitude[m] = mag;
      phaseRad[m] = math.atan2(h.imag, h.real);
      frequenciesHz[m] =
          OfdmConfig.activeBins[m] * (OfdmConfig.sampleRate / OfdmConfig.fftSize);

      sumMag += mag;
      if (mag < minMag) minMag = mag;
      if (mag > maxMag) maxMag = mag;

      avgNormSq += hAvg[m].absSquared;
      diffSumSq += (h2[m] - h1[m]).absSquared;
      totalPowerSum += h.absSquared;
    }

    final unwrappedPhaseRad = _unwrapPhase(phaseRad);
    final meanMag = sumMag / numActive;
    final dynRangeDb = maxMag > 0.0
        ? 20.0 * math.log(maxMag / math.max(minMag, 1e-12)) / math.ln10
        : 0.0;

    final avgNorm = math.sqrt(avgNormSq);
    final diffNorm = math.sqrt(diffSumSq);
    final pairConsistency =
        avgNorm > 0.0 ? diffNorm / avgNorm : double.infinity;

    final diffPower = diffSumSq / numActive;
    final noisePower = average ? diffPower / 4.0 : diffPower / 2.0;
    final totalPower = totalPowerSum / numActive;
    final double estSnrDb;
    if (noisePower <= 1e-18) {
      estSnrDb = double.infinity;
    } else {
      final sigPower = math.max(totalPower - noisePower, 1e-18);
      estSnrDb = 10.0 * math.log(sigPower / noisePower) / math.ln10;
    }

    return LtfChannelEstimate(
      activeBins: OfdmConfig.activeBins,
      frequenciesHz: frequenciesHz,
      hComplex: List<Complex>.unmodifiable(hComplex),
      magnitude: magnitude,
      phaseRad: phaseRad,
      unwrappedPhaseRad: unwrappedPhaseRad,
      hLtf1: List<Complex>.unmodifiable(h1),
      hLtf2: List<Complex>.unmodifiable(h2),
      averaged: average,
      cpBackoff: cpBackoff,
      meanMagnitude: meanMag,
      minMagnitude: minMag,
      maxMagnitude: maxMag,
      dynamicRangeDb: dynRangeDb,
      ltfPairConsistency: pairConsistency,
      estimatedSnrDb: estSnrDb,
      inbandEnergyRatio: inbandRatio,
    );
  }

  /// Extracts repeated LTF windows at [chirpIndex] with [cpBackoff] and
  /// estimates complex `H[k]` across all 96 active subcarriers.
  LtfChannelEstimate estimateChannel(
    List<double> samples, {
    int chirpIndex = 0,
    int cpBackoff = OfdmCfoEstimator.defaultCpBackoff,
    bool average = true,
    double referenceAmplitude = OfdmConfig.defaultAmplitude,
    double minInbandRatio = minInbandEnergyRatio,
  }) {
    final extracted = _cfo.extractLtfSymbols(
      samples,
      chirpIndex: chirpIndex,
      cpBackoff: cpBackoff,
    );
    return estimateChannelFromSymbols(
      extracted.ltf1,
      extracted.ltf2,
      cpBackoff: cpBackoff,
      average: average,
      referenceAmplitude: referenceAmplitude,
      minInbandRatio: minInbandRatio,
    );
  }

  /// Computes ideal ground-truth `H[k]` on `ACTIVE_BINS` from FIR taps `(delay, gain)`.
  List<Complex> trueChannelActiveResponse(
    List<(int delaySamples, double gain)> taps,
  ) {
    if (taps.isEmpty) {
      throw const OfdmChannelEstimationException('taps must not be empty.');
    }
    final ir = Float64List(OfdmConfig.fftSize);
    for (final (delay, gain) in taps) {
      if (delay >= 0 && delay < OfdmConfig.fftSize) {
        ir[delay] += gain;
      }
    }
    final spec = Radix2Fft.forSize(OfdmConfig.fftSize).fftReal(ir);
    return List<Complex>.generate(
      OfdmConfig.activeBins.length,
      (i) => spec[OfdmConfig.activeBins[i]],
      growable: false,
    );
  }

  /// Computes Normalized Mean Square Error `||hEst - hTrue||^2 / ||hTrue||^2`.
  double computeChannelNmse(List<Complex> hEst, List<Complex> hTrue) {
    if (hEst.length != hTrue.length || hTrue.isEmpty) {
      throw const OfdmChannelEstimationException(
        'hEst and hTrue must have matching non-empty lengths.',
      );
    }
    double numSum = 0.0;
    double denSum = 0.0;
    for (int i = 0; i < hTrue.length; i++) {
      numSum += (hEst[i] - hTrue[i]).absSquared;
      denSum += hTrue[i].absSquared;
    }
    if (denSum <= 0.0) {
      throw const OfdmChannelEstimationException(
        'hTrue must have positive energy.',
      );
    }
    return numSum / denSum;
  }

  double _computeInbandRatio(List<Complex> spectrum) {
    double total = 0.0;
    for (final bin in spectrum) {
      total += bin.absSquared;
    }
    if (total <= 0.0) return 0.0;

    double active = 0.0;
    for (final b in OfdmConfig.activeBins) {
      active += spectrum[b].absSquared;
      active += spectrum[OfdmConfig.fftSize - b].absSquared;
    }
    return active / total;
  }

  Float64List _unwrapPhase(Float64List phase) {
    if (phase.isEmpty) return Float64List(0);
    final out = Float64List(phase.length);
    out[0] = phase[0];
    double offset = 0.0;
    for (int i = 1; i < phase.length; i++) {
      final diff = phase[i] - phase[i - 1];
      if (diff > math.pi) {
        offset -= 2.0 * math.pi;
      } else if (diff < -math.pi) {
        offset += 2.0 * math.pi;
      }
      out[i] = phase[i] + offset;
    }
    return out;
  }
}
