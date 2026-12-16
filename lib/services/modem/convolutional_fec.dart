import 'dart:typed_data';

import 'packet_framing.dart';

/// Terminated Rate-1/2 K=7 Convolutional FEC encoder and soft-decision Viterbi decoder.
///
/// Exact Dart port of `physical_fec_experiment.py` and `physical_fec_interleaver_fixed.py`
/// in `ChirpDrop_OFDM_Lab`:
/// - Constraint length K = 7 (memory = 6, 64 trellis states)
/// - Generator polynomials: G0 = 0o133 (0x5B), G1 = 0o171 (0x79)
/// - 6 zero termination tail bits appended on encode, forced to state 0 on decode
/// - Bipolar soft metric convention: `+1.0` => bit `0`, `-1.0` => bit `1`
class ConvolutionalFecCodec {
  ConvolutionalFecCodec._();

  /// Singleton stateless codec instance.
  static final ConvolutionalFecCodec instance = ConvolutionalFecCodec._();

  static const int constraintLength = 7;
  static const int memoryBits = constraintLength - 1; // 6
  static const int numStates = 1 << memoryBits; // 64
  static const int generator0 = 0x5B; // 0o133 = 0b1011011
  static const int generator1 = 0x79; // 0o171 = 0b1111001

  static const double _negInf = -1e18;

  static final _TrellisTables _trellis = _TrellisTables.build();

  /// Returns total encoded bit length (including tail bits) for [infoBitLength] bits.
  static int encodedBitCount(int infoBitLength) {
    if (infoBitLength < 0) {
      throw ArgumentError.value(
        infoBitLength,
        'infoBitLength',
        'Must be non-negative.',
      );
    }
    return 2 * (infoBitLength + memoryBits);
  }

  /// Encodes an arbitrary `0`/`1` bit sequence with 6 terminating zero bits.
  ///
  /// Returns `2 * (infoBits.length + 6)` coded bits (`0`/`1`).
  Uint8List encodeBits(List<int> infoBits) {
    final totalSteps = infoBits.length + memoryBits;
    final out = Uint8List(totalSteps * 2);

    int state = 0;
    int outIdx = 0;
    for (int t = 0; t < totalSteps; t++) {
      final bit = t < infoBits.length ? infoBits[t] : 0;
      if (bit != 0 && bit != 1) {
        throw ArgumentError.value(
          bit,
          'infoBits[$t]',
          'Bit value must be 0 or 1.',
        );
      }
      final flatIdx = (state << 1) | bit;
      out[outIdx++] = _trellis.outBit0[flatIdx];
      out[outIdx++] = _trellis.outBit1[flatIdx];
      state = _trellis.nextState[flatIdx];
    }

    return out;
  }

  /// Encodes raw [bytes] (MSB-first bit order) with K=7 rate-1/2 FEC.
  Uint8List encodeBytes(List<int> bytes) {
    return encodeBits(bytesToBits(bytes));
  }

  /// Decodes terminated rate-1/2 K=7 coded soft metrics via exact Viterbi.
  ///
  /// [softMetrics] uses bipolar convention matching `physical_fec_experiment.py`:
  /// positive values favor coded bit `0`, negative values favor coded bit `1`.
  Uint8List decodeSoft(List<double> softMetrics, int infoBitLength) {
    if (infoBitLength < 0) {
      throw ArgumentError.value(
        infoBitLength,
        'infoBitLength',
        'Must be non-negative.',
      );
    }
    final totalSteps = infoBitLength + memoryBits;
    final requiredCoded = 2 * totalSteps;
    if (softMetrics.length < requiredCoded) {
      throw ArgumentError.value(
        softMetrics.length,
        'softMetrics.length',
        'Need at least $requiredCoded coded soft values, got ${softMetrics.length}.',
      );
    }
    for (int i = 0; i < requiredCoded; i++) {
      if (!softMetrics[i].isFinite) {
        throw ArgumentError.value(
          softMetrics[i],
          'softMetrics[$i]',
          'Soft metric contains NaN or Infinity.',
        );
      }
    }

    var pathMetric = Float64List(numStates);
    var nextMetric = Float64List(numStates);
    for (int s = 1; s < numStates; s++) {
      pathMetric[s] = _negInf;
    }

    final prevState = Uint8List(totalSteps * numStates);
    final prevBit = Uint8List(totalSteps * numStates);

    for (int t = 0; t < totalSteps; t++) {
      final y0 = softMetrics[2 * t];
      final y1 = softMetrics[2 * t + 1];
      final rowOffset = t * numStates;
      final isTail = t >= infoBitLength;

      for (int nxt = 0; nxt < numStates; nxt++) {
        final pIdx0 = nxt << 1;
        final pIdx1 = pIdx0 | 1;

        final ps0 = _trellis.predState[pIdx0];
        final pb0 = _trellis.predBit[pIdx0];
        final cand0 = isTail && pb0 != 0
            ? _negInf
            : pathMetric[ps0] +
                  y0 * _trellis.predBipolar0[pIdx0] +
                  y1 * _trellis.predBipolar1[pIdx0];

        final ps1 = _trellis.predState[pIdx1];
        final pb1 = _trellis.predBit[pIdx1];
        final cand1 = isTail && pb1 != 0
            ? _negInf
            : pathMetric[ps1] +
                  y0 * _trellis.predBipolar0[pIdx1] +
                  y1 * _trellis.predBipolar1[pIdx1];

        // Exact match to NumPy `choose_second = cand[:, 1] > cand[:, 0]`
        if (cand1 > cand0) {
          nextMetric[nxt] = cand1;
          prevState[rowOffset + nxt] = ps1;
          prevBit[rowOffset + nxt] = pb1;
        } else {
          nextMetric[nxt] = cand0;
          prevState[rowOffset + nxt] = ps0;
          prevBit[rowOffset + nxt] = pb0;
        }
      }

      final tmp = pathMetric;
      pathMetric = nextMetric;
      nextMetric = tmp;
    }

    final decoded = Uint8List(infoBitLength);
    int state = 0;
    for (int t = totalSteps - 1; t >= 0; t--) {
      final idx = t * numStates + state;
      final bit = prevBit[idx];
      state = prevState[idx];
      if (t < infoBitLength) {
        decoded[t] = bit;
      }
    }

    return decoded;
  }

  /// Decodes hard `0`/`1` coded bits via bipolar conversion (`0 -> +1.0, 1 -> -1.0`).
  Uint8List decodeHardBits(List<int> codedBits, int infoBitLength) {
    final required = encodedBitCount(infoBitLength);
    if (codedBits.length < required) {
      throw ArgumentError.value(
        codedBits.length,
        'codedBits.length',
        'Need at least $required coded bits, got ${codedBits.length}.',
      );
    }
    final soft = Float64List(required);
    for (int i = 0; i < required; i++) {
      final b = codedBits[i];
      if (b != 0 && b != 1) {
        throw ArgumentError.value(
          b,
          'codedBits[$i]',
          'Bit value must be 0 or 1.',
        );
      }
      soft[i] = b == 0 ? 1.0 : -1.0;
    }
    return decodeSoft(soft, infoBitLength);
  }

  /// Decodes soft metrics into exactly [expectedByteLength] bytes (MSB-first).
  Uint8List decodeSoftToBytes(List<double> softMetrics, int expectedByteLength) {
    if (expectedByteLength < 0) {
      throw ArgumentError.value(
        expectedByteLength,
        'expectedByteLength',
        'Must be non-negative.',
      );
    }
    final bits = decodeSoft(softMetrics, expectedByteLength * 8);
    return bitsToBytes(bits);
  }

  /// Decodes terminated K=7 rate-1/2 soft metrics using Serial List Viterbi (SLVA)
  /// gated strictly on wire packet framing + IEEE CRC-32 ([decodePacket]).
  ///
  /// Candidate rank `1` matches [decodeSoftToBytes] identically. Only if rank `1`
  /// fails CRC-32 validation are subsequent maximum-likelihood trellis paths
  /// `2..maxListSize` explored.
  ({Uint8List wireBytes, DecodedPacket packet, int listRank})?
  decodeSoftBytesWithCrcFallback(
    List<double> softMetrics,
    int expectedByteLength, {
    int maxListSize = 16,
  }) {
    if (expectedByteLength < minPacketSize) {
      return null;
    }
    if (maxListSize < 1) {
      throw ArgumentError.value(maxListSize, 'maxListSize', 'Must be >= 1.');
    }

    final infoBitLength = expectedByteLength * 8;
    final totalSteps = infoBitLength + memoryBits;
    final requiredCoded = 2 * totalSteps;
    if (softMetrics.length < requiredCoded) {
      return null;
    }
    for (int i = 0; i < requiredCoded; i++) {
      if (!softMetrics[i].isFinite) {
        return null;
      }
    }

    var pathMetric = Float64List(numStates);
    var nextMetric = Float64List(numStates);
    for (int s = 1; s < numStates; s++) {
      pathMetric[s] = _negInf;
    }

    final winState = Uint8List(totalSteps * numStates);
    final winBit = Uint8List(totalSteps * numStates);
    final loseState = Uint8List(totalSteps * numStates);
    final loseBit = Uint8List(totalSteps * numStates);
    final detourPenalty = Float64List(totalSteps * numStates);

    for (int t = 0; t < totalSteps; t++) {
      final y0 = softMetrics[2 * t];
      final y1 = softMetrics[2 * t + 1];
      final rowOffset = t * numStates;
      final isTail = t >= infoBitLength;

      for (int nxt = 0; nxt < numStates; nxt++) {
        final pIdx0 = nxt << 1;
        final pIdx1 = pIdx0 | 1;

        final ps0 = _trellis.predState[pIdx0];
        final pb0 = _trellis.predBit[pIdx0];
        final cand0 = isTail && pb0 != 0
            ? _negInf
            : pathMetric[ps0] +
                  y0 * _trellis.predBipolar0[pIdx0] +
                  y1 * _trellis.predBipolar1[pIdx0];

        final ps1 = _trellis.predState[pIdx1];
        final pb1 = _trellis.predBit[pIdx1];
        final cand1 = isTail && pb1 != 0
            ? _negInf
            : pathMetric[ps1] +
                  y0 * _trellis.predBipolar0[pIdx1] +
                  y1 * _trellis.predBipolar1[pIdx1];

        final idx = rowOffset + nxt;
        if (cand1 > cand0) {
          nextMetric[nxt] = cand1;
          winState[idx] = ps1;
          winBit[idx] = pb1;
          loseState[idx] = ps0;
          loseBit[idx] = pb0;
          detourPenalty[idx] = cand0 <= _negInf * 0.5
              ? double.infinity
              : cand1 - cand0;
        } else {
          nextMetric[nxt] = cand0;
          winState[idx] = ps0;
          winBit[idx] = pb0;
          loseState[idx] = ps1;
          loseBit[idx] = pb1;
          detourPenalty[idx] = cand1 <= _negInf * 0.5
              ? double.infinity
              : cand0 - cand1;
        }
      }

      final tmp = pathMetric;
      pathMetric = nextMetric;
      nextMetric = tmp;
    }

    ({Uint8List bytes, Uint8List states}) tracePath(
      Map<int, ({int prevState, int prevBit})> detours,
    ) {
      final decoded = Uint8List(infoBitLength);
      final states = Uint8List(totalSteps + 1);
      int state = 0;
      states[totalSteps] = 0;
      for (int t = totalSteps - 1; t >= 0; t--) {
        final detour = detours[t];
        final int bit;
        if (detour != null) {
          bit = detour.prevBit;
          state = detour.prevState;
        } else {
          final idx = t * numStates + state;
          bit = winBit[idx];
          state = winState[idx];
        }
        states[t] = state;
        if (t < infoBitLength) {
          decoded[t] = bit;
        }
      }
      return (bytes: bitsToBytes(decoded), states: states);
    }

    final best = tracePath(const {});
    try {
      final pkt = decodePacket(best.bytes);
      return (wireBytes: best.bytes, packet: pkt, listRank: 1);
    } catch (_) {
      if (maxListSize == 1) return null;
    }

    final queue = <_ListViterbiNode>[];
    final seenSignatures = <String>{''};

    void enqueueDetours(
      _ListViterbiNode parent,
      Uint8List parentStates,
      int maxStep,
    ) {
      for (int t = maxStep; t >= 0; t--) {
        final st = parentStates[t + 1];
        final idx = t * numStates + st;
        final penalty = detourPenalty[idx];
        if (!penalty.isFinite) continue;

        final nextDetours = Map<int, ({int prevState, int prevBit})>.of(
          parent.detours,
        )..[t] = (prevState: loseState[idx], prevBit: loseBit[idx]);
        final keys = nextDetours.keys.toList()..sort();
        if (seenSignatures.add(keys.join(','))) {
          queue.add(
            _ListViterbiNode(
              penalty: parent.penalty + penalty,
              maxDiversionStep: t - 1,
              detours: nextDetours,
            ),
          );
        }
      }
    }

    enqueueDetours(
      const _ListViterbiNode(
        penalty: 0.0,
        maxDiversionStep: 0,
        detours: {},
      ),
      best.states,
      totalSteps - 1,
    );

    for (int rank = 2; rank <= maxListSize && queue.isNotEmpty; rank++) {
      int bestIdx = 0;
      for (int i = 1; i < queue.length; i++) {
        if (queue[i].penalty < queue[bestIdx].penalty) {
          bestIdx = i;
        }
      }
      final cand = queue.removeAt(bestIdx);
      final traced = tracePath(cand.detours);
      try {
        final pkt = decodePacket(traced.bytes);
        return (wireBytes: traced.bytes, packet: pkt, listRank: rank);
      } catch (_) {}

      if (rank < maxListSize && cand.maxDiversionStep >= 0) {
        enqueueDetours(cand, traced.states, cand.maxDiversionStep);
      }
    }

    return null;
  }
}

class _ListViterbiNode {
  const _ListViterbiNode({
    required this.penalty,
    required this.maxDiversionStep,
    required this.detours,
  });

  final double penalty;
  final int maxDiversionStep;
  final Map<int, ({int prevState, int prevBit})> detours;
}

class _TrellisTables {
  _TrellisTables({
    required this.nextState,
    required this.outBit0,
    required this.outBit1,
    required this.predState,
    required this.predBit,
    required this.predBipolar0,
    required this.predBipolar1,
  });

  final Uint8List nextState;
  final Uint8List outBit0;
  final Uint8List outBit1;
  final Uint8List predState;
  final Uint8List predBit;
  final Float64List predBipolar0;
  final Float64List predBipolar1;

  static int _parity(int value) {
    int v = value;
    int count = 0;
    while (v != 0) {
      count ^= v & 1;
      v >>>= 1;
    }
    return count;
  }

  static _TrellisTables build() {
    const states = ConvolutionalFecCodec.numStates;
    const stateMask = states - 1;

    final nextState = Uint8List(states * 2);
    final outBit0 = Uint8List(states * 2);
    final outBit1 = Uint8List(states * 2);

    for (int st = 0; st < states; st++) {
      for (int bit = 0; bit < 2; bit++) {
        final flat = (st << 1) | bit;
        final reg = flat;
        outBit0[flat] = _parity(reg & ConvolutionalFecCodec.generator0);
        outBit1[flat] = _parity(reg & ConvolutionalFecCodec.generator1);
        nextState[flat] = reg & stateMask;
      }
    }

    // Build deterministic predecessor lookup in ascending flattened (prevState, bit) order.
    final predState = Uint8List(states * 2);
    final predBit = Uint8List(states * 2);
    final predBipolar0 = Float64List(states * 2);
    final predBipolar1 = Float64List(states * 2);
    final predFillCount = Uint8List(states);

    for (int st = 0; st < states; st++) {
      for (int bit = 0; bit < 2; bit++) {
        final flat = (st << 1) | bit;
        final nxt = nextState[flat];
        final slot = predFillCount[nxt]++;
        assert(slot < 2);
        final predFlat = (nxt << 1) | slot;
        predState[predFlat] = st;
        predBit[predFlat] = bit;
        predBipolar0[predFlat] = 1.0 - 2.0 * outBit0[flat];
        predBipolar1[predFlat] = 1.0 - 2.0 * outBit1[flat];
      }
    }

    return _TrellisTables(
      nextState: nextState,
      outBit0: outBit0,
      outBit1: outBit1,
      predState: predState,
      predBit: predBit,
      predBipolar0: predBipolar0,
      predBipolar1: predBipolar1,
    );
  }
}
