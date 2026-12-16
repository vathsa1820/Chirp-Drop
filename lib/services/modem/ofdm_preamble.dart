import 'dart:math' as math;
import 'dart:typed_data';

import 'fft.dart';
import 'ofdm_config.dart';
import 'ofdm_transmitter.dart';

/// Telemetry summary matching `PreambleStats` in `ofdm_preamble.py`.
class PreambleStats {
  const PreambleStats({
    required this.sampleRate,
    required this.totalSamples,
    required this.durationSeconds,
    required this.chirpSamples,
    required this.guardSamples,
    required this.ltfSamples,
    required this.chirpPeak,
    required this.ltfPeak,
    required this.ltfRms,
    required this.ltfPaprDb,
    required this.preamblePeak,
    required this.preambleRms,
  });

  final int sampleRate;
  final int totalSamples;
  final double durationSeconds;
  final int chirpSamples;
  final int guardSamples;
  final int ltfSamples;
  final double chirpPeak;
  final double ltfPeak;
  final double ltfRms;
  final double ltfPaprDb;
  final double preamblePeak;
  final double preambleRms;
}

/// Generated hybrid preamble waveform paired with [PreambleStats].
class HybridPreambleOutput {
  const HybridPreambleOutput({
    required this.waveform,
    required this.stats,
  });

  final Float32List waveform;
  final PreambleStats stats;
}

/// Hybrid OFDM synchronization preamble constants and generators matching
/// `ChirpDrop_OFDM_Lab/ofdm_preamble.py`:
///
/// `SYNC_CHIRP (2400) + CHIRP_GUARD (1024) + LTF (5120 = CP 1024 + 2 x 2048)`
/// totaling `8544` samples (`178.0 ms` at `48 kHz`).
abstract final class OfdmPreamble {
  static const double chirpStartFreq = 1200.0;
  static const double chirpEndFreq = 3500.0;
  static const int chirpSamples = 2400; // 50.00 ms at 48 kHz
  static const double chirpTaperSeconds = 0.005; // 5 ms
  static const int chirpTaperSamples = 240;

  static const int guardSamples = OfdmConfig.cpLen; // 1024
  static const int ltfRepeats = 2;
  static const int ltfSamples =
      OfdmConfig.cpLen + ltfRepeats * OfdmConfig.fftSize; // 5120
  static const int preambleSamples =
      chirpSamples + guardSamples + ltfSamples; // 8544

  static const OfdmTransmitter _tx = OfdmTransmitter();

  /// Deterministic low-PAPR Newman phase sequence across all 96 active bins:
  /// `X[m] = exp(j * pi * m^2 / 96)`.
  static final List<Complex> ltfActiveSymbols = List<Complex>.unmodifiable(
    List<Complex>.generate(OfdmConfig.numActiveCarriers, (m) {
      final angle = math.pi * m * m / OfdmConfig.numActiveCarriers;
      return Complex(math.cos(angle), math.sin(angle));
    }),
  );

  static double _validateAmplitude(double amplitude) {
    if (!amplitude.isFinite || amplitude <= 0.0 || amplitude > 1.0) {
      throw OfdmTransmitException(
        'amplitude must be in (0.0, 1.0], got $amplitude.',
      );
    }
    return amplitude;
  }

  static final Float32List _cachedDefaultSyncChirp =
      _generateSyncChirpUncached(OfdmConfig.defaultAmplitude);
  static final Float32List _cachedDefaultLtf =
      _generateLtfUncached(OfdmConfig.defaultAmplitude);
  static HybridPreambleOutput? _cachedDefaultHybridPreamble;

  /// Generates the deterministic 2400-sample `1200 -> 3500 Hz` linear chirp with
  /// 5 ms raised-cosine boundary tapers.
  static Float32List generateSyncChirp({
    double amplitude = OfdmConfig.defaultAmplitude,
  }) {
    final amp = _validateAmplitude(amplitude);
    if (amp == OfdmConfig.defaultAmplitude) {
      return Float32List.fromList(_cachedDefaultSyncChirp);
    }
    return _generateSyncChirpUncached(amp);
  }

  static Float32List _generateSyncChirpUncached(double amp) {
    const duration = chirpSamples / OfdmConfig.sampleRate;
    const sweepRate = (chirpEndFreq - chirpStartFreq) / duration;

    final raw = Float64List(chirpSamples);
    final fadeIn = Float64List(chirpTaperSamples);
    for (int i = 0; i < chirpTaperSamples; i++) {
      fadeIn[i] = 0.5 * (1.0 - math.cos(math.pi * i / chirpTaperSamples));
    }

    for (int i = 0; i < chirpSamples; i++) {
      final t = i / OfdmConfig.sampleRate;
      final phase =
          2.0 * math.pi * (chirpStartFreq * t + 0.5 * sweepRate * t * t);
      double w = 1.0;
      if (i < chirpTaperSamples) {
        w = fadeIn[i];
      } else if (i >= chirpSamples - chirpTaperSamples) {
        w = fadeIn[chirpSamples - 1 - i];
      }
      raw[i] = math.sin(phase) * w;
    }

    return _tx.normalizeWaveform(raw, amplitude: amp);
  }

  /// Generates zero-filled guard interval between `SYNC_CHIRP` and `LTF`.
  static Float32List generateChirpGuard({int samples = guardSamples}) {
    if (samples < 0) {
      throw OfdmTransmitException(
        'guardSamples must be non-negative, got $samples.',
      );
    }
    return Float32List(samples);
  }

  /// Places deterministic 96-bin LTF symbols onto Hermitian-symmetric 2048 bins.
  static List<Complex> allocateLtfSpectrum({List<Complex>? ltfSymbols}) {
    final syms = ltfSymbols ?? ltfActiveSymbols;
    if (syms.length != OfdmConfig.numActiveCarriers) {
      throw OfdmTransmitException(
        'Expected ${OfdmConfig.numActiveCarriers} LTF active symbols, '
        'got ${syms.length}.',
      );
    }
    for (int i = 0; i < syms.length; i++) {
      if (!syms[i].isFinite) {
        throw OfdmTransmitException('LTF active symbol at $i is non-finite.');
      }
    }

    final spectrum = List<Complex>.filled(OfdmConfig.fftSize, Complex.zero);
    for (int i = 0; i < OfdmConfig.activeBins.length; i++) {
      final binIdx = OfdmConfig.activeBins[i];
      final val = syms[i];
      spectrum[binIdx] = val;
      spectrum[OfdmConfig.fftSize - binIdx] = val.conj;
    }
    return spectrum;
  }

  /// Generates the 5120-sample shared-CP double LTF (`CP[1024] + LTF1[2048] + LTF2[2048]`).
  static Float32List generateLtf({
    double amplitude = OfdmConfig.defaultAmplitude,
  }) {
    final amp = _validateAmplitude(amplitude);
    if (amp == OfdmConfig.defaultAmplitude) {
      return Float32List.fromList(_cachedDefaultLtf);
    }
    return _generateLtfUncached(amp);
  }

  static Float32List _generateLtfUncached(double amp) {
    final spectrum = allocateLtfSpectrum();
    final usefulLtf = _tx.generateOfdmSymbol(spectrum);
    final cpPlusFirst = _tx.addCyclicPrefix(usefulLtf, cpLen: OfdmConfig.cpLen);

    final rawLtf = Float64List(ltfSamples)
      ..setAll(0, cpPlusFirst)
      ..setAll(cpPlusFirst.length, usefulLtf);

    return _tx.normalizeWaveform(rawLtf, amplitude: amp);
  }

  /// Generates the complete 8544-sample hybrid synchronization preamble and stats.
  static HybridPreambleOutput generateHybridPreamble({
    double amplitude = OfdmConfig.defaultAmplitude,
  }) {
    final amp = _validateAmplitude(amplitude);
    if (amp == OfdmConfig.defaultAmplitude) {
      final cached = _cachedDefaultHybridPreamble ??=
          _generateHybridPreambleUncached(amp);
      return HybridPreambleOutput(
        waveform: Float32List.fromList(cached.waveform),
        stats: cached.stats,
      );
    }
    return _generateHybridPreambleUncached(amp);
  }

  static HybridPreambleOutput _generateHybridPreambleUncached(double amp) {
    final syncChirp = generateSyncChirp(amplitude: amp);
    final chirpGuard = generateChirpGuard(samples: guardSamples);
    final ltf = generateLtf(amplitude: amp);

    final preamble = Float32List(preambleSamples)
      ..setAll(0, syncChirp)
      ..setAll(chirpSamples, chirpGuard)
      ..setAll(chirpSamples + guardSamples, ltf);

    final chirpStats = _measureSignalStats(syncChirp);
    final ltfStats = _measureSignalStats(ltf);
    final preStats = _measureSignalStats(preamble);

    final ltfPaprDb = ltfStats.rms > 0.0
        ? 20.0 * math.log(ltfStats.peak / ltfStats.rms) / math.ln10
        : 0.0;

    return HybridPreambleOutput(
      waveform: preamble,
      stats: PreambleStats(
        sampleRate: OfdmConfig.sampleRate,
        totalSamples: preamble.length,
        durationSeconds: preamble.length / OfdmConfig.sampleRate,
        chirpSamples: syncChirp.length,
        guardSamples: chirpGuard.length,
        ltfSamples: ltf.length,
        chirpPeak: chirpStats.peak,
        ltfPeak: ltfStats.peak,
        ltfRms: ltfStats.rms,
        ltfPaprDb: ltfPaprDb,
        preamblePeak: preStats.peak,
        preambleRms: preStats.rms,
      ),
    );
  }

  static ({double peak, double rms}) _measureSignalStats(Float32List data) {
    double peak = 0.0;
    double sumSq = 0.0;
    for (int i = 0; i < data.length; i++) {
      final v = data[i];
      final absV = v.abs();
      if (absV > peak) peak = absV;
      sumSq += v * v;
    }
    final rms = data.isEmpty ? 0.0 : math.sqrt(sumSq / data.length);
    return (peak: peak, rms: rms);
  }
}
