import 'dart:math' as math;
import 'dart:typed_data';

import 'channel_quality_metrics.dart';
import 'channel_simulator.dart';
import 'convolutional_fec.dart';
import 'experimental_robust_receiver.dart';
import 'fft.dart';
import 'frequency_interleaver.dart';
import 'ofdm_cfo.dart';
import 'ofdm_config.dart';
import 'ofdm_ltf_estimator.dart';
import 'ofdm_preamble.dart';
import 'ofdm_receiver.dart';
import 'ofdm_sync.dart';
import 'ofdm_transmitter.dart';
import 'packet_framing.dart';

/// Candidate FEC variants for isolated benchmarking against ChirpDrop's
/// production K=7 rate-1/2 `(0o133, 0o171)` baseline.
enum ExperimentalFecVariant {
  /// Baseline wire-compatible K=7, R=1/2 `(0o133, 0o171)`, 1-path Viterbi.
  k7Rate12Baseline,

  /// Wire-compatible K=7, R=1/2 with CRC-gated Serial List Viterbi (L paths).
  k7Rate12ListViterbi,

  /// Wire-compatible K=7, R=1/2 with pilot noise weighting, LLR clipping,
  /// and CRC-gated Serial List Viterbi.
  k7Rate12WeightedClippedSlva,

  /// Experimental K=9, R=1/2 `(0o561, 0o753)` (256 states, higher d_free, not wire-compat).
  k9Rate12Experimental,

  /// Experimental K=7, R=1/3 `(0o133, 0o165, 0o171)` (3x redundancy, not wire-compat).
  k7Rate13Experimental,

  /// Experimental punctured R=2/3 from K=7 `(0o133, 0o171)` (higher rate, not wire-compat).
  k7Rate23PuncturedExperimental,
}

/// Candidate interleaving permutations tested independently of code structure.
enum ExperimentalInterleaverStrategy {
  /// No interleaving (sequential coded bits mapped linearly to subcarriers).
  none,

  /// Production stride-29 multi-symbol rotated permutation.
  stride29Rotated,

  /// Per-symbol stride-29 without cross-symbol rotation.
  stride29SingleSymbol,

  /// Full-frame co-prime linear congruential scatter (`gcd(step, total) == 1`).
  fullFrameCoprime,
}

/// Modulation constellations evaluated in Task 2.
enum ExperimentalModulation {
  bpsk(bitsPerSymbol: 1),
  qpsk(bitsPerSymbol: 2),
  qam16(bitsPerSymbol: 4);

  const ExperimentalModulation({required this.bitsPerSymbol});

  final int bitsPerSymbol;
  int get dataBitsPerOfdmSymbol => OfdmConfig.numDataCarriers * bitsPerSymbol;
}

/// Link-quality snapshot fed to [AdaptiveModulationSelector].
class ChannelQualitySnapshot {
  const ChannelQualitySnapshot({
    required this.estimatedSnrDb,
    this.constellationEvmDb,
    this.channelDynamicRangeDb,
    this.minToMeanChannelRatio,
    this.lastPacketSucceeded = true,
  });

  final double estimatedSnrDb;
  final double? constellationEvmDb;
  final double? channelDynamicRangeDb;
  final double? minToMeanChannelRatio;
  final bool lastPacketSucceeded;
}

/// Isolated wire-compatible Serial List Viterbi (SLVA) decoder for ChirpDrop's
/// terminated Rate-1/2 K=7 `(0o133, 0o171)` convolutional code.
///
/// Produces path #1 identically to [ConvolutionalFecCodec.decodeSoft], and only
/// searches higher-rank trellis paths `2..maxListSize` when caller validation
/// (such as IEEE CRC-32 `decodePacket`) rejects path #1.
class SerialListViterbiDecoder {
  const SerialListViterbiDecoder._();

  /// Decodes candidate byte sequences sorted strictly from maximum likelihood
  /// downward via [ConvolutionalFecCodec.decodeSoftBytesWithCrcFallback],
  /// stopping on the first candidate passing IEEE CRC-32 ([decodePacket]).
  static ({
    Uint8List bytes,
    DecodedPacket packet,
    int listRank,
    int pathsTested,
  })? decodeWithCrcCheck(
    List<double> softMetrics, {
    required int expectedByteLength,
    int maxListSize = 16,
  }) {
    final res = ConvolutionalFecCodec.instance.decodeSoftBytesWithCrcFallback(
      softMetrics,
      expectedByteLength,
      maxListSize: maxListSize,
    );
    if (res == null) return null;
    return (
      bytes: res.wireBytes,
      packet: res.packet,
      listRank: res.listRank,
      pathsTested: res.listRank,
    );
  }

  /// Applies soft-LLR saturation (`clip` at `clipSigma * medianAbs`) to protect
  /// Viterbi branches from impulse or single-carrier narrowband outliers.
  static Float64List conditionSoftLlrs(
    List<double> softMetrics, {
    double clipFactor = 3.5,
  }) {
    if (softMetrics.isEmpty) return Float64List(0);
    final absVals = <double>[
      for (final v in softMetrics) v.abs(),
    ]..sort();
    final medianAbs = absVals[absVals.length ~/ 2];
    final cap = math.max(1e-9, clipFactor * math.max(medianAbs, 0.25));
    final out = Float64List(softMetrics.length);
    for (int i = 0; i < softMetrics.length; i++) {
      final v = softMetrics[i];
      if (v > cap) {
        out[i] = cap;
      } else if (v < -cap) {
        out[i] = -cap;
      } else {
        out[i] = v;
      }
    }
    return out;
  }
}

/// Configurable non-production convolutional codecs (K=9 R=1/2, K=7 R=1/3,
/// punctured K=7 R=2/3) used solely for comparative experimental evaluation.
class ConfigurableConvolutionalCodec {
  ConfigurableConvolutionalCodec({
    required this.constraintLength,
    required this.generators,
    this.punctureMask = const <int>[1, 1],
  }) : memoryBits = constraintLength - 1,
       numStates = 1 << (constraintLength - 1) {
    _buildTrellis();
  }

  static final ConfigurableConvolutionalCodec k9Rate12 =
      ConfigurableConvolutionalCodec(
        constraintLength: 9,
        generators: const <int>[0x171, 0x1EB], // 0o561, 0o753
      );

  static final ConfigurableConvolutionalCodec k7Rate13 =
      ConfigurableConvolutionalCodec(
        constraintLength: 7,
        generators: const <int>[0x5B, 0x75, 0x79], // 0o133, 0o165, 0o171
      );

  static final ConfigurableConvolutionalCodec k7Rate23Punctured =
      ConfigurableConvolutionalCodec(
        constraintLength: 7,
        generators: const <int>[0x5B, 0x79], // 0o133, 0o171 with 2-step puncture [1,1,1,0]
        punctureMask: const <int>[1, 1, 1, 0],
      );

  final int constraintLength;
  final List<int> generators;
  final List<int> punctureMask;
  final int memoryBits;
  final int numStates;

  late final Uint8List _nextState;
  late final Uint8List _outputs; // flat * generators.length
  late final Uint8List _predState;
  late final Uint8List _predBit;
  late final Float64List _predBipolar; // (nxt * 2 + slot) * generators.length

  void _buildTrellis() {
    final gCount = generators.length;
    final mask = numStates - 1;
    _nextState = Uint8List(numStates * 2);
    _outputs = Uint8List(numStates * 2 * gCount);
    _predState = Uint8List(numStates * 2);
    _predBit = Uint8List(numStates * 2);
    _predBipolar = Float64List(numStates * 2 * gCount);
    final fill = Uint8List(numStates);

    for (int st = 0; st < numStates; st++) {
      for (int bit = 0; bit < 2; bit++) {
        final flat = (st << 1) | bit;
        final nxt = flat & mask;
        _nextState[flat] = nxt;
        final slot = fill[nxt]++;
        final pFlat = (nxt << 1) | slot;
        _predState[pFlat] = st;
        _predBit[pFlat] = bit;

        for (int g = 0; g < gCount; g++) {
          final parity = _parity(flat & generators[g]);
          _outputs[flat * gCount + g] = parity;
          _predBipolar[pFlat * gCount + g] = 1.0 - 2.0 * parity;
        }
      }
    }
  }

  static int _parity(int x) {
    int c = 0;
    while (x != 0) {
      c ^= x & 1;
      x >>>= 1;
    }
    return c;
  }

  Uint8List encodeBytes(List<int> bytes) {
    final infoBits = bytesToBits(bytes);
    final totalSteps = infoBits.length + memoryBits;
    final gCount = generators.length;
    final unpunctured = <int>[];

    int st = 0;
    int pCursor = 0;
    for (int t = 0; t < totalSteps; t++) {
      final bit = t < infoBits.length ? infoBits[t] : 0;
      final flat = (st << 1) | bit;
      for (int g = 0; g < gCount; g++) {
        final o = _outputs[flat * gCount + g];
        if (punctureMask[pCursor % punctureMask.length] == 1) {
          unpunctured.add(o);
        }
        pCursor++;
      }
      st = _nextState[flat];
    }
    return Uint8List.fromList(unpunctured);
  }

  Uint8List decodeSoftToBytes(List<double> softMetrics, int expectedByteLength) {
    final infoBitLength = expectedByteLength * 8;
    final totalSteps = infoBitLength + memoryBits;
    final gCount = generators.length;

    // Depuncture (insert 0.0 neutral erasure at punctured positions)
    final stepMetrics = Float64List(totalSteps * gCount);
    int rxIdx = 0;
    int pCursor = 0;
    for (int s = 0; s < stepMetrics.length; s++) {
      if (punctureMask[pCursor % punctureMask.length] == 1) {
        stepMetrics[s] = rxIdx < softMetrics.length ? softMetrics[rxIdx++] : 0.0;
      } else {
        stepMetrics[s] = 0.0;
      }
      pCursor++;
    }

    var pathMetric = Float64List(numStates);
    var nextMetric = Float64List(numStates);
    for (int s = 1; s < numStates; s++) {
      pathMetric[s] = -1e18;
    }
    final prevState = Uint16List(totalSteps * numStates);
    final prevBit = Uint8List(totalSteps * numStates);

    for (int t = 0; t < totalSteps; t++) {
      final mBase = t * gCount;
      final row = t * numStates;
      final isTail = t >= infoBitLength;

      for (int nxt = 0; nxt < numStates; nxt++) {
        final p0 = nxt << 1;
        final p1 = p0 | 1;
        final ps0 = _predState[p0];
        final pb0 = _predBit[p0];
        double c0;
        if (isTail && pb0 != 0) {
          c0 = -1e18;
        } else {
          c0 = pathMetric[ps0];
          for (int g = 0; g < gCount; g++) {
            c0 += stepMetrics[mBase + g] * _predBipolar[p0 * gCount + g];
          }
        }

        final ps1 = _predState[p1];
        final pb1 = _predBit[p1];
        double c1;
        if (isTail && pb1 != 0) {
          c1 = -1e18;
        } else {
          c1 = pathMetric[ps1];
          for (int g = 0; g < gCount; g++) {
            c1 += stepMetrics[mBase + g] * _predBipolar[p1 * gCount + g];
          }
        }

        if (c1 > c0) {
          nextMetric[nxt] = c1;
          prevState[row + nxt] = ps1;
          prevBit[row + nxt] = pb1;
        } else {
          nextMetric[nxt] = c0;
          prevState[row + nxt] = ps0;
          prevBit[row + nxt] = pb0;
        }
      }
      final tmp = pathMetric;
      pathMetric = nextMetric;
      nextMetric = tmp;
    }

    final decoded = Uint8List(infoBitLength);
    int st = 0;
    for (int t = totalSteps - 1; t >= 0; t--) {
      final idx = t * numStates + st;
      final b = prevBit[idx];
      st = prevState[idx];
      if (t < infoBitLength) decoded[t] = b;
    }
    return bitsToBytes(decoded);
  }
}

/// Arbitrary-strategy interleaver helper for isolated permutation comparison.
class ExperimentalInterleaver {
  ExperimentalInterleaver({
    required this.strategy,
    required this.numSymbols,
    required this.bitsPerCarrier,
  }) : totalBits = OfdmConfig.numDataCarriers * bitsPerCarrier * numSymbols {
    _build();
  }

  final ExperimentalInterleaverStrategy strategy;
  final int numSymbols;
  final int bitsPerCarrier;
  final int totalBits;
  late final Int32List permutation;

  void _build() {
    const numCarriers = OfdmConfig.numDataCarriers;
    final perSym = numCarriers * bitsPerCarrier;
    permutation = Int32List(totalBits);

    switch (strategy) {
      case ExperimentalInterleaverStrategy.none:
        for (int i = 0; i < totalBits; i++) {
          permutation[i] = i;
        }
      case ExperimentalInterleaverStrategy.stride29Rotated:
        if (bitsPerCarrier == 2) {
          permutation.setAll(
            0,
            FrequencyInterleaver(numSymbols: numSymbols).permutation,
          );
        } else {
          int idx = 0;
          for (int b = 0; b < bitsPerCarrier; b++) {
            for (int qBlock = 0; qBlock < numSymbols; qBlock++) {
              for (int cStep = 0; cStep < numCarriers; cStep++) {
                final carrier = (cStep * 29) % numCarriers;
                final sym = (cStep + qBlock) % numSymbols;
                permutation[idx++] = sym * perSym + bitsPerCarrier * carrier + b;
              }
            }
          }
        }
      case ExperimentalInterleaverStrategy.stride29SingleSymbol:
        int idx = 0;
        for (int sym = 0; sym < numSymbols; sym++) {
          for (int b = 0; b < bitsPerCarrier; b++) {
            for (int cStep = 0; cStep < numCarriers; cStep++) {
              final carrier = (cStep * 29) % numCarriers;
              permutation[idx++] = sym * perSym + bitsPerCarrier * carrier + b;
            }
          }
        }
      case ExperimentalInterleaverStrategy.fullFrameCoprime:
        // Pick smallest step >= floor(totalBits * 0.382) coprime to totalBits.
        int step = math.max(1, (totalBits * 0.381966).round());
        while (_gcd(step, totalBits) != 1) {
          step++;
        }
        for (int i = 0; i < totalBits; i++) {
          permutation[i] = (i * step) % totalBits;
        }
    }
  }

  static int _gcd(int a, int b) {
    while (b != 0) {
      final t = a % b;
      a = b;
      b = t;
    }
    return a;
  }

  Uint8List interleaveBits(List<int> bits) {
    final out = Uint8List(totalBits);
    for (int i = 0; i < bits.length; i++) {
      out[permutation[i]] = bits[i];
    }
    return out;
  }

  Float64List deinterleaveSoft(List<double> rxSoft) {
    final out = Float64List(totalBits);
    for (int i = 0; i < totalBits; i++) {
      out[i] = rxSoft[permutation[i]];
    }
    return out;
  }
}

/// Isolated BPSK / QPSK / Gray 16-QAM constellation modulator & soft LLR extractor
/// operating over ChirpDrop's exact `2048`-FFT, `16`-pilot, `80`-data-bin OFDM structure.
abstract final class ExperimentalConstellationModem {
  static final double _qam16Norm = 1.0 / math.sqrt(10.0);
  static final double _qam16Boundary = 2.0 / math.sqrt(10.0);

  /// Maps `bitsPerSymbol * k` bits into unit-average-energy complex symbols.
  static List<Complex> modulate(
    List<int> bits,
    ExperimentalModulation modulation,
  ) {
    switch (modulation) {
      case ExperimentalModulation.bpsk:
        return List<Complex>.generate(
          bits.length,
          (i) => Complex(bits[i] == 0 ? 1.0 : -1.0, 0.0),
          growable: false,
        );
      case ExperimentalModulation.qpsk:
        return QpskModem.modulate(bits);
      case ExperimentalModulation.qam16:
        // Gray 16-QAM per axis: 00 -> +3, 01 -> +1, 11 -> -1, 10 -> -3
        if (bits.length % 4 != 0) {
          throw ArgumentError('16-QAM bit length must be divisible by 4.');
        }
        final count = bits.length ~/ 4;
        return List<Complex>.generate(count, (i) {
          final b0 = bits[4 * i];
          final b1 = bits[4 * i + 1];
          final b2 = bits[4 * i + 2];
          final b3 = bits[4 * i + 3];
          final reLevel = (b0 == 0 ? 1.0 : -1.0) * (b1 == 0 ? 3.0 : 1.0);
          final imLevel = (b2 == 0 ? 1.0 : -1.0) * (b3 == 0 ? 3.0 : 1.0);
          return Complex(reLevel * _qam16Norm, imLevel * _qam16Norm);
        }, growable: false);
    }
  }

  /// Extracts bipolar CSI-weighted soft LLRs (`+` favors `0`, `-` favors `1`)
  /// given pilot-normalized received symbols [yNorm] and complex channel [h].
  static ({Float64List softLlrs, double evmRms}) computeSoftLlrs({
    required List<List<Complex>> yNormPerSym,
    required List<List<Complex>> hPerSym,
    required ExperimentalModulation modulation,
    List<double>? symbolNoiseWeights,
  }) {
    final syms = yNormPerSym.length;
    const carriers = OfdmConfig.numDataCarriers;
    final bpc = modulation.bitsPerSymbol;
    final soft = Float64List(syms * carriers * bpc);

    double hPowSum = 0.0;
    for (int m = 0; m < syms; m++) {
      for (int k = 0; k < carriers; k++) {
        hPowSum += hPerSym[m][k].absSquared;
      }
    }
    final hMeanSq = (hPowSum / (syms * carriers)) + 1e-18;

    double sumEvmSq = 0.0;
    for (int m = 0; m < syms; m++) {
      final wSym = symbolNoiseWeights != null ? symbolNoiseWeights[m] : 1.0;
      final base = m * carriers * bpc;
      for (int k = 0; k < carriers; k++) {
        final y = yNormPerSym[m][k];
        final h = hPerSym[m][k];
        final hSq = h.absSquared + 1e-18;
        final mf = y * h.conj;
        final zf = Complex(mf.real / hSq, mf.imag / hSq);

        switch (modulation) {
          case ExperimentalModulation.bpsk:
            soft[base + k] = (mf.real / hMeanSq) * wSym;
            final nearest = zf.real >= 0.0 ? 1.0 : -1.0;
            sumEvmSq += (zf.real - nearest) * (zf.real - nearest) +
                zf.imag * zf.imag;
          case ExperimentalModulation.qpsk:
            final scale = hMeanSq * OfdmConfig.invSqrt2;
            soft[base + 2 * k] = (mf.real / scale) * wSym;
            soft[base + 2 * k + 1] = (mf.imag / scale) * wSym;
            final nr = zf.real >= 0.0 ? OfdmConfig.invSqrt2 : -OfdmConfig.invSqrt2;
            final ni = zf.imag >= 0.0 ? OfdmConfig.invSqrt2 : -OfdmConfig.invSqrt2;
            sumEvmSq += (zf - Complex(nr, ni)).absSquared;
          case ExperimentalModulation.qam16:
            // Accurate max-log soft LLRs weighted by |H|^2 and normalized by _qam16Norm.
            final csiWeight = (hSq / hMeanSq) * wSym;
            final zr = zf.real;
            final zi = zf.imag;

            // Sign bit b0: exact piecewise distance difference for ±3 vs ±1 inner/outer.
            soft[base + 4 * k] = csiWeight * _qam16SignLlr(zr) / _qam16Norm;
            soft[base + 4 * k + 1] =
                csiWeight * (zr.abs() - _qam16Boundary) / _qam16Norm;
            soft[base + 4 * k + 2] = csiWeight * _qam16SignLlr(zi) / _qam16Norm;
            soft[base + 4 * k + 3] =
                csiWeight * (zi.abs() - _qam16Boundary) / _qam16Norm;

            final nr = _nearestQam16Axis(zr);
            final ni = _nearestQam16Axis(zi);
            sumEvmSq += (zf - Complex(nr, ni)).absSquared;
        }
      }
    }

    return (
      softLlrs: soft,
      evmRms: math.sqrt(sumEvmSq / (syms * carriers)),
    );
  }

  static double _qam16SignLlr(double z) {
    final absZ = z.abs();
    if (absZ <= _qam16Boundary) {
      return z;
    }
    return z >= 0.0 ? (2.0 * absZ - _qam16Boundary) : -(2.0 * absZ - _qam16Boundary);
  }

  static double _nearestQam16Axis(double v) {
    final sign = v >= 0.0 ? 1.0 : -1.0;
    final mag = v.abs() >= _qam16Boundary ? 3.0 * _qam16Norm : 1.0 * _qam16Norm;
    return sign * mag;
  }
}

/// Evaluates channel-quality driven modulation switching across BPSK / QPSK / 16-QAM
/// with hysteresis to avoid premature oscillation into fragile 16-QAM modes under
/// multipath notches or marginal SNR.
class AdaptiveModulationSelector {
  AdaptiveModulationSelector({
    this.initialModulation = ExperimentalModulation.qpsk,
    this.bpskThresholdSnrDb = 4.0,
    this.qam16ThresholdSnrDb = 22.0,
    this.maxSelectivityDynamicRangeFor16QamDb = 6.0,
    this.minChannelRatioFor16Qam = 0.55,
    this.cleanStreakForStepUp = 3,
  }) : _current = initialModulation;

  final ExperimentalModulation initialModulation;
  final double bpskThresholdSnrDb;
  final double qam16ThresholdSnrDb;
  final double maxSelectivityDynamicRangeFor16QamDb;
  final double minChannelRatioFor16Qam;
  final int cleanStreakForStepUp;

  ExperimentalModulation _current;
  int _cleanStreak = 0;

  ExperimentalModulation get currentModulation => _current;

  ExperimentalModulation recommendAndRecord(ChannelQualitySnapshot snapshot) {
    if (!snapshot.lastPacketSucceeded) {
      _cleanStreak = 0;
      if (_current == ExperimentalModulation.qam16) {
        _current = ExperimentalModulation.qpsk;
      } else if (_current == ExperimentalModulation.qpsk &&
          snapshot.estimatedSnrDb < bpskThresholdSnrDb) {
        _current = ExperimentalModulation.bpsk;
      }
      return _current;
    }

    final snr = snapshot.estimatedSnrDb;
    final isFlatEnoughFor16Qam =
        (snapshot.channelDynamicRangeDb == null ||
            snapshot.channelDynamicRangeDb! <= maxSelectivityDynamicRangeFor16QamDb) &&
        (snapshot.minToMeanChannelRatio == null ||
            snapshot.minToMeanChannelRatio! >= minChannelRatioFor16Qam);
    final evmGoodFor16Qam =
        snapshot.constellationEvmDb == null || snapshot.constellationEvmDb! <= -16.0;

    final ExperimentalModulation target;
    if (snr < bpskThresholdSnrDb) {
      target = ExperimentalModulation.bpsk;
    } else if (snr >= qam16ThresholdSnrDb &&
        isFlatEnoughFor16Qam &&
        evmGoodFor16Qam) {
      target = ExperimentalModulation.qam16;
    } else {
      target = ExperimentalModulation.qpsk;
    }

    if (target.bitsPerSymbol < _current.bitsPerSymbol) {
      // Immediate step-down on degraded channel
      _cleanStreak = 0;
      _current = target;
    } else if (target.bitsPerSymbol > _current.bitsPerSymbol) {
      _cleanStreak++;
      if (_cleanStreak >= cleanStreakForStepUp) {
        _current = target;
        _cleanStreak = 0;
      }
    } else {
      _cleanStreak = 0;
    }
    return _current;
  }
}

/// End-to-end isolated experimental OFDM evaluator supporting selectable FEC,
/// interleaver strategy, soft-LLR weighting, and modulation scheme while reusing
/// ChirpDrop's exact preamble, chirp sync, CFO, and dense LTF estimators.
class ExperimentalFecModulationHarness {
  ExperimentalFecModulationHarness({
    this.sync = const OfdmSynchronizer(),
    this.cfo = const OfdmCfoEstimator(),
    this.ltf = const OfdmLtfEstimator(),
    this.rx = const OfdmReceiver(),
    this.tx = const OfdmTransmitter(),
    this.robustRx,
  });

  final OfdmSynchronizer sync;
  final OfdmCfoEstimator cfo;
  final OfdmLtfEstimator ltf;
  final OfdmReceiver rx;
  final OfdmTransmitter tx;
  final ExperimentalRobustOfdmReceiver? robustRx;

  static final List<int> _pilotPos = List<int>.unmodifiable(
    OfdmConfig.pilotBins.map((b) => OfdmConfig.activeBins.indexOf(b)),
  );
  static final List<int> _dataPos = List<int>.unmodifiable(
    OfdmConfig.dataBins.map((b) => OfdmConfig.activeBins.indexOf(b)),
  );

  Uint8List _encodeBitsForVariant(
    List<int> wireBytes,
    ExperimentalFecVariant fec,
  ) {
    switch (fec) {
      case ExperimentalFecVariant.k7Rate12Baseline:
      case ExperimentalFecVariant.k7Rate12ListViterbi:
      case ExperimentalFecVariant.k7Rate12WeightedClippedSlva:
        return ConvolutionalFecCodec.instance.encodeBytes(wireBytes);
      case ExperimentalFecVariant.k9Rate12Experimental:
        return ConfigurableConvolutionalCodec.k9Rate12.encodeBytes(wireBytes);
      case ExperimentalFecVariant.k7Rate13Experimental:
        return ConfigurableConvolutionalCodec.k7Rate13.encodeBytes(wireBytes);
      case ExperimentalFecVariant.k7Rate23PuncturedExperimental:
        return ConfigurableConvolutionalCodec.k7Rate23Punctured.encodeBytes(
          wireBytes,
        );
    }
  }

  /// Generates an experimental chirp+LTF+OFDM frame with custom FEC/interleaver/modulation.
  ({
    Float32List waveform,
    Uint8List wireBytes,
    Uint8List codedBits,
    int symbolCount,
  }) encodeExperimentalFrame({
    required List<int> payload,
    required int packetId,
    required ExperimentalFecVariant fec,
    required ExperimentalInterleaverStrategy interleaverStrategy,
    required ExperimentalModulation modulation,
    double amplitude = OfdmConfig.defaultAmplitude,
  }) {
    final preamble = OfdmPreamble.generateHybridPreamble(amplitude: amplitude);
    final wireBytes = encodePacket(payload, packetId: packetId);
    final codedBits = _encodeBitsForVariant(wireBytes, fec);

    final bitsPerSym = modulation.dataBitsPerOfdmSymbol;
    final numSymbols = math.max(
      2,
      (codedBits.length + bitsPerSym - 1) ~/ bitsPerSym,
    );
    final interleaver = ExperimentalInterleaver(
      strategy: interleaverStrategy,
      numSymbols: numSymbols,
      bitsPerCarrier: modulation.bitsPerSymbol,
    );
    final txBits = interleaver.interleaveBits(codedBits);

    final rawPay = Float64List(numSymbols * OfdmConfig.symbolSamples);
    for (int m = 0; m < numSymbols; m++) {
      final symBits = Uint8List.sublistView(
        txBits,
        m * bitsPerSym,
        (m + 1) * bitsPerSym,
      );
      final modSyms = ExperimentalConstellationModem.modulate(
        symBits,
        modulation,
      );
      final spec = tx.allocateSubcarriers(modSyms);
      final useful = tx.generateOfdmSymbol(spec);
      final withCp = tx.addCyclicPrefix(useful);
      rawPay.setAll(m * OfdmConfig.symbolSamples, withCp);
    }
    final normPay = tx.normalizeWaveform(rawPay, amplitude: amplitude);

    final out = Float32List(preamble.waveform.length + normPay.length)
      ..setAll(0, preamble.waveform)
      ..setAll(preamble.waveform.length, normPay);

    return (
      waveform: out,
      wireBytes: wireBytes,
      codedBits: codedBits,
      symbolCount: numSymbols,
    );
  }

  /// Evaluates N deterministic trials for a single (FEC, interleaver, modulation, condition) tuple.
  ({
    double pdr,
    double codedBer,
    double payloadBer,
    double effectiveThroughputBytesPerSec,
    int syncFailures,
    int crcFailures,
    int listRecoveredCount,
    double avgDecodeMs,
  }) evaluateConfiguration({
    required ChannelSimulationConfig condition,
    required ExperimentalFecVariant fec,
    required ExperimentalInterleaverStrategy interleaverStrategy,
    required ExperimentalModulation modulation,
    int trials = 10,
    int payloadBytes = 32,
    int slvaListSize = 16,
    bool useBandpass = true,
    bool useCausalLtf = true,
  }) {
    const sim = DeterministicChannelSimulator();
    final robustHelper = robustRx ?? ExperimentalRobustOfdmReceiver();
    final masterSeed = condition.seed;

    int delivered = 0;
    int syncFailures = 0;
    int crcFailures = 0;
    int listRecovered = 0;
    int totalCodedErr = 0;
    int totalCodedBits = 0;
    int totalPayErr = 0;
    int totalPayBits = 0;
    double totalDurSec = 0.0;
    int deliveredBytes = 0;
    int totalDecodeUs = 0;

    for (int t = 0; t < trials; t++) {
      final prng = DeterministicPrng(
        masterSeed ^ (condition.seed * 131) ^ (t * 977),
      );
      final payload = Uint8List(payloadBytes);
      for (int i = 0; i < payloadBytes; i++) {
        payload[i] = prng.nextUint32() & 0xFF;
      }

      final txOut = encodeExperimentalFrame(
        payload: payload,
        packetId: 5000 + t,
        fec: fec,
        interleaverStrategy: interleaverStrategy,
        modulation: modulation,
      );
      totalDurSec += txOut.waveform.length / OfdmConfig.sampleRate;
      final rxSim = sim.apply(
        txOut.waveform,
        condition,
        trialSeedOffset: t * 7919,
      );

      final sw = Stopwatch()..start();
      final samples = useBandpass
          ? robustHelper.applyZeroPhaseActiveBandpass(rxSim.samples)
          : rxSim.samples;

      final hit = sync.detectChirp(samples);
      if (hit == null) {
        syncFailures++;
        sw.stop();
        totalDecodeUs += sw.elapsedMicroseconds;
        continue;
      }

      final cfoOut = cfo.estimateAndCorrectCfo(
        samples,
        chirpIndex: hit.sampleIndex,
      );
      Float64List corrected = cfoOut.corrected;

      LtfChannelEstimate chEst;
      try {
        chEst = ltf.estimateChannel(corrected, chirpIndex: hit.sampleIndex);
      } catch (_) {
        crcFailures++;
        sw.stop();
        totalDecodeUs += sw.elapsedMicroseconds;
        continue;
      }

      final hRawActive = chEst.hComplex;
      final hActive = useCausalLtf
          ? robustHelper.denoiseChannelCausal(hRawActive)
          : hRawActive;
      final hData = List<Complex>.generate(
        OfdmConfig.numDataCarriers,
        (k) => hActive[_dataPos[k]],
      );
      final hPilotsEst = List<Complex>.generate(
        OfdmConfig.numPilotCarriers,
        (p) => hActive[_pilotPos[p]],
      );
      final predPilots = List<Complex>.generate(
        OfdmConfig.numPilotCarriers,
        (p) => hRawActive[_pilotPos[p]] * OfdmConfig.defaultPilots[p],
      );
      double pilotDenom = 1e-18;
      for (final p in predPilots) {
        pilotDenom += p.absSquared;
      }

      final numSyms = txOut.symbolCount;
      final payStart = hit.sampleIndex + OfdmPreamble.preambleSamples;
      if (corrected.length <
          payStart + numSyms * OfdmConfig.symbolSamples - OfdmCfoEstimator.defaultCpBackoff) {
        crcFailures++;
        sw.stop();
        totalDecodeUs += sw.elapsedMicroseconds;
        continue;
      }

      final phaseComp = List<Complex>.generate(OfdmConfig.numActiveCarriers, (i) {
        final bin = OfdmConfig.activeBins[i];
        final ang =
            2.0 * math.pi * bin * OfdmCfoEstimator.defaultCpBackoff / OfdmConfig.fftSize;
        return Complex(math.cos(ang), math.sin(ang));
      });

      final yNormPerSym = <List<Complex>>[];
      final symWeights = <double>[];
      final symPilotNoiseVars = <double>[];

      bool symErr = false;
      for (int m = 0; m < numSyms; m++) {
        final winStart =
            payStart + m * OfdmConfig.symbolSamples + OfdmConfig.cpLen -
            OfdmCfoEstimator.defaultCpBackoff;
        final spec = rx.fftDemodulate(
          Float64List.sublistView(
            corrected,
            winStart,
            winStart + OfdmConfig.fftSize,
          ),
        );
        final yAct = List<Complex>.generate(
          OfdmConfig.numActiveCarriers,
          (i) => spec[OfdmConfig.activeBins[i]] * phaseComp[i],
        );

        double dotRe = 0.0;
        double dotIm = 0.0;
        for (int p = 0; p < OfdmConfig.numPilotCarriers; p++) {
          final prod = predPilots[p].conj * yAct[_pilotPos[p]];
          dotRe += prod.real;
          dotIm += prod.imag;
        }
        final alpha = Complex(dotRe / pilotDenom, dotIm / pilotDenom);
        if (alpha.abs <= 1e-12) {
          symErr = true;
          break;
        }

        double noiseVar = 0.0;
        for (int p = 0; p < OfdmConfig.numPilotCarriers; p++) {
          final yPilot = yAct[_pilotPos[p]] / alpha;
          final expected = hPilotsEst[p] * OfdmConfig.defaultPilots[p];
          noiseVar += (yPilot - expected).absSquared;
        }
        symPilotNoiseVars.add(noiseVar / OfdmConfig.numPilotCarriers);

        yNormPerSym.add(
          List<Complex>.generate(
            OfdmConfig.numDataCarriers,
            (k) => yAct[_dataPos[k]] / alpha,
            growable: false,
          ),
        );
      }

      if (symErr) {
        crcFailures++;
        sw.stop();
        totalDecodeUs += sw.elapsedMicroseconds;
        continue;
      }

      // Compute symbol weights if using weighted LLR mode
      final meanVar = symPilotNoiseVars.reduce((a, b) => a + b) / numSyms;
      for (int m = 0; m < numSyms; m++) {
        if (fec == ExperimentalFecVariant.k7Rate12WeightedClippedSlva) {
          symWeights.add(
            ((meanVar + 1e-6) / (symPilotNoiseVars[m] + 1e-6)).clamp(0.25, 2.5),
          );
        } else {
          symWeights.add(1.0);
        }
      }

      final softOut = ExperimentalConstellationModem.computeSoftLlrs(
        yNormPerSym: yNormPerSym,
        hPerSym: List<List<Complex>>.filled(numSyms, hData),
        modulation: modulation,
        symbolNoiseWeights: symWeights,
      );

      final interleaver = ExperimentalInterleaver(
        strategy: interleaverStrategy,
        numSymbols: numSyms,
        bitsPerCarrier: modulation.bitsPerSymbol,
      );
      final rawSoft = fec == ExperimentalFecVariant.k7Rate12WeightedClippedSlva
          ? SerialListViterbiDecoder.conditionSoftLlrs(softOut.softLlrs)
          : softOut.softLlrs;
      final softDeint = interleaver.deinterleaveSoft(rawSoft);

      // Measure raw coded BER before FEC
      for (int i = 0; i < txOut.codedBits.length; i++) {
        final hard = softDeint[i] >= 0.0 ? 0 : 1;
        if (hard != txOut.codedBits[i]) totalCodedErr++;
      }
      totalCodedBits += txOut.codedBits.length;

      final wireLen = txOut.wireBytes.length;
      Uint8List? recoveredWire;
      int rank = 1;
      try {
        switch (fec) {
          case ExperimentalFecVariant.k7Rate12Baseline:
            recoveredWire = ConvolutionalFecCodec.instance.decodeSoftToBytes(
              softDeint,
              wireLen,
            );
            decodePacket(recoveredWire);
          case ExperimentalFecVariant.k7Rate12ListViterbi:
          case ExperimentalFecVariant.k7Rate12WeightedClippedSlva:
            final slvaRes = SerialListViterbiDecoder.decodeWithCrcCheck(
              softDeint,
              expectedByteLength: wireLen,
              maxListSize: slvaListSize,
            );
            if (slvaRes != null) {
              recoveredWire = slvaRes.bytes;
              rank = slvaRes.listRank;
              if (rank > 1) listRecovered++;
            }
          case ExperimentalFecVariant.k9Rate12Experimental:
            recoveredWire = ConfigurableConvolutionalCodec.k9Rate12
                .decodeSoftToBytes(softDeint, wireLen);
            decodePacket(recoveredWire);
          case ExperimentalFecVariant.k7Rate13Experimental:
            recoveredWire = ConfigurableConvolutionalCodec.k7Rate13
                .decodeSoftToBytes(softDeint, wireLen);
            decodePacket(recoveredWire);
          case ExperimentalFecVariant.k7Rate23PuncturedExperimental:
            recoveredWire = ConfigurableConvolutionalCodec.k7Rate23Punctured
                .decodeSoftToBytes(softDeint, wireLen);
            decodePacket(recoveredWire);
        }
      } catch (_) {
        recoveredWire = null;
      }

      if (recoveredWire != null) {
        final pkt = decodePacket(recoveredWire);
        final diff = ChannelQualityAggregator.countByteBitErrors(
          payload,
          pkt.payload,
        );
        totalPayErr += diff.bitErrors;
        totalPayBits += diff.bitsEvaluated;
        if (diff.bitErrors == 0 && pkt.packetId == 5000 + t) {
          delivered++;
          deliveredBytes += payloadBytes;
        } else {
          crcFailures++;
        }
      } else {
        crcFailures++;
        totalPayErr += 0;
        totalPayBits += payloadBytes * 8;
      }

      sw.stop();
      totalDecodeUs += sw.elapsedMicroseconds;
    }

    return (
      pdr: delivered / trials,
      codedBer: totalCodedBits > 0 ? totalCodedErr / totalCodedBits : 0.0,
      payloadBer: totalPayBits > 0 ? totalPayErr / totalPayBits : 0.0,
      effectiveThroughputBytesPerSec:
          totalDurSec > 0 ? deliveredBytes / totalDurSec : 0.0,
      syncFailures: syncFailures,
      crcFailures: crcFailures,
      listRecoveredCount: listRecovered,
      avgDecodeMs: (totalDecodeUs / trials) / 1000.0,
    );
  }
}
