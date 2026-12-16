import 'dart:math' as math;
import 'dart:typed_data';

import 'convolutional_fec.dart';
import 'fft.dart';
import 'frequency_interleaver.dart';
import 'ofdm_config.dart';
import 'ofdm_constellation.dart';
import 'packet_framing.dart';

/// Exception thrown by [OfdmTransmitter] on invalid spectra, amplitudes, or parameters.
class OfdmTransmitException implements Exception {
  const OfdmTransmitException(this.message);

  final String message;

  @override
  String toString() => 'OfdmTransmitException: $message';
}

/// Telemetry summary matching `WaveformStats` in `ofdm_transmitter.py`.
class OfdmWaveformStats {
  const OfdmWaveformStats({
    required this.sampleRate,
    required this.sampleCount,
    required this.durationSeconds,
    required this.symbolCount,
    required this.payloadBytes,
    required this.paddingBits,
    required this.peak,
    required this.rms,
    required this.paprDb,
  });

  final int sampleRate;
  final int sampleCount;
  final double durationSeconds;
  final int symbolCount;
  final int payloadBytes;
  final int paddingBits;
  final double peak;
  final double rms;
  final double paprDb;
}

/// Generated float32 PCM waveform paired with [OfdmWaveformStats].
class OfdmTransmitResult {
  const OfdmTransmitResult({
    required this.waveform,
    required this.stats,
  });

  final Float32List waveform;
  final OfdmWaveformStats stats;
}

/// Generated coded packet OFDM payload waveform paired with packet/FEC metadata.
class CodedOfdmTransmitResult {
  const CodedOfdmTransmitResult({
    required this.waveform,
    required this.wireBytes,
    required this.codedBits,
    required this.interleavedBits,
    required this.stats,
  });

  final Float32List waveform;
  final Uint8List wireBytes;
  final Uint8List codedBits;
  final Uint8List interleavedBits;
  final OfdmWaveformStats stats;
}

/// Pure Dart QPSK-OFDM transmitter matching `ChirpDrop_OFDM_Lab/ofdm_transmitter.py`
/// and coded FEC payload generation (`physical_fec_packet_test.py`).
class OfdmTransmitter {
  const OfdmTransmitter();

  /// Places 80 data symbols and 16 pilot symbols onto Hermitian conjugate-symmetric
  /// `2048`-point FFT bins (`X[0]`/`X[N/2]` zero, `X[N - k] == conj(X[k])`).
  List<Complex> allocateSubcarriers(
    List<Complex> dataSymbols, {
    List<Complex>? pilotSymbols,
    int fftSize = OfdmConfig.fftSize,
  }) {
    if (fftSize != OfdmConfig.fftSize) {
      throw OfdmTransmitException(
        'Unsupported fftSize=$fftSize; expected ${OfdmConfig.fftSize}.',
      );
    }
    if (dataSymbols.length != OfdmConfig.numDataCarriers) {
      throw OfdmTransmitException(
        'Expected ${OfdmConfig.numDataCarriers} data symbols, '
        'got ${dataSymbols.length}.',
      );
    }
    for (int i = 0; i < dataSymbols.length; i++) {
      if (!dataSymbols[i].isFinite) {
        throw OfdmTransmitException('dataSymbols[$i] is non-finite.');
      }
    }

    final pilots = pilotSymbols ?? OfdmConfig.defaultPilots;
    if (pilots.length != OfdmConfig.numPilotCarriers) {
      throw OfdmTransmitException(
        'Expected ${OfdmConfig.numPilotCarriers} pilot symbols, '
        'got ${pilots.length}.',
      );
    }
    for (int i = 0; i < pilots.length; i++) {
      if (!pilots[i].isFinite) {
        throw OfdmTransmitException('pilotSymbols[$i] is non-finite.');
      }
    }

    final spectrum = List<Complex>.filled(fftSize, Complex.zero);
    for (int i = 0; i < OfdmConfig.pilotBins.length; i++) {
      final binIdx = OfdmConfig.pilotBins[i];
      final val = pilots[i];
      spectrum[binIdx] = val;
      spectrum[fftSize - binIdx] = val.conj;
    }
    for (int i = 0; i < OfdmConfig.dataBins.length; i++) {
      final binIdx = OfdmConfig.dataBins[i];
      final val = dataSymbols[i];
      spectrum[binIdx] = val;
      spectrum[fftSize - binIdx] = val.conj;
    }
    return spectrum;
  }

  /// Validates Hermitian symmetry, runs the `2048`-point IFFT, checks imaginary
  /// energy within [imagTolerance], and returns the real useful OFDM symbol.
  Float64List generateOfdmSymbol(
    List<Complex> spectrum, {
    double imagTolerance = 1e-10,
  }) {
    if (spectrum.length != OfdmConfig.fftSize) {
      throw OfdmTransmitException(
        'Expected spectrum of length ${OfdmConfig.fftSize}, got ${spectrum.length}.',
      );
    }
    for (int i = 0; i < spectrum.length; i++) {
      if (!spectrum[i].isFinite) {
        throw OfdmTransmitException('spectrum[$i] contains NaN or Infinity.');
      }
    }

    const n = OfdmConfig.fftSize;
    const nyquist = n ~/ 2;
    if (spectrum[0].imag.abs() > imagTolerance ||
        spectrum[nyquist].imag.abs() > imagTolerance) {
      throw const OfdmTransmitException(
        'DC and Nyquist bins must be real-valued.',
      );
    }
    for (int k = 1; k < nyquist; k++) {
      final pos = spectrum[k];
      final negConj = spectrum[n - k].conj;
      if ((pos.real - negConj.real).abs() > imagTolerance ||
          (pos.imag - negConj.imag).abs() > imagTolerance) {
        throw OfdmTransmitException(
          'Spectrum violates Hermitian conjugate symmetry at bin $k.',
        );
      }
    }

    final real = Float64List(n);
    final imag = Float64List(n);
    for (int i = 0; i < n; i++) {
      real[i] = spectrum[i].real;
      imag[i] = spectrum[i].imag;
    }
    Radix2Fft.forSize(n).transformInPlace(real, imag, inverse: true);

    double maxImag = 0.0;
    for (int i = 0; i < n; i++) {
      final absImag = imag[i].abs();
      if (absImag > maxImag) {
        maxImag = absImag;
      }
    }
    if (maxImag > imagTolerance) {
      throw OfdmTransmitException(
        'IFFT produced non-negligible imaginary energy ($maxImag).',
      );
    }
    return real;
  }

  /// Prepends the last [cpLen] samples of [symbol] as a cyclic prefix.
  Float64List addCyclicPrefix(
    List<double> symbol, {
    int cpLen = OfdmConfig.cpLen,
  }) {
    if (symbol.isEmpty) {
      throw const OfdmTransmitException('Symbol must not be empty.');
    }
    if (cpLen < 0 || cpLen > symbol.length) {
      throw OfdmTransmitException(
        'cpLen must be in [0, ${symbol.length}], got $cpLen.',
      );
    }
    final out = Float64List(cpLen + symbol.length);
    final cpStart = symbol.length - cpLen;
    for (int i = 0; i < cpLen; i++) {
      out[i] = symbol[cpStart + i];
    }
    for (int i = 0; i < symbol.length; i++) {
      out[cpLen + i] = symbol[i];
    }
    return out;
  }

  /// Normalizes real samples to normalized `float32` PCM without exceeding [amplitude].
  Float32List normalizeWaveform(
    List<double> samples, {
    double amplitude = OfdmConfig.defaultAmplitude,
  }) {
    if (!amplitude.isFinite || amplitude <= 0.0 || amplitude > 1.0) {
      throw OfdmTransmitException(
        'amplitude must be in (0.0, 1.0], got $amplitude.',
      );
    }
    if (samples.isEmpty) {
      throw const OfdmTransmitException('Waveform must not be empty.');
    }

    double peak = 0.0;
    for (int i = 0; i < samples.length; i++) {
      final v = samples[i];
      if (!v.isFinite) {
        throw OfdmTransmitException('Waveform contains NaN or Infinity at $i.');
      }
      final absV = v.abs();
      if (absV > peak) peak = absV;
    }
    if (peak <= 0.0) {
      throw const OfdmTransmitException(
        'Generated waveform has zero energy and cannot be normalized.',
      );
    }

    final scale = (amplitude * (1.0 - 1e-6)) / peak;
    final out = Float32List(samples.length);
    for (int i = 0; i < samples.length; i++) {
      final scaled = samples[i] * scale;
      out[i] = scaled.clamp(-amplitude, amplitude).toDouble();
    }
    return out;
  }

  /// Computes peak, RMS, and PAPR metrics for a generated waveform.
  OfdmWaveformStats measureWaveformStats(
    List<double> waveform, {
    required int payloadBytes,
    required int symbolCount,
    required int paddingBits,
    int sampleRate = OfdmConfig.sampleRate,
  }) {
    double peak = 0.0;
    double sumSq = 0.0;
    for (int i = 0; i < waveform.length; i++) {
      final v = waveform[i];
      final absV = v.abs();
      if (absV > peak) peak = absV;
      sumSq += v * v;
    }
    final rms = waveform.isEmpty ? 0.0 : math.sqrt(sumSq / waveform.length);
    final paprDb = rms > 0.0 ? 20.0 * math.log(peak / rms) / math.ln10 : 0.0;
    return OfdmWaveformStats(
      sampleRate: sampleRate,
      sampleCount: waveform.length,
      durationSeconds: waveform.length / sampleRate,
      symbolCount: symbolCount,
      payloadBytes: payloadBytes,
      paddingBits: paddingBits,
      peak: peak,
      rms: rms,
      paprDb: paprDb,
    );
  }

  /// Encodes raw [data] bytes directly into an uncoded real `float32` OFDM waveform,
  /// matching `ofdm_transmitter.generate_ofdm_waveform()`.
  OfdmTransmitResult generateWaveform(
    List<int> data, {
    double amplitude = OfdmConfig.defaultAmplitude,
  }) {
    if (data.isEmpty) {
      throw const OfdmTransmitException('Input data must not be empty.');
    }

    final rawBits = bytesToBits(data);
    final remainder = rawBits.length % OfdmConfig.dataBitsPerOfdmSymbol;
    final paddingBits =
        (OfdmConfig.dataBitsPerOfdmSymbol - remainder) %
        OfdmConfig.dataBitsPerOfdmSymbol;
    final padBits = buildOfdmPadBits(paddingBits);

    final paddedBits = Uint8List(rawBits.length + paddingBits)
      ..setAll(0, rawBits)
      ..setAll(rawBits.length, padBits);

    return _modulateBitsToWaveform(
      paddedBits,
      payloadBytes: data.length,
      paddingBits: paddingBits,
      amplitude: amplitude,
    );
  }

  /// Encodes an arbitrary binary [payload] through ChirpDrop's packet framing
  /// (`CD` v1 + CRC-32), K=7 rate-1/2 convolutional FEC, and stride-29 frequency
  /// interleaving into a multi-symbol `float32` OFDM payload waveform using [modulation].
  CodedOfdmTransmitResult encodeCodedPacket(
    List<int> payload, {
    int packetId = 0,
    double amplitude = OfdmConfig.defaultAmplitude,
    OfdmModulation modulation = OfdmModulation.qpsk,
  }) {
    final wireBytes = encodePacket(payload, packetId: packetId);
    final codedBits = ConvolutionalFecCodec.instance.encodeBytes(wireBytes);
    final numSymbols = FrequencyInterleaver.symbolsRequiredForBits(
      codedBits.length,
      numCarriers: OfdmConfig.numDataCarriers,
      bitsPerSymbol: modulation.bitsPerSymbol,
    );
    final interleaver = FrequencyInterleaver(
      numCarriers: OfdmConfig.numDataCarriers,
      numSymbols: numSymbols,
      bitsPerSubcarrier: modulation.bitsPerSymbol,
    );
    final interleavedBits = interleaver.interleaveBits(codedBits);
    final paddingBits = interleaver.totalBits - codedBits.length;

    final tx = _modulateBitsToWaveform(
      interleavedBits,
      payloadBytes: wireBytes.length,
      paddingBits: paddingBits,
      amplitude: amplitude,
      modulation: modulation,
    );

    return CodedOfdmTransmitResult(
      waveform: tx.waveform,
      wireBytes: wireBytes,
      codedBits: codedBits,
      interleavedBits: interleavedBits,
      stats: tx.stats,
    );
  }

  OfdmTransmitResult _modulateBitsToWaveform(
    Uint8List fullBits, {
    required int payloadBytes,
    required int paddingBits,
    required double amplitude,
    OfdmModulation modulation = OfdmModulation.qpsk,
  }) {
    final bitsPerSym = modulation.dataBitsPerOfdmSymbol;
    if (fullBits.isEmpty || fullBits.length % bitsPerSym != 0) {
      throw OfdmTransmitException(
        'Padded bit length (${fullBits.length}) must be a positive multiple of $bitsPerSym.',
      );
    }

    final symbolCount = fullBits.length ~/ bitsPerSym;
    final rawSamples = Float64List(symbolCount * OfdmConfig.symbolSamples);

    for (int m = 0; m < symbolCount; m++) {
      final bitChunk = Uint8List.sublistView(
        fullBits,
        m * bitsPerSym,
        (m + 1) * bitsPerSym,
      );
      final dataSymbols = OfdmConstellationModem.modulate(bitChunk, modulation);
      final spectrum = allocateSubcarriers(dataSymbols);
      final useful = generateOfdmSymbol(spectrum);
      final withCp = addCyclicPrefix(useful, cpLen: OfdmConfig.cpLen);
      rawSamples.setAll(m * OfdmConfig.symbolSamples, withCp);
    }

    final waveform = normalizeWaveform(rawSamples, amplitude: amplitude);
    final stats = measureWaveformStats(
      waveform,
      payloadBytes: payloadBytes,
      symbolCount: symbolCount,
      paddingBits: paddingBits,
    );
    return OfdmTransmitResult(waveform: waveform, stats: stats);
  }
}
