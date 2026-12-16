import 'dart:math' as math;
import 'dart:typed_data';

import 'fft.dart';
import 'ofdm_config.dart';
import 'ofdm_preamble.dart';

/// Exception thrown on invalid audio buffers or synchronization parameters.
class OfdmSyncException implements Exception {
  const OfdmSyncException(this.message);

  final String message;

  @override
  String toString() => 'OfdmSyncException: $message';
}

/// Detected synchronization chirp arrival timing and confidence score.
class ChirpDetection {
  const ChirpDetection({
    required this.sampleIndex,
    required this.confidence,
    required this.clusterPeakScore,
    required this.clusterPeakIndex,
    required this.timeSeconds,
  });

  final int sampleIndex;
  final double confidence;
  final double clusterPeakScore;
  final int clusterPeakIndex;
  final double timeSeconds;
}

/// Result returned by [OfdmSynchronizer.detectChirpsWithDiagnostics].
class ChirpScanDiagnostics {
  const ChirpScanDiagnostics({
    required this.detections,
    required this.rejectedSubThresholdScores,
  });

  final List<ChirpDetection> detections;
  final List<double> rejectedSubThresholdScores;
}

/// Sliding normalized matched-filter correlation and its Hilbert envelope.
class ChirpCorrelationResult {
  const ChirpCorrelationResult({
    required this.rho,
    required this.envelope,
  });

  final Float64List rho;
  final Float64List envelope;
}

/// Automatic chirp matched-filter synchronization detector matching
/// `ChirpDrop_OFDM_Lab/ofdm_sync.py`.
class OfdmSynchronizer {
  const OfdmSynchronizer();

  static const double defaultDetectionThreshold = 0.28;
  static const double defaultMinSignalRms = 1e-6;
  static const int defaultMultipathWindow = OfdmConfig.cpLen; // 1024
  static const int defaultMinSeparation = OfdmPreamble.chirpSamples; // 2400
  static const int _mainlobeHalfWidthSamples = 28;
  static const double _earlyValleyRatio = 0.70;
  static const int _refinementRadius = 5;

  static Float64List? _cachedUnitChirpReversed;
  static final Map<int, ({Float64List re, Float64List im})> _cachedTemplateFft =
      <int, ({Float64List re, Float64List im})>{};

  static ({Float64List re, Float64List im}) _getTemplateFft(
    int nfft,
    Radix2Fft fft,
  ) {
    final existing = _cachedTemplateFft[nfft];
    if (existing != null) return existing;

    final refRev = _getUnitChirpReversed();
    final tplRe = Float64List(nfft);
    final tplIm = Float64List(nfft);
    for (int i = 0; i < refRev.length; i++) {
      tplRe[i] = refRev[i];
    }
    fft.transformInPlace(tplRe, tplIm, inverse: false);
    final entry = (re: tplRe, im: tplIm);
    if (_cachedTemplateFft.length >= 8) {
      _cachedTemplateFft.remove(_cachedTemplateFft.keys.first);
    }
    _cachedTemplateFft[nfft] = entry;
    return entry;
  }

  static Float64List _getUnitChirpReversed() {
    final existing = _cachedUnitChirpReversed;
    if (existing != null) return existing;

    final chirp = OfdmPreamble.generateSyncChirp();
    double sumSq = 0.0;
    for (int i = 0; i < chirp.length; i++) {
      final v = chirp[i];
      sumSq += v * v;
    }
    final norm = math.sqrt(sumSq);
    final rev = Float64List(chirp.length);
    for (int i = 0; i < chirp.length; i++) {
      rev[chirp.length - 1 - i] = chirp[i] / norm;
    }
    _cachedUnitChirpReversed = rev;
    return rev;
  }

  /// Computes sliding normalized correlation and its analytic envelope over
  /// valid start indices `[0, samples.length - OfdmPreamble.chirpSamples]`.
  ChirpCorrelationResult computeChirpCorrelation(
    List<double> samples, {
    double minSignalRms = defaultMinSignalRms,
  }) {
    if (samples.length < OfdmPreamble.chirpSamples) {
      throw OfdmSyncException(
        'samples length (${samples.length}) is shorter than reference chirp '
        '(${OfdmPreamble.chirpSamples}).',
      );
    }
    if (!minSignalRms.isFinite || minSignalRms < 0.0) {
      throw OfdmSyncException(
        'minSignalRms must be finite >= 0, got $minSignalRms.',
      );
    }

    final nSamples = samples.length;
    for (int i = 0; i < nSamples; i++) {
      if (!samples[i].isFinite) {
        throw OfdmSyncException('samples contains NaN or Infinity at $i.');
      }
    }

    final refRev = _getUnitChirpReversed();
    final refLen = refRev.length;
    final validLen = nSamples - refLen + 1;

    final nfft = _nextPow2(nSamples + refLen - 1);
    final fft = Radix2Fft.forSize(nfft);

    final sigRe = Float64List(nfft);
    final sigIm = Float64List(nfft);
    for (int i = 0; i < nSamples; i++) {
      sigRe[i] = samples[i];
    }
    fft.transformInPlace(sigRe, sigIm, inverse: false);

    final tpl = _getTemplateFft(nfft, fft);
    final tplRe = tpl.re;
    final tplIm = tpl.im;

    // Complex frequency multiplication for linear cross-correlation.
    for (int k = 0; k < nfft; k++) {
      final a = sigRe[k];
      final b = sigIm[k];
      final c = tplRe[k];
      final d = tplIm[k];
      sigRe[k] = a * c - b * d;
      sigIm[k] = a * d + b * c;
    }
    fft.transformInPlace(sigRe, sigIm, inverse: true);

    final sqCumsum = Float64List(nSamples + 1);
    double running = 0.0;
    for (int i = 0; i < nSamples; i++) {
      final v = samples[i];
      running += v * v;
      sqCumsum[i + 1] = running;
    }

    final rho = Float64List(validLen);
    final gated = Uint8List(validLen);
    for (int i = 0; i < validLen; i++) {
      final windowEnergy = math.max(sqCumsum[i + refLen] - sqCumsum[i], 0.0);
      final windowRms = math.sqrt(windowEnergy / refLen);
      if (windowRms >= minSignalRms) {
        gated[i] = 1;
        final rawRho = sigRe[refLen - 1 + i] / (math.sqrt(windowEnergy) + 1e-12);
        rho[i] = rawRho.clamp(-1.0, 1.0).toDouble();
      }
    }

    final envelope = _analyticEnvelope(rho);
    for (int i = 0; i < validLen; i++) {
      if (gated[i] == 0) {
        envelope[i] = 0.0;
      }
    }

    return ChirpCorrelationResult(rho: rho, envelope: envelope);
  }

  /// Detects all synchronization chirps in chronological order, selecting the
  /// earliest resolved direct-path arrival within [multipathWindow] before each
  /// cluster's strongest correlation peak.
  List<ChirpDetection> detectChirps(
    List<double> samples, {
    double threshold = defaultDetectionThreshold,
    int multipathWindow = defaultMultipathWindow,
    int minSeparation = defaultMinSeparation,
    double minSignalRms = defaultMinSignalRms,
  }) {
    return detectChirpsWithDiagnostics(
      samples,
      threshold: threshold,
      multipathWindow: multipathWindow,
      minSeparation: minSeparation,
      minSignalRms: minSignalRms,
      rejectedScanEndExclusive: 0,
    ).detections;
  }

  /// Same detection as [detectChirps], while additionally returning distinct
  /// sub-threshold cluster peaks in `[diagnosticThreshold, threshold)` inside
  /// `[0, rejectedScanEndExclusive)` without repeating accepted detections.
  ChirpScanDiagnostics detectChirpsWithDiagnostics(
    List<double> samples, {
    double threshold = defaultDetectionThreshold,
    int multipathWindow = defaultMultipathWindow,
    int minSeparation = defaultMinSeparation,
    double minSignalRms = defaultMinSignalRms,
    double diagnosticThreshold = 0.14,
    int? rejectedScanEndExclusive,
  }) {
    if (!threshold.isFinite || threshold <= 0.0 || threshold > 1.0) {
      throw OfdmSyncException(
        'threshold must be in (0.0, 1.0], got $threshold.',
      );
    }
    if (multipathWindow < 0) {
      throw OfdmSyncException(
        'multipathWindow must be >= 0, got $multipathWindow.',
      );
    }
    if (minSeparation < 1) {
      throw OfdmSyncException(
        'minSeparation must be >= 1, got $minSeparation.',
      );
    }

    final corr = computeChirpCorrelation(samples, minSignalRms: minSignalRms);
    final rho = corr.rho;
    final envelope = corr.envelope;

    final candidatePeaks = _findLocalMaxima(envelope, threshold);
    final suppressed = Uint8List(envelope.length);
    final detections = <ChirpDetection>[];

    if (candidatePeaks.isNotEmpty) {
      final peaksByStrength = List<int>.from(candidatePeaks)
        ..sort((a, b) => envelope[b].compareTo(envelope[a]));

      for (final strongIdx in peaksByStrength) {
        if (suppressed[strongIdx] != 0) continue;

        final searchStart = math.max(0, strongIdx - multipathWindow);
        int chosenIdx = strongIdx;

        for (final cand in candidatePeaks) {
          if (cand < searchStart) continue;
          if (cand > strongIdx - _mainlobeHalfWidthSamples) break;
          if (suppressed[cand] != 0) continue;

          final candScore = envelope[cand];
          double valley = envelope[cand];
          for (int i = cand + 1; i <= strongIdx; i++) {
            if (envelope[i] < valley) valley = envelope[i];
          }
          if (valley <= _earlyValleyRatio * candScore) {
            chosenIdx = cand;
            break;
          }
        }

        final refinedIdx = _refineDirectSampleIndex(rho, chosenIdx);
        final confidence = math.min(
          1.0,
          math.max(rho[refinedIdx].abs(), envelope[chosenIdx]),
        );

        detections.add(
          ChirpDetection(
            sampleIndex: refinedIdx,
            confidence: confidence,
            clusterPeakScore: envelope[strongIdx],
            clusterPeakIndex: _refineDirectSampleIndex(rho, strongIdx),
            timeSeconds: refinedIdx / OfdmConfig.sampleRate,
          ),
        );

        final blockLo = math.max(
          0,
          math.min(chosenIdx, refinedIdx) - minSeparation,
        );
        final blockHi = math.min(
          envelope.length,
          strongIdx + minSeparation + 1,
        );
        for (int i = blockLo; i < blockHi; i++) {
          suppressed[i] = 1;
        }
      }

      detections.sort((a, b) => a.sampleIndex.compareTo(b.sampleIndex));
    }

    final rejectedScores = <double>[];
    final scanEnd = math.min(
      envelope.length,
      rejectedScanEndExclusive ?? envelope.length,
    );
    if (scanEnd > 0 && diagnosticThreshold < threshold) {
      final weakPeaks = _findLocalMaxima(envelope, diagnosticThreshold);
      weakPeaks.sort((a, b) => envelope[b].compareTo(envelope[a]));
      for (final idx in weakPeaks) {
        if (idx >= scanEnd) continue;
        if (suppressed[idx] != 0) continue;
        final score = envelope[idx];
        if (score >= threshold) continue;
        rejectedScores.add(score);
        final blockLo = math.max(0, idx - minSeparation);
        final blockHi = math.min(envelope.length, idx + minSeparation + 1);
        for (int i = blockLo; i < blockHi; i++) {
          suppressed[i] = 1;
        }
      }
    }

    return ChirpScanDiagnostics(
      detections: detections,
      rejectedSubThresholdScores: rejectedScores,
    );
  }

  /// Detects the earliest synchronization chirp in [samples], or `null` if none found.
  ChirpDetection? detectChirp(
    List<double> samples, {
    double threshold = defaultDetectionThreshold,
    int multipathWindow = defaultMultipathWindow,
    int minSeparation = defaultMinSeparation,
    double minSignalRms = defaultMinSignalRms,
  }) {
    final hits = detectChirps(
      samples,
      threshold: threshold,
      multipathWindow: multipathWindow,
      minSeparation: minSeparation,
      minSignalRms: minSignalRms,
    );
    return hits.isEmpty ? null : hits.first;
  }

  Float64List _analyticEnvelope(Float64List signal) {
    final length = signal.length;
    final nfft = _nextPow2(math.max(2, length));
    final fft = Radix2Fft.forSize(nfft);

    final re = Float64List(nfft);
    final im = Float64List(nfft);
    for (int i = 0; i < length; i++) {
      re[i] = signal[i];
    }
    fft.transformInPlace(re, im, inverse: false);

    // Multiply spectrum by Hilbert multiplier: [0]=1, [1..nfft/2-1]=2, [nfft/2]=1, rest=0.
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

    final env = Float64List(length);
    for (int i = 0; i < length; i++) {
      env[i] = Complex(re[i], im[i]).abs;
    }
    return env;
  }

  List<int> _findLocalMaxima(Float64List envelope, double threshold) {
    final n = envelope.length;
    final peaks = <int>[];
    for (int idx = 0; idx < n; idx++) {
      final val = envelope[idx];
      if (val < threshold) continue;
      final leftOk = idx == 0 ? true : val >= envelope[idx - 1];
      bool rightOk = idx == n - 1 ? true : val > envelope[idx + 1];
      if (idx == n - 1 && n >= 2) {
        rightOk = val >= envelope[idx - 1];
      }
      if (leftOk && rightOk) {
        peaks.add(idx);
      }
    }
    return peaks;
  }

  int _refineDirectSampleIndex(Float64List rho, int approxIdx) {
    final lo = math.max(0, approxIdx - _refinementRadius);
    final hi = math.min(rho.length, approxIdx + _refinementRadius + 1);
    int bestIdx = lo;
    double bestMag = -1.0;
    for (int i = lo; i < hi; i++) {
      final mag = rho[i].abs();
      if (mag > bestMag) {
        bestMag = mag;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  static int _nextPow2(int value) {
    int n = 1;
    while (n < value) {
      n <<= 1;
    }
    return n;
  }
}
