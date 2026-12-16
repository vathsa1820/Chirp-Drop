import 'dart:math' as math;
import 'dart:typed_data';

import 'convolutional_fec.dart';
import 'fft.dart';
import 'frequency_interleaver.dart';
import 'ofdm_config.dart';
import 'packet_framing.dart';

/// Exception thrown when OFDM demodulation, channel estimation, or coded packet
/// recovery fails validation.
class OfdmReceiveException implements Exception {
  const OfdmReceiveException(this.message);

  final String message;

  @override
  String toString() => 'OfdmReceiveException: $message';
}

/// Diagnostic telemetry matching `DecodeStats` in `ofdm_receiver.py`.
class OfdmDecodeStats {
  const OfdmDecodeStats({
    required this.sampleRate,
    required this.sampleCount,
    required this.symbolCount,
    required this.recoveredBytes,
    required this.paddingBitsRemoved,
    required this.meanPilotGain,
    required this.inbandEnergyRatio,
  });

  final int sampleRate;
  final int sampleCount;
  final int symbolCount;
  final int recoveredBytes;
  final int paddingBitsRemoved;
  final double meanPilotGain;
  final double inbandEnergyRatio;
}

/// Pilot-based linear-interpolated channel estimate over the 80 data carriers.
class OfdmChannelEstimate {
  const OfdmChannelEstimate({
    required this.channelData,
    required this.meanPilotGain,
    required this.inbandEnergyRatio,
  });

  final List<Complex> channelData;
  final double meanPilotGain;
  final double inbandEnergyRatio;
}

/// Decoded raw byte payload paired with [OfdmDecodeStats].
class OfdmDecodeResult {
  const OfdmDecodeResult({
    required this.bytes,
    required this.stats,
  });

  final Uint8List bytes;
  final OfdmDecodeStats stats;
}

/// Decoded CRC-validated packet recovered from coded interleaved OFDM symbols.
class CodedOfdmDecodeResult {
  const CodedOfdmDecodeResult({
    required this.packet,
    required this.wireBytes,
    required this.symbolCount,
    required this.meanPilotGain,
    required this.inbandEnergyRatio,
    required this.rawHardBitErrorsEstimated,
  });

  final DecodedPacket packet;
  final Uint8List wireBytes;
  final int symbolCount;
  final double meanPilotGain;
  final double inbandEnergyRatio;
  final int rawHardBitErrorsEstimated;
}

/// Pure Dart QPSK-OFDM receiver matching `ChirpDrop_OFDM_Lab/ofdm_receiver.py`
/// and CSI-weighted soft FEC recovery (`physical_fec_experiment.py`).
class OfdmReceiver {
  const OfdmReceiver();

  static const double _minPilotMagnitude = 1e-8;
  static const double _minInbandEnergyRatio = 0.5;

  /// Validates one CP-protected OFDM symbol and strips its leading [cpLen] samples.
  Float64List removeCyclicPrefix(
    List<double> symbolWithCp, {
    int cpLen = OfdmConfig.cpLen,
    int fftSize = OfdmConfig.fftSize,
  }) {
    final expectedLen = cpLen + fftSize;
    if (symbolWithCp.length != expectedLen) {
      throw OfdmReceiveException(
        'Expected $expectedLen samples per OFDM symbol, got ${symbolWithCp.length}.',
      );
    }
    final out = Float64List(fftSize);
    for (int i = 0; i < expectedLen; i++) {
      final v = symbolWithCp[i];
      if (!v.isFinite) {
        throw OfdmReceiveException('OFDM symbol contains NaN or Infinity at $i.');
      }
      if (i >= cpLen) {
        out[i - cpLen] = v;
      }
    }
    return out;
  }

  /// Transforms a CP-stripped time-domain symbol of length [fftSize] into complex FFT bins.
  List<Complex> fftDemodulate(
    List<double> usefulSymbol, {
    int fftSize = OfdmConfig.fftSize,
  }) {
    if (usefulSymbol.length != fftSize) {
      throw OfdmReceiveException(
        'Expected $fftSize useful symbol samples, got ${usefulSymbol.length}.',
      );
    }
    return Radix2Fft.forSize(fftSize).fftReal(usefulSymbol);
  }

  /// Computes fraction of total FFT bin energy lying on positive & negative active bins.
  double computeInbandEnergyRatio(List<Complex> rxSpectrum) {
    if (rxSpectrum.length != OfdmConfig.fftSize) {
      throw OfdmReceiveException(
        'Expected spectrum of length ${OfdmConfig.fftSize}, got ${rxSpectrum.length}.',
      );
    }
    double totalEnergy = 0.0;
    for (final bin in rxSpectrum) {
      totalEnergy += bin.absSquared;
    }
    if (totalEnergy <= 0.0) {
      return 0.0;
    }
    double activeEnergy = 0.0;
    for (final b in OfdmConfig.activeBins) {
      activeEnergy += rxSpectrum[b].absSquared;
      activeEnergy += rxSpectrum[OfdmConfig.fftSize - b].absSquared;
    }
    return activeEnergy / totalEnergy;
  }

  /// Estimates complex channel gains on all 80 data bins via known 16 pilots and
  /// piecewise linear interpolation with edge clamping (matching `numpy.interp`).
  OfdmChannelEstimate estimateChannel(
    List<Complex> rxSpectrum, {
    List<int>? pilotBins,
    List<Complex>? pilotSymbols,
    List<int>? dataBins,
  }) {
    if (rxSpectrum.length != OfdmConfig.fftSize) {
      throw OfdmReceiveException(
        'Expected spectrum of length ${OfdmConfig.fftSize}, got ${rxSpectrum.length}.',
      );
    }
    for (int i = 0; i < rxSpectrum.length; i++) {
      if (!rxSpectrum[i].isFinite) {
        throw OfdmReceiveException('FFT spectrum contains NaN or Infinity at $i.');
      }
    }

    final inbandRatio = computeInbandEnergyRatio(rxSpectrum);
    if (inbandRatio < _minInbandEnergyRatio) {
      throw OfdmReceiveException(
        'Invalid OFDM symbol spectrum: active-band energy ratio '
        '${inbandRatio.toStringAsFixed(3)} is below $_minInbandEnergyRatio.',
      );
    }

    final pBins = pilotBins ?? OfdmConfig.pilotBins;
    final pSyms = pilotSymbols ?? OfdmConfig.defaultPilots;
    final dBins = dataBins ?? OfdmConfig.dataBins;
    if (pBins.length != pSyms.length || pBins.isEmpty) {
      throw const OfdmReceiveException(
        'Pilot bins and pilot symbols must be matching non-empty lists.',
      );
    }

    final hPilots = List<Complex>.filled(pBins.length, Complex.zero);
    double minGain = double.infinity;
    double sumGain = 0.0;

    for (int i = 0; i < pBins.length; i++) {
      final h = rxSpectrum[pBins[i]] / pSyms[i];
      if (!h.isFinite) {
        throw const OfdmReceiveException(
          'Non-finite pilot channel estimate encountered.',
        );
      }
      final mag = h.abs;
      if (mag < minGain) minGain = mag;
      sumGain += mag;
      hPilots[i] = h;
    }

    final meanGain = sumGain / pBins.length;
    if (minGain <= _minPilotMagnitude) {
      throw OfdmReceiveException(
        'Pilot energy too low or invalid for channel estimation '
        '(minGain=$minGain).',
      );
    }

    final hData = linearInterpComplex(dBins, pBins, hPilots);
    return OfdmChannelEstimate(
      channelData: hData,
      meanPilotGain: meanGain,
      inbandEnergyRatio: inbandRatio,
    );
  }

  /// Zero-forcing per-subcarrier equalization (`rx / channelEst`).
  List<Complex> equalizeSubcarriers(
    List<Complex> rxDataSymbols,
    List<Complex> channelEst,
  ) {
    if (rxDataSymbols.length != channelEst.length) {
      throw OfdmReceiveException(
        'Mismatched symbol/channel lengths: '
        '${rxDataSymbols.length} vs ${channelEst.length}.',
      );
    }
    final out = List<Complex>.filled(rxDataSymbols.length, Complex.zero);
    for (int i = 0; i < rxDataSymbols.length; i++) {
      final ch = channelEst[i];
      if (ch.abs <= _minPilotMagnitude) {
        throw OfdmReceiveException(
          'Channel estimate contains near-zero bin gain at index $i.',
        );
      }
      out[i] = rxDataSymbols[i] / ch;
    }
    return out;
  }

  /// Demodulates an uncoded symbol-aligned OFDM waveform back into the original bytes.
  OfdmDecodeResult decodeWaveform(
    List<double> waveform, {
    int? expectedBytes,
  }) {
    if (waveform.isEmpty) {
      throw const OfdmReceiveException('Waveform must not be empty.');
    }
    double maxAbs = 0.0;
    for (int i = 0; i < waveform.length; i++) {
      final v = waveform[i];
      if (!v.isFinite) {
        throw OfdmReceiveException('Waveform contains NaN or Infinity at $i.');
      }
      final absV = v.abs();
      if (absV > maxAbs) maxAbs = absV;
    }
    if (waveform.length % OfdmConfig.symbolSamples != 0) {
      throw OfdmReceiveException(
        'Incomplete OFDM symbol: sample count ${waveform.length} is not a '
        'multiple of ${OfdmConfig.symbolSamples} samples.',
      );
    }
    if (maxAbs <= 0.0) {
      throw const OfdmReceiveException('Waveform has zero energy.');
    }

    final symbolCount = waveform.length ~/ OfdmConfig.symbolSamples;
    final allBits = Uint8List(symbolCount * OfdmConfig.dataBitsPerOfdmSymbol);
    double sumPilotGain = 0.0;
    double sumInband = 0.0;

    for (int m = 0; m < symbolCount; m++) {
      final start = m * OfdmConfig.symbolSamples;
      final symWithCp = waveform.sublist(start, start + OfdmConfig.symbolSamples);
      final useful = removeCyclicPrefix(symWithCp);
      final spectrum = fftDemodulate(useful);
      final chEst = estimateChannel(spectrum);

      final rxData = <Complex>[
        for (final b in OfdmConfig.dataBins) spectrum[b],
      ];
      final equalized = equalizeSubcarriers(rxData, chEst.channelData);
      final symBits = QpskModem.demodulate(equalized);
      allBits.setAll(m * OfdmConfig.dataBitsPerOfdmSymbol, symBits);

      sumPilotGain += chEst.meanPilotGain;
      sumInband += chEst.inbandEnergyRatio;
    }

    final unpadded = _unpadBits(allBits, symbolCount, expectedBytes);
    final recovered = bitsToBytes(unpadded.bits);

    return OfdmDecodeResult(
      bytes: recovered,
      stats: OfdmDecodeStats(
        sampleRate: OfdmConfig.sampleRate,
        sampleCount: waveform.length,
        symbolCount: symbolCount,
        recoveredBytes: recovered.length,
        paddingBitsRemoved: unpadded.paddingRemoved,
        meanPilotGain: sumPilotGain / symbolCount,
        inbandEnergyRatio: sumInband / symbolCount,
      ),
    );
  }

  /// Demodulates a symbol-aligned coded OFDM packet waveform produced by
  /// [OfdmTransmitter.encodeCodedPacket] using pilot channel estimation,
  /// CSI-weighted matched-filter soft metrics, stride-29 deinterleaving,
  /// terminated K=7 soft Viterbi decoding, and IEEE CRC-32 validation.
  CodedOfdmDecodeResult decodeCodedPacket(
    List<double> waveform, {
    int? expectedPayloadLength,
  }) {
    if (waveform.isEmpty) {
      throw const OfdmReceiveException('Waveform must not be empty.');
    }
    if (waveform.length % OfdmConfig.symbolSamples != 0) {
      throw OfdmReceiveException(
        'Incomplete OFDM symbol: sample count ${waveform.length} is not a '
        'multiple of ${OfdmConfig.symbolSamples} samples.',
      );
    }

    final symbolCount = waveform.length ~/ OfdmConfig.symbolSamples;
    final totalInterleavedSlots = symbolCount * OfdmConfig.dataBitsPerOfdmSymbol;
    final softGrid = Float64List(totalInterleavedSlots);

    double sumPilotGain = 0.0;
    double sumInband = 0.0;

    for (int m = 0; m < symbolCount; m++) {
      final start = m * OfdmConfig.symbolSamples;
      final symWithCp = waveform.sublist(start, start + OfdmConfig.symbolSamples);
      final useful = removeCyclicPrefix(symWithCp);
      final spectrum = fftDemodulate(useful);
      final chEst = estimateChannel(spectrum);

      final hData = chEst.channelData;
      double hPowSum = 0.0;
      for (final h in hData) {
        hPowSum += h.absSquared;
      }
      final hPowNorm = (hPowSum / hData.length) + 1e-18;
      final denom = hPowNorm * OfdmConfig.invSqrt2;

      final baseOffset = m * OfdmConfig.dataBitsPerOfdmSymbol;
      for (int k = 0; k < OfdmConfig.dataBins.length; k++) {
        final y = spectrum[OfdmConfig.dataBins[k]];
        // Matched-filter LLR weighted by |H|^2: Re/Im(y * conj(H)) / (mean|H|^2 * invSqrt2)
        final mf = y * hData[k].conj;
        softGrid[baseOffset + 2 * k] = mf.real / denom;
        softGrid[baseOffset + 2 * k + 1] = mf.imag / denom;
      }

      sumPilotGain += chEst.meanPilotGain;
      sumInband += chEst.inbandEnergyRatio;
    }

    final interleaver = FrequencyInterleaver(
      numCarriers: OfdmConfig.numDataCarriers,
      numSymbols: symbolCount,
    );
    final softDeinterleaved = interleaver.deinterleaveSoft(softGrid);

    final candidateWireLengths = <int>[];
    if (expectedPayloadLength != null) {
      if (expectedPayloadLength < 0) {
        throw ArgumentError.value(
          expectedPayloadLength,
          'expectedPayloadLength',
          'Must be non-negative.',
        );
      }
      final exactWireLen = overheadSize + expectedPayloadLength;
      final neededSymbols = FrequencyInterleaver.symbolsRequiredForBits(
        ConvolutionalFecCodec.encodedBitCount(exactWireLen * 8),
        numCarriers: OfdmConfig.numDataCarriers,
      );
      if (neededSymbols != symbolCount) {
        throw OfdmReceiveException(
          'expectedPayloadLength=$expectedPayloadLength requires $neededSymbols '
          'OFDM symbol(s), but waveform has $symbolCount symbol(s).',
        );
      }
      candidateWireLengths.add(exactWireLen);
    } else {
      // Enumerate every valid wire byte length that maps exactly to `symbolCount`.
      final prevCap = (symbolCount - 1) * OfdmConfig.dataBitsPerOfdmSymbol;
      final curCap = symbolCount * OfdmConfig.dataBitsPerOfdmSymbol;
      final minWire = math.max(minPacketSize, ((prevCap ~/ 2) - 6) ~/ 8 + 1);
      final maxWire = ((curCap ~/ 2) - 6) ~/ 8;
      for (int w = minWire; w <= maxWire; w++) {
        if (FrequencyInterleaver.symbolsRequiredForBits(
              ConvolutionalFecCodec.encodedBitCount(w * 8),
              numCarriers: OfdmConfig.numDataCarriers,
            ) ==
            symbolCount) {
          candidateWireLengths.add(w);
        }
      }
    }

    Object? lastError;
    for (final wireLen in candidateWireLengths) {
      try {
        final wireRx = ConvolutionalFecCodec.instance.decodeSoftToBytes(
          softDeinterleaved,
          wireLen,
        );
        final pkt = decodePacket(wireRx);

        // Estimate how many raw hard coded-bit decisions differed from re-encoded wire.
        final cleanCoded = ConvolutionalFecCodec.instance.encodeBytes(wireRx);
        final cleanInterleaved = interleaver.interleaveBits(cleanCoded);
        int hardDiffs = 0;
        for (int i = 0; i < cleanCoded.length; i++) {
          final pos = interleaver.permutation[i];
          final hardBit = softGrid[pos] >= 0.0 ? 0 : 1;
          if (hardBit != cleanInterleaved[pos]) {
            hardDiffs++;
          }
        }

        return CodedOfdmDecodeResult(
          packet: pkt,
          wireBytes: wireRx,
          symbolCount: symbolCount,
          meanPilotGain: sumPilotGain / symbolCount,
          inbandEnergyRatio: sumInband / symbolCount,
          rawHardBitErrorsEstimated: hardDiffs,
        );
      } catch (e) {
        lastError = e;
      }
    }

    throw OfdmReceiveException(
      'Failed to recover a CRC-valid coded OFDM packet from $symbolCount symbol(s)'
      '${lastError != null ? ': $lastError' : '.'}',
    );
  }

  /// Piecewise-linear complex interpolation across sorted reference bins [xp],
  /// clamping outside `[xp.first, xp.last]` to match `numpy.interp`.
  List<Complex> linearInterpComplex(
    List<int> xs,
    List<int> xp,
    List<Complex> fp,
  ) {
    final out = List<Complex>.filled(xs.length, Complex.zero);
    int seg = 0;
    for (int i = 0; i < xs.length; i++) {
      final x = xs[i];
      if (x <= xp.first) {
        out[i] = fp.first;
        continue;
      }
      if (x >= xp.last) {
        out[i] = fp.last;
        continue;
      }
      while (seg + 1 < xp.length && xp[seg + 1] < x) {
        seg++;
      }
      final x0 = xp[seg];
      final x1 = xp[seg + 1];
      final t = (x - x0) / (x1 - x0);
      final p0 = fp[seg];
      final p1 = fp[seg + 1];
      out[i] = Complex(
        p0.real + t * (p1.real - p0.real),
        p0.imag + t * (p1.imag - p0.imag),
      );
    }
    return out;
  }

  _UnpadResult _unpadBits(
    Uint8List recoveredBits,
    int symbolCount,
    int? expectedBytes,
  ) {
    const bytesPerSymbol = OfdmConfig.dataBitsPerOfdmSymbol ~/ 8;
    final totalBits = recoveredBits.length;

    if (expectedBytes != null) {
      final minBytes = (symbolCount - 1) * bytesPerSymbol + 1;
      final maxBytes = symbolCount * bytesPerSymbol;
      if (expectedBytes < minBytes || expectedBytes > maxBytes) {
        throw OfdmReceiveException(
          'expectedBytes=$expectedBytes is incompatible with $symbolCount '
          'OFDM symbol(s) (valid range: $minBytes..$maxBytes).',
        );
      }
      final expectedBitLen = expectedBytes * 8;
      final padLen = totalBits - expectedBitLen;
      final expectedPad = buildOfdmPadBits(padLen);
      for (int i = 0; i < padLen; i++) {
        if (recoveredBits[expectedBitLen + i] != expectedPad[i]) {
          throw const OfdmReceiveException(
            'Final-symbol padding mismatch: waveform appears corrupted or misaligned.',
          );
        }
      }
      return _UnpadResult(
        bits: Uint8List.sublistView(recoveredBits, 0, expectedBitLen),
        paddingRemoved: padLen,
      );
    }

    for (int padBytes = bytesPerSymbol - 1; padBytes > 0; padBytes--) {
      final padBitLen = padBytes * 8;
      if (padBitLen >= totalBits) continue;
      final expectedPad = buildOfdmPadBits(padBitLen);
      final start = totalBits - padBitLen;
      bool matches = true;
      for (int i = 0; i < padBitLen; i++) {
        if (recoveredBits[start + i] != expectedPad[i]) {
          matches = false;
          break;
        }
      }
      if (matches) {
        return _UnpadResult(
          bits: Uint8List.sublistView(recoveredBits, 0, start),
          paddingRemoved: padBitLen,
        );
      }
    }

    return _UnpadResult(bits: recoveredBits, paddingRemoved: 0);
  }
}

class _UnpadResult {
  const _UnpadResult({required this.bits, required this.paddingRemoved});

  final Uint8List bits;
  final int paddingRemoved;
}
