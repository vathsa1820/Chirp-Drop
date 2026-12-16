import 'dart:typed_data';

/// Frequency-and-time bit interleaver matching `build_fixed_carrier_permutation`
/// in `ChirpDrop_OFDM_Lab/physical_fec_interleaver_fixed.py`.
///
/// Steps consecutive coded bits across distinct data subcarriers with stride `29`
/// modulo `numCarriers` while rotating simultaneously across all `numSymbols` OFDM
/// symbols and alternating QPSK I/Q bit positions (`qBit in {0, 1}`).
class FrequencyInterleaver {
  FrequencyInterleaver({
    this.numCarriers = defaultNumCarriers,
    required this.numSymbols,
    this.carrierStride = defaultCarrierStride,
    this.bitsPerSubcarrier = bitsPerCarrier,
  }) {
    if (numCarriers < 1) {
      throw ArgumentError.value(numCarriers, 'numCarriers', 'Must be >= 1.');
    }
    if (numSymbols < 1) {
      throw ArgumentError.value(numSymbols, 'numSymbols', 'Must be >= 1.');
    }
    if (bitsPerSubcarrier < 1) {
      throw ArgumentError.value(
        bitsPerSubcarrier,
        'bitsPerSubcarrier',
        'Must be >= 1.',
      );
    }
    if (carrierStride < 1) {
      throw ArgumentError.value(
        carrierStride,
        'carrierStride',
        'Must be >= 1.',
      );
    }
    if (_gcd(carrierStride, numCarriers) != 1) {
      throw ArgumentError(
        'carrierStride=$carrierStride must be coprime with numCarriers=$numCarriers.',
      );
    }

    _buildPermutations();
  }

  /// Default number of OFDM data subcarriers (`len(DATA_BINS) = 80`).
  static const int defaultNumCarriers = 80;

  /// QPSK bits per OFDM subcarrier (`2`).
  static const int bitsPerCarrier = 2;

  /// Default prime carrier stride (`29`, `gcd(29, 80) == 1`).
  static const int defaultCarrierStride = 29;

  final int numCarriers;
  final int numSymbols;
  final int carrierStride;
  final int bitsPerSubcarrier;

  late final Int32List _permutation;
  late final Int32List _inversePermutation;

  /// Coded bits carried per OFDM symbol (`numCarriers * bitsPerSubcarrier`).
  int get bitsPerSymbol => numCarriers * bitsPerSubcarrier;

  /// Alias for [bitsPerSymbol].
  int get bitsPerOfdmSymbol => bitsPerSymbol;

  int get totalBits => bitsPerSymbol * numSymbols;

  /// Forward map (`srcIndex -> dstPosition`) as an unmodifiable view.
  Int32List get permutation => Int32List.fromList(_permutation);

  /// Exact inverse map (`dstPosition -> srcIndex`).
  Int32List get inversePermutation => Int32List.fromList(_inversePermutation);

  /// Minimum OFDM symbol count needed to carry [codedBitCount] bits.
  static int symbolsRequiredForBits(
    int codedBitCount, {
    int numCarriers = defaultNumCarriers,
    int bitsPerSymbol = bitsPerCarrier,
  }) {
    if (codedBitCount < 0) {
      throw ArgumentError.value(
        codedBitCount,
        'codedBitCount',
        'Must be non-negative.',
      );
    }
    if (numCarriers < 1) {
      throw ArgumentError.value(numCarriers, 'numCarriers', 'Must be >= 1.');
    }
    if (bitsPerSymbol < 1) {
      throw ArgumentError.value(bitsPerSymbol, 'bitsPerSymbol', 'Must be >= 1.');
    }
    if (codedBitCount == 0) {
      return 1;
    }
    final perSym = numCarriers * bitsPerSymbol;
    return (codedBitCount + perSym - 1) ~/ perSym;
  }

  static int _gcd(int a, int b) {
    int x = a.abs();
    int y = b.abs();
    while (y != 0) {
      final t = x % y;
      x = y;
      y = t;
    }
    return x;
  }

  void _buildPermutations() {
    final total = totalBits;
    final perSym = bitsPerOfdmSymbol;
    final order = Int32List(total);
    final inverse = Int32List(total);

    int idx = 0;
    for (int qBit = 0; qBit < bitsPerSubcarrier; qBit++) {
      for (int qBlock = 0; qBlock < numSymbols; qBlock++) {
        for (int cStep = 0; cStep < numCarriers; cStep++) {
          final carrier = (cStep * carrierStride) % numCarriers;
          final sym = (cStep + qBlock) % numSymbols;
          final dst = sym * perSym + bitsPerSubcarrier * carrier + qBit;
          order[idx] = dst;
          inverse[dst] = idx;
          idx++;
        }
      }
    }

    assert(idx == total);
    _permutation = order;
    _inversePermutation = inverse;
  }

  /// Interleaves `0`/`1` coded [bits], zero-padding any unused capacity up to [totalBits].
  ///
  /// Matches `interleave_bits(bits, perm)` where `out[perm[src]] = padded[src]`.
  Uint8List interleaveBits(List<int> bits) {
    final total = totalBits;
    if (bits.length > total) {
      throw ArgumentError.value(
        bits.length,
        'bits.length',
        'Exceeds interleaver capacity ($total bits for $numSymbols symbol(s)).',
      );
    }

    final out = Uint8List(total);
    for (int src = 0; src < bits.length; src++) {
      final b = bits[src];
      if (b != 0 && b != 1) {
        throw ArgumentError.value(b, 'bits[$src]', 'Bit value must be 0 or 1.');
      }
      out[_permutation[src]] = b;
    }
    return out;
  }

  /// Inverse hard-bit mapping restoring coded bit order from [interleavedBits].
  Uint8List deinterleaveBits(List<int> interleavedBits) {
    final total = totalBits;
    if (interleavedBits.length != total) {
      throw ArgumentError.value(
        interleavedBits.length,
        'interleavedBits.length',
        'Expected exactly $total interleaved bits, got ${interleavedBits.length}.',
      );
    }

    final out = Uint8List(total);
    for (int src = 0; src < total; src++) {
      final b = interleavedBits[_permutation[src]];
      if (b != 0 && b != 1) {
        throw ArgumentError.value(
          b,
          'interleavedBits[${_permutation[src]}]',
          'Bit value must be 0 or 1.',
        );
      }
      out[src] = b;
    }
    return out;
  }

  /// Interleaves soft metrics (`0.0`-padded up to [totalBits]) onto carrier slots.
  Float64List interleaveSoft(List<double> softMetrics) {
    final total = totalBits;
    if (softMetrics.length > total) {
      throw ArgumentError.value(
        softMetrics.length,
        'softMetrics.length',
        'Exceeds interleaver capacity ($total slots for $numSymbols symbol(s)).',
      );
    }

    final out = Float64List(total);
    for (int src = 0; src < softMetrics.length; src++) {
      final v = softMetrics[src];
      if (!v.isFinite) {
        throw ArgumentError.value(
          v,
          'softMetrics[$src]',
          'Soft metric contains NaN or Infinity.',
        );
      }
      out[_permutation[src]] = v;
    }
    return out;
  }

  /// Exact inverse soft-metric gather matching `deinterleave_soft(arr, perm) -> arr[perm]`.
  Float64List deinterleaveSoft(List<double> receivedSoft) {
    final total = totalBits;
    if (receivedSoft.length != total) {
      throw ArgumentError.value(
        receivedSoft.length,
        'receivedSoft.length',
        'Expected exactly $total soft metrics, got ${receivedSoft.length}.',
      );
    }

    final out = Float64List(total);
    for (int src = 0; src < total; src++) {
      final v = receivedSoft[_permutation[src]];
      if (!v.isFinite) {
        throw ArgumentError.value(
          v,
          'receivedSoft[${_permutation[src]}]',
          'Soft metric contains NaN or Infinity.',
        );
      }
      out[src] = v;
    }
    return out;
  }
}
