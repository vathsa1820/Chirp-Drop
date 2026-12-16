import 'dart:math' as math;
import 'dart:typed_data';

import 'fft.dart';
import 'ofdm_config.dart';

/// Production unit-average-power constellation mapper and CSI-weighted matched-filter
/// soft-LLR demodulator for [OfdmModulation.bpsk], [OfdmModulation.qpsk], and
/// Gray-coded [OfdmModulation.qam16].
abstract final class OfdmConstellationModem {
  static final double _qam16Norm = 1.0 / math.sqrt(10.0);
  static final double _qam16Boundary = 2.0 / math.sqrt(10.0);
  static const double _regEps = 1e-18;

  /// Modulates `bitsPerSymbol * k` binary bits into unit-average-energy symbols.
  static List<Complex> modulate(List<int> bits, OfdmModulation modulation) {
    final bps = modulation.bitsPerSymbol;
    if (bits.isEmpty || bits.length % bps != 0) {
      throw ArgumentError.value(
        bits.length,
        'bits.length',
        'Bit length (${bits.length}) must be a positive multiple of $bps for ${modulation.label}.',
      );
    }

    switch (modulation) {
      case OfdmModulation.bpsk:
        final out = List<Complex>.filled(bits.length, Complex.zero);
        for (int i = 0; i < bits.length; i++) {
          final b = bits[i];
          if (b != 0 && b != 1) {
            throw ArgumentError('Bits must contain only 0 and 1.');
          }
          out[i] = Complex(b == 0 ? 1.0 : -1.0, 0.0);
        }
        return out;

      case OfdmModulation.qpsk:
        return QpskModem.modulate(bits);

      case OfdmModulation.qam16:
        // Gray 16-QAM per axis: 00 -> +3, 01 -> +1, 11 -> -1, 10 -> -3
        final count = bits.length ~/ 4;
        final out = List<Complex>.filled(count, Complex.zero);
        for (int i = 0; i < count; i++) {
          final b0 = bits[4 * i];
          final b1 = bits[4 * i + 1];
          final b2 = bits[4 * i + 2];
          final b3 = bits[4 * i + 3];
          if ((b0 != 0 && b0 != 1) ||
              (b1 != 0 && b1 != 1) ||
              (b2 != 0 && b2 != 1) ||
              (b3 != 0 && b3 != 1)) {
            throw ArgumentError('Bits must contain only 0 and 1.');
          }
          final reLevel = (b0 == 0 ? 1.0 : -1.0) * (b1 == 0 ? 3.0 : 1.0);
          final imLevel = (b2 == 0 ? 1.0 : -1.0) * (b3 == 0 ? 3.0 : 1.0);
          out[i] = Complex(reLevel * _qam16Norm, imLevel * _qam16Norm);
        }
        return out;
    }
  }

  /// Extracts bipolar CSI-weighted soft LLRs (`+` favors `0`, `-` favors `1`),
  /// constellation EVM RMS, and minimum constellation margin for any supported [modulation].
  static ({Float64List softLlrs, double evmRms, double minMargin}) computeSoftLlrs({
    required List<List<Complex>> yNormPerSym,
    required List<List<Complex>> hPerSym,
    required OfdmModulation modulation,
  }) {
    final symbolCount = yNormPerSym.length;
    const numData = OfdmConfig.numDataCarriers;
    final bpc = modulation.bitsPerSymbol;
    final perSymBits = numData * bpc;
    final softGrid = Float64List(symbolCount * perSymBits);

    double hPowSum = 0.0;
    for (int m = 0; m < symbolCount; m++) {
      for (int k = 0; k < numData; k++) {
        hPowSum += hPerSym[m][k].absSquared;
      }
    }
    final hMeanSq = (hPowSum / (symbolCount * numData)) + _regEps;
    final qpskScale = hMeanSq * OfdmConfig.invSqrt2;

    double sumEvmSq = 0.0;
    double minMargin = double.infinity;
    int totalEqualizedCount = 0;

    for (int m = 0; m < symbolCount; m++) {
      final baseOffset = m * perSymBits;
      final yRow = yNormPerSym[m];
      final hRow = hPerSym[m];
      for (int k = 0; k < numData; k++) {
        final yNorm = yRow[k];
        final h = hRow[k];
        final mf = yNorm * h.conj;
        final hSq = h.absSquared + _regEps;
        final eqZf = Complex(mf.real / hSq, mf.imag / hSq);

        switch (modulation) {
          case OfdmModulation.bpsk:
            softGrid[baseOffset + k] = mf.real / hMeanSq;
            final margin = eqZf.real.abs();
            if (margin < minMargin) minMargin = margin;
            final nearestRe = eqZf.real >= 0.0 ? 1.0 : -1.0;
            sumEvmSq +=
                (eqZf.real - nearestRe) * (eqZf.real - nearestRe) +
                eqZf.imag * eqZf.imag;

          case OfdmModulation.qpsk:
            softGrid[baseOffset + 2 * k] = mf.real / qpskScale;
            softGrid[baseOffset + 2 * k + 1] = mf.imag / qpskScale;
            final margin = math.min(eqZf.real.abs(), eqZf.imag.abs());
            if (margin < minMargin) minMargin = margin;
            final nearest = Complex(
              eqZf.real >= 0.0 ? OfdmConfig.invSqrt2 : -OfdmConfig.invSqrt2,
              eqZf.imag >= 0.0 ? OfdmConfig.invSqrt2 : -OfdmConfig.invSqrt2,
            );
            sumEvmSq += (eqZf - nearest).absSquared;

          case OfdmModulation.qam16:
            final csiWeight = hSq / hMeanSq;
            final zr = eqZf.real;
            final zi = eqZf.imag;
            softGrid[baseOffset + 4 * k] =
                csiWeight * _qam16SignLlr(zr) / _qam16Norm;
            softGrid[baseOffset + 4 * k + 1] =
                csiWeight * (zr.abs() - _qam16Boundary) / _qam16Norm;
            softGrid[baseOffset + 4 * k + 2] =
                csiWeight * _qam16SignLlr(zi) / _qam16Norm;
            softGrid[baseOffset + 4 * k + 3] =
                csiWeight * (zi.abs() - _qam16Boundary) / _qam16Norm;

            final marginR = math.min(zr.abs(), (zr.abs() - _qam16Boundary).abs());
            final marginI = math.min(zi.abs(), (zi.abs() - _qam16Boundary).abs());
            final margin = math.min(marginR, marginI);
            if (margin < minMargin) minMargin = margin;

            final nr = _nearestQam16Axis(zr);
            final ni = _nearestQam16Axis(zi);
            sumEvmSq += (eqZf - Complex(nr, ni)).absSquared;
        }
        totalEqualizedCount++;
      }
    }

    final evmRms = totalEqualizedCount > 0
        ? math.sqrt(sumEvmSq / totalEqualizedCount)
        : 0.0;
    return (softLlrs: softGrid, evmRms: evmRms, minMargin: minMargin);
  }

  static double _qam16SignLlr(double z) {
    final absZ = z.abs();
    if (absZ <= _qam16Boundary) {
      return z;
    }
    return z >= 0.0
        ? (2.0 * absZ - _qam16Boundary)
        : -(2.0 * absZ - _qam16Boundary);
  }

  static double _nearestQam16Axis(double v) {
    final sign = v >= 0.0 ? 1.0 : -1.0;
    final mag = v.abs() >= _qam16Boundary ? 3.0 * _qam16Norm : 1.0 * _qam16Norm;
    return sign * mag;
  }
}
