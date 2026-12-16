import 'dart:math' as math;
import 'dart:typed_data';

import 'fft.dart';

/// Supported OFDM data subcarrier modulation schemes for ChirpDrop 2.0.
///
/// [qpsk] (`wireId = 0x02`) is the baseline production mode and fallback.
enum OfdmModulation {
  bpsk(wireId: 0x01, bitsPerSymbol: 1, label: 'BPSK'),
  qpsk(wireId: 0x02, bitsPerSymbol: 2, label: 'QPSK'),
  qam16(wireId: 0x03, bitsPerSymbol: 4, label: '16-QAM');

  const OfdmModulation({
    required this.wireId,
    required this.bitsPerSymbol,
    required this.label,
  });

  final int wireId;
  final int bitsPerSymbol;
  final String label;

  int get dataBitsPerOfdmSymbol => OfdmConfig.numDataCarriers * bitsPerSymbol;

  static OfdmModulation fromWireId(int id) {
    for (final mode in OfdmModulation.values) {
      if (mode.wireId == id) return mode;
    }
    throw FormatException(
      'Unsupported OFDM modulation wire ID: 0x${id.toRadixString(16).padLeft(2, '0')}.',
    );
  }
}

/// Baseline OFDM physical-layer configuration matching `ofdm_transmitter.py`
/// in `ChirpDrop_OFDM_Lab`:
/// - Sample rate: `48,000 Hz`
/// - FFT size: `2048` (`df = 23.4375 Hz`)
/// - Cyclic prefix: `1024` samples (`3072` samples per OFDM symbol)
/// - Active bins: `52..147` inclusive (`96` bins: `16` pilots + `80` data)
abstract final class OfdmConfig {
  static const int sampleRate = 48000;
  static const int fftSize = 2048;
  static const int cpLen = 1024;
  static const int symbolSamples = fftSize + cpLen; // 3072

  static const int activeStartBin = 52; // 1218.75 Hz
  static const int activeEndBin = 147; // 3445.3125 Hz inclusive
  static const int pilotSpacing = 6;

  static const int bitsPerQpskSymbol = 2;
  static const double defaultAmplitude = 0.5;

  /// Deterministic balanced tail-padding bit pattern (`"1001011011000101"`).
  static const List<int> padPatternBits = <int>[
    1, 0, 0, 1, 0, 1, 1, 0,
    1, 1, 0, 0, 0, 1, 0, 1,
  ];

  static final double invSqrt2 = 1.0 / math.sqrt2;

  /// Active FFT bins `52..147` (`96` subcarriers).
  static final List<int> activeBins = List<int>.unmodifiable(
    List<int>.generate(
      activeEndBin - activeStartBin + 1,
      (i) => activeStartBin + i,
    ),
  );

  /// Pilot FFT bins (`52, 58, ..., 142`; `16` subcarriers).
  static final List<int> pilotBins = List<int>.unmodifiable(
    <int>[
      for (int b = activeStartBin; b <= activeEndBin; b += pilotSpacing) b,
    ],
  );

  /// Data FFT bins (`80` non-pilot subcarriers in `52..147`).
  static final List<int> dataBins = List<int>.unmodifiable(
    activeBins.where((b) => (b - activeStartBin) % pilotSpacing != 0),
  );

  static const int numActiveCarriers = 96;
  static const int numPilotCarriers = 16;
  static const int numDataCarriers = 80;
  static const int dataBitsPerOfdmSymbol =
      numDataCarriers * bitsPerQpskSymbol; // 160 bits

  /// Deterministic pseudo-random BPSK pilots (`+1` / `-1`) matching `DEFAULT_PILOTS`.
  static final List<Complex> defaultPilots = List<Complex>.unmodifiable(
    <int>[1, -1, 1, 1, -1, 1, -1, -1, 1, 1, -1, -1, 1, -1, 1, 1]
        .map((s) => Complex(s.toDouble(), 0.0)),
  );
}

/// Gray-coded unit-energy QPSK mapper/demapper matching `ofdm_transmitter.py`
/// and `ofdm_receiver.py`:
/// - `00` -> `(+1/sqrt(2), +1/sqrt(2))`
/// - `01` -> `(+1/sqrt(2), -1/sqrt(2))`
/// - `11` -> `(-1/sqrt(2), -1/sqrt(2))`
/// - `10` -> `(-1/sqrt(2), +1/sqrt(2))`
abstract final class QpskModem {
  /// Maps an even-length, non-empty `0`/`1` bit sequence to Gray-coded QPSK symbols.
  static List<Complex> modulate(List<int> bits) {
    if (bits.isEmpty) {
      throw ArgumentError.value(bits, 'bits', 'Bit list must not be empty.');
    }
    if (bits.length.isOdd) {
      throw ArgumentError.value(
        bits.length,
        'bits.length',
        'Bit length (${bits.length}) must be even for QPSK modulation.',
      );
    }

    final invSqrt2 = OfdmConfig.invSqrt2;
    final symbolCount = bits.length ~/ 2;
    final out = List<Complex>.filled(symbolCount, Complex.zero);

    for (int i = 0; i < symbolCount; i++) {
      final b0 = bits[i * 2];
      final b1 = bits[i * 2 + 1];
      if ((b0 != 0 && b0 != 1) || (b1 != 0 && b1 != 1)) {
        throw ArgumentError('Bits must contain only 0 and 1.');
      }
      out[i] = Complex(
        b0 == 0 ? invSqrt2 : -invSqrt2,
        b1 == 0 ? invSqrt2 : -invSqrt2,
      );
    }
    return out;
  }

  /// Demaps equalized complex QPSK symbols back to MSB-first `0`/`1` bits.
  static Uint8List demodulate(List<Complex> symbols) {
    if (symbols.isEmpty) {
      throw ArgumentError.value(
        symbols,
        'symbols',
        'Symbols list must not be empty.',
      );
    }
    final out = Uint8List(symbols.length * 2);
    for (int i = 0; i < symbols.length; i++) {
      final s = symbols[i];
      if (!s.isFinite) {
        throw ArgumentError.value(
          s,
          'symbols[$i]',
          'Equalized QPSK symbol contains NaN or Infinity.',
        );
      }
      out[i * 2] = s.real >= 0.0 ? 0 : 1;
      out[i * 2 + 1] = s.imag >= 0.0 ? 0 : 1;
    }
    return out;
  }
}

/// Builds the exact deterministic tail padding sequence matching `_PAD_PATTERN`.
Uint8List buildOfdmPadBits(int paddingBits) {
  if (paddingBits < 0) {
    throw ArgumentError.value(paddingBits, 'paddingBits', 'Must be >= 0.');
  }
  final out = Uint8List(paddingBits);
  final pat = OfdmConfig.padPatternBits;
  for (int i = 0; i < paddingBits; i++) {
    out[i] = pat[i % pat.length];
  }
  return out;
}
