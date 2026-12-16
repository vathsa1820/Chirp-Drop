import 'dart:math' as math;
import 'dart:typed_data';

/// Immutable complex scalar with double-precision real and imaginary parts.
class Complex {
  const Complex(this.real, [this.imag = 0.0]);

  static const Complex zero = Complex(0.0, 0.0);
  static const Complex one = Complex(1.0, 0.0);

  final double real;
  final double imag;

  double get abs {
    final ax = real.abs();
    final ay = imag.abs();
    if (ax == 0.0) return ay;
    if (ay == 0.0) return ax;
    final big = ax >= ay ? ax : ay;
    final small = ax >= ay ? ay : ax;
    final ratio = small / big;
    return big * math.sqrt(1.0 + ratio * ratio);
  }

  double get absSquared => real * real + imag * imag;

  bool get isFinite => real.isFinite && imag.isFinite;

  Complex get conj => Complex(real, -imag);

  Complex operator +(Complex other) =>
      Complex(real + other.real, imag + other.imag);

  Complex operator -(Complex other) =>
      Complex(real - other.real, imag - other.imag);

  Complex operator *(Complex other) => Complex(
    real * other.real - imag * other.imag,
    real * other.imag + imag * other.real,
  );

  Complex operator /(Complex other) {
    final denom = other.real * other.real + other.imag * other.imag;
    if (denom == 0.0) {
      throw ArgumentError('Division by zero Complex value.');
    }
    return Complex(
      (real * other.real + imag * other.imag) / denom,
      (imag * other.real - real * other.imag) / denom,
    );
  }

  Complex scale(double factor) => Complex(real * factor, imag * factor);

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is Complex && other.real == real && other.imag == imag;
  }

  @override
  int get hashCode => Object.hash(real, imag);

  @override
  String toString() =>
      imag >= 0 ? '($real + ${imag}j)' : '($real - ${-imag}j)';
}

/// Exact radix-2 iterative Cooley-Tukey FFT/IFFT engine matching `numpy.fft.fft`
/// and `numpy.fft.ifft` scaling and sign conventions.
class Radix2Fft {
  Radix2Fft(this.size)
    : _cosTable = Float64List(size ~/ 2),
      _sinTable = Float64List(size ~/ 2),
      _bitReversed = Int32List(size) {
    if (size < 2 || (size & (size - 1)) != 0) {
      throw ArgumentError.value(
        size,
        'size',
        'FFT size must be a power of 2 >= 2.',
      );
    }

    final half = size ~/ 2;
    for (int k = 0; k < half; k++) {
      final angle = -2.0 * math.pi * k / size;
      _cosTable[k] = math.cos(angle);
      _sinTable[k] = math.sin(angle);
    }

    int j = 0;
    _bitReversed[0] = 0;
    for (int i = 1; i < size; i++) {
      int bit = size >> 1;
      while ((j & bit) != 0) {
        j ^= bit;
        bit >>= 1;
      }
      j ^= bit;
      _bitReversed[i] = j;
    }
  }

  static final Map<int, Radix2Fft> _cache = <int, Radix2Fft>{};

  /// Returns a cached [Radix2Fft] instance for power-of-2 [size].
  static Radix2Fft forSize(int size) {
    return _cache.putIfAbsent(size, () => Radix2Fft(size));
  }

  final int size;
  final Float64List _cosTable;
  final Float64List _sinTable;
  final Int32List _bitReversed;

  /// Computes the forward DFT of a real-valued time-domain vector of length [size].
  List<Complex> fftReal(List<double> samples) {
    if (samples.length != size) {
      throw ArgumentError.value(
        samples.length,
        'samples.length',
        'Expected exactly $size samples.',
      );
    }
    final real = Float64List(size);
    final imag = Float64List(size);
    for (int i = 0; i < size; i++) {
      final v = samples[i];
      if (!v.isFinite) {
        throw ArgumentError.value(
          v,
          'samples[$i]',
          'Sample contains NaN or Infinity.',
        );
      }
      real[i] = v;
    }
    transformInPlace(real, imag, inverse: false);
    return List<Complex>.generate(
      size,
      (i) => Complex(real[i], imag[i]),
      growable: false,
    );
  }

  /// Computes the forward DFT of a complex vector of length [size].
  List<Complex> fftComplex(List<Complex> input) {
    if (input.length != size) {
      throw ArgumentError.value(
        input.length,
        'input.length',
        'Expected exactly $size values.',
      );
    }
    final real = Float64List(size);
    final imag = Float64List(size);
    for (int i = 0; i < size; i++) {
      final c = input[i];
      if (!c.isFinite) {
        throw ArgumentError.value(
          c,
          'input[$i]',
          'Complex input contains NaN or Infinity.',
        );
      }
      real[i] = c.real;
      imag[i] = c.imag;
    }
    transformInPlace(real, imag, inverse: false);
    return List<Complex>.generate(
      size,
      (i) => Complex(real[i], imag[i]),
      growable: false,
    );
  }

  /// Computes the inverse DFT of a complex spectrum of length [size], scaled by `1 / size`.
  List<Complex> ifftComplex(List<Complex> spectrum) {
    if (spectrum.length != size) {
      throw ArgumentError.value(
        spectrum.length,
        'spectrum.length',
        'Expected exactly $size bins.',
      );
    }
    final real = Float64List(size);
    final imag = Float64List(size);
    for (int i = 0; i < size; i++) {
      final c = spectrum[i];
      if (!c.isFinite) {
        throw ArgumentError.value(
          c,
          'spectrum[$i]',
          'Spectrum contains NaN or Infinity.',
        );
      }
      real[i] = c.real;
      imag[i] = c.imag;
    }
    transformInPlace(real, imag, inverse: true);
    return List<Complex>.generate(
      size,
      (i) => Complex(real[i], imag[i]),
      growable: false,
    );
  }

  /// Performs an in-place radix-2 Cooley-Tukey FFT (`inverse: false`) or
  /// IFFT with `1/size` normalization (`inverse: true`) on [real] and [imag].
  void transformInPlace(
    Float64List real,
    Float64List imag, {
    bool inverse = false,
  }) {
    if (real.length != size || imag.length != size) {
      throw ArgumentError(
        'Expected real and imag buffers of length $size; '
        'got ${real.length} and ${imag.length}.',
      );
    }

    for (int i = 0; i < size; i++) {
      final j = _bitReversed[i];
      if (i < j) {
        final tr = real[i];
        real[i] = real[j];
        real[j] = tr;

        final ti = imag[i];
        imag[i] = imag[j];
        imag[j] = ti;
      }
    }

    final imagSign = inverse ? -1.0 : 1.0;

    for (int len = 2; len <= size; len <<= 1) {
      final halfLen = len >> 1;
      final twiddleStride = size ~/ len;

      for (int blockStart = 0; blockStart < size; blockStart += len) {
        for (int k = 0; k < halfLen; k++) {
          final twIdx = k * twiddleStride;
          final wRe = _cosTable[twIdx];
          final wIm = _sinTable[twIdx] * imagSign;

          final evenIdx = blockStart + k;
          final oddIdx = evenIdx + halfLen;

          final oddRe = real[oddIdx];
          final oddIm = imag[oddIdx];

          final tRe = wRe * oddRe - wIm * oddIm;
          final tIm = wRe * oddIm + wIm * oddRe;

          final evenRe = real[evenIdx];
          final evenIm = imag[evenIdx];

          real[evenIdx] = evenRe + tRe;
          imag[evenIdx] = evenIm + tIm;
          real[oddIdx] = evenRe - tRe;
          imag[oddIdx] = evenIm - tIm;
        }
      }
    }

    if (inverse) {
      final invScale = 1.0 / size;
      for (int i = 0; i < size; i++) {
        real[i] *= invScale;
        imag[i] *= invScale;
      }
    }
  }
}
