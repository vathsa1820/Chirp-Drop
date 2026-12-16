import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/modem.dart';
import 'package:flutter_test/flutter_test.dart';

double _nextGaussian(math.Random rng) {
  final u1 = math.max(rng.nextDouble(), 1e-12);
  final u2 = rng.nextDouble();
  return math.sqrt(-2.0 * math.log(u1)) * math.cos(2.0 * math.pi * u2);
}

List<double> _addAwgn(List<double> signal, double snrDb, math.Random rng) {
  double sumSq = 0.0;
  for (final s in signal) {
    sumSq += s * s;
  }
  final sigPower = sumSq / signal.length;
  final snrLinear = math.pow(10.0, snrDb / 10.0).toDouble();
  final noiseStd = math.sqrt(sigPower / snrLinear);

  final out = Float64List(signal.length);
  for (int i = 0; i < signal.length; i++) {
    out[i] = signal[i] + _nextGaussian(rng) * noiseStd;
  }
  return out;
}

List<double> _applyMultipath(
  List<double> signal,
  List<(int delaySamples, double gain)> reflections,
) {
  final out = Float64List.fromList(signal);
  for (final (delay, gain) in reflections) {
    for (int i = delay; i < signal.length; i++) {
      out[i] += gain * signal[i - delay];
    }
  }
  return out;
}

void main() {
  const tx = OfdmTransmitter();
  const rx = OfdmReceiver();

  group('OFDM Configuration & QPSK Mapping', () {
    test('configuration matches OFDM laboratory constants exactly', () {
      expect(OfdmConfig.sampleRate, 48000);
      expect(OfdmConfig.fftSize, 2048);
      expect(OfdmConfig.cpLen, 1024);
      expect(OfdmConfig.symbolSamples, 3072);
      expect(OfdmConfig.activeBins.length, 96);
      expect(OfdmConfig.activeBins.first, 52);
      expect(OfdmConfig.activeBins.last, 147);
      expect(OfdmConfig.pilotBins, <int>[
        52, 58, 64, 70, 76, 82, 88, 94, 100, 106, 112, 118, 124, 130, 136, 142,
      ]);
      expect(OfdmConfig.dataBins.length, 80);
      expect(
        OfdmConfig.dataBins.sublist(0, 10),
        <int>[53, 54, 55, 56, 57, 59, 60, 61, 62, 63],
      );
      expect(
        OfdmConfig.dataBins.sublist(OfdmConfig.dataBins.length - 10),
        <int>[137, 138, 139, 140, 141, 143, 144, 145, 146, 147],
      );
    });

    test('Gray-coded QPSK matches Python mapping and round-trips cleanly', () {
      final qpsk = QpskModem.modulate(<int>[0, 0, 0, 1, 1, 1, 1, 0]);
      const invSqrt2 = 0.7071067811865476;
      expect(qpsk[0].real, closeTo(invSqrt2, 1e-12));
      expect(qpsk[0].imag, closeTo(invSqrt2, 1e-12));
      expect(qpsk[1].real, closeTo(invSqrt2, 1e-12));
      expect(qpsk[1].imag, closeTo(-invSqrt2, 1e-12));
      expect(qpsk[2].real, closeTo(-invSqrt2, 1e-12));
      expect(qpsk[2].imag, closeTo(-invSqrt2, 1e-12));
      expect(qpsk[3].real, closeTo(-invSqrt2, 1e-12));
      expect(qpsk[3].imag, closeTo(invSqrt2, 1e-12));

      final bits = List<int>.generate(160, (i) => ((i * 5 + 1) >> 1) & 1);
      expect(QpskModem.demodulate(QpskModem.modulate(bits)), bits);

      expect(() => QpskModem.modulate(<int>[]), throwsArgumentError);
      expect(() => QpskModem.modulate(<int>[0, 1, 0]), throwsArgumentError);
    });
  });

  group('Transmitter Subcarriers, Hermitian Symmetry & Cyclic Prefix', () {
    test('subcarrier allocation enforces Hermitian symmetry and zero out-of-band bins', () {
      final dataSyms = QpskModem.modulate(
        List<int>.generate(160, (i) => (i * 3 + 1) & 1),
      );
      final spec = tx.allocateSubcarriers(dataSyms);
      expect(spec.length, 2048);
      expect(spec[0], Complex.zero);
      expect(spec[1024], Complex.zero);

      for (int i = 0; i < OfdmConfig.pilotBins.length; i++) {
        final b = OfdmConfig.pilotBins[i];
        expect(spec[b], OfdmConfig.defaultPilots[i]);
        expect(spec[2048 - b], OfdmConfig.defaultPilots[i].conj);
      }
      for (int i = 0; i < OfdmConfig.dataBins.length; i++) {
        final b = OfdmConfig.dataBins[i];
        expect(spec[b], dataSyms[i]);
        expect(spec[2048 - b], dataSyms[i].conj);
      }

      // Guard and out-of-band bins remain strictly zero
      for (int b = 0; b < 52; b++) {
        expect(spec[b], Complex.zero);
      }
      for (int b = 148; b <= 1024; b++) {
        expect(spec[b], Complex.zero);
      }

      // Valid Hermitian spectrum produces finite real useful symbol and exact CP
      final useful = tx.generateOfdmSymbol(spec);
      expect(useful.length, 2048);
      final withCp = tx.addCyclicPrefix(useful);
      expect(withCp.length, 3072);
      for (int i = 0; i < 1024; i++) {
        expect(withCp[i], withCp[2048 + i]);
      }

      // Reject broken Hermitian symmetry or non-real DC bin
      final brokenSym = List<Complex>.from(spec)..[60] = const Complex(2.0, 1.0);
      expect(
        () => tx.generateOfdmSymbol(brokenSym),
        throwsA(isA<OfdmTransmitException>()),
      );
      final brokenDc = List<Complex>.from(spec)..[0] = const Complex(0.0, 0.5);
      expect(
        () => tx.generateOfdmSymbol(brokenDc),
        throwsA(isA<OfdmTransmitException>()),
      );
    });

    test('FFT and IFFT round-trip preserves exact complex spectra', () {
      final fft = Radix2Fft.forSize(2048);
      final dataSyms = QpskModem.modulate(
        List<int>.generate(160, (i) => (i * 7 + 2) & 1),
      );
      final spec = tx.allocateSubcarriers(dataSyms);
      final timeDomain = fft.ifftComplex(spec);
      final recoveredSpec = fft.fftComplex(timeDomain);

      for (int k = 0; k < 2048; k++) {
        expect(recoveredSpec[k].real, closeTo(spec[k].real, 1e-10));
        expect(recoveredSpec[k].imag, closeTo(spec[k].imag, 1e-10));
      }
    });
  });

  group('Python OFDM Laboratory Compatibility', () {
    test('generateWaveform matches ofdm_transmitter.py samples and stats', () {
      // Vector 1: b"ChirpDrop"
      final res1 = tx.generateWaveform(ascii.encode('ChirpDrop'));
      expect(res1.stats.sampleCount, 3072);
      expect(res1.stats.symbolCount, 1);
      expect(res1.stats.paddingBits, 88);
      expect(res1.stats.peak, closeTo(0.4999995, 1e-6));
      expect(res1.stats.rms, closeTo(0.137046, 1e-6));
      expect(res1.stats.peak, lessThanOrEqualTo(0.5));

      const expectedFirst8 = <double>[
        0.011617, 0.0092399, 0.012991, 0.0244608,
        0.0431319, 0.066304, 0.0894891, 0.1072221,
      ];
      for (int i = 0; i < 8; i++) {
        expect(res1.waveform[i], closeTo(expectedFirst8[i], 1e-6));
      }
      for (int i = 0; i < 1024; i++) {
        expect(res1.waveform[i], res1.waveform[2048 + i]);
      }

      // Vector 2: 60-byte baseline message
      final msg = ascii.encode(
        'ChirpDrop 2.0 experimental acoustic OFDM transmitter baseline.',
      );
      final res2 = tx.generateWaveform(msg);
      expect(res2.stats.sampleCount, 12288);
      expect(res2.stats.symbolCount, 4);
      expect(res2.stats.paddingBits, 144);
      expect(res2.stats.peak, closeTo(0.4999995, 1e-6));
      expect(res2.stats.rms, closeTo(0.1053695, 1e-6));
      expect(res2.stats.paprDb, closeTo(13.5251, 1e-3));

      const expectedBaselineFirst8 = <double>[
        0.0089879, 0.0564194, 0.0973535, 0.1272044,
        0.1429705, 0.1435524, 0.129783, 0.1041807,
      ];
      const expectedSym2First8 = <double>[
        -0.0127108, -0.0348655, -0.047722, -0.0511154,
        -0.0465099, -0.0365476, -0.0244265, -0.013236,
      ];
      for (int i = 0; i < 8; i++) {
        expect(res2.waveform[i], closeTo(expectedBaselineFirst8[i], 1e-6));
        expect(res2.waveform[3072 + i], closeTo(expectedSym2First8[i], 1e-6));
      }

      final dec2 = rx.decodeWaveform(res2.waveform);
      expect(dec2.bytes, msg);
      expect(dec2.stats.meanPilotGain, closeTo(15.7115743, 1e-5));
      expect(dec2.stats.inbandEnergyRatio, closeTo(1.0, 1e-6));
    });
  });

  group('Ideal, AWGN & Multipath Loopback + Coded Packet Recovery', () {
    test('uncoded loopback handles varied sizes, boundaries, and error rejection', () {
      final payloads = <Uint8List>[
        Uint8List.fromList(ascii.encode('A')),
        Uint8List.fromList(List<int>.generate(20, (i) => (i * 19 + 7) & 0xFF)),
        Uint8List.fromList(List<int>.generate(21, (i) => (i * 23 + 11) & 0xFF)),
        Uint8List.fromList(List<int>.generate(65, (i) => (i * 37) & 0xFF)),
        Uint8List.fromList(<int>[0x96, 0xC5]), // matches pad pattern bytes
      ];

      for (int idx = 0; idx < payloads.length; idx++) {
        final p = payloads[idx];
        final encoded = tx.generateWaveform(p);
        final decoded = rx.decodeWaveform(
          encoded.waveform,
          expectedBytes: idx == payloads.length - 1 ? p.length : null,
        );
        expect(decoded.bytes, p);
      }

      // Reject incomplete symbol, zero energy, NaN, and out-of-band 400 Hz tone
      expect(
        () => rx.decodeWaveform(Float64List(3071)),
        throwsA(isA<OfdmReceiveException>()),
      );
      expect(
        () => rx.decodeWaveform(Float64List(3072)),
        throwsA(isA<OfdmReceiveException>()),
      );
      final tone400Hz = Float64List.fromList(
        List<double>.generate(
          3072,
          (n) => 0.3 * math.sin(2.0 * math.pi * 400.0 * n / 48000.0),
        ),
      );
      expect(
        () => rx.decodeWaveform(tone400Hz),
        throwsA(isA<OfdmReceiveException>()),
      );
    });

    test('coded packet recovery succeeds under ideal, AWGN, and within-CP multipath', () {
      final testCases = <(int, Uint8List)>[
        (0, Uint8List(0)),
        (2026, Uint8List.fromList(ascii.encode('ChirpDrop'))),
        (2027, Uint8List.fromList(ascii.encode('ChirpDropTest'))),
        (
          0x01020304,
          Uint8List.fromList(<int>[0x00, 0xFF, 0x96, 0xC5, 0xAA, 0x55, 0x10]),
        ),
      ];

      final rng = math.Random(2026);

      for (final (packetId, payload) in testCases) {
        final encoded = tx.encodeCodedPacket(payload, packetId: packetId);

        // 1. Ideal loopback (both with auto length discovery and explicit length)
        final idealAuto = rx.decodeCodedPacket(encoded.waveform);
        expect(idealAuto.packet.packetId, packetId);
        expect(idealAuto.packet.payload, payload);

        final idealExplicit = rx.decodeCodedPacket(
          encoded.waveform,
          expectedPayloadLength: payload.length,
        );
        expect(idealExplicit.packet.payload, payload);

        // 2. AWGN loopbacks at 25 dB and 15 dB SNR
        for (final snrDb in <double>[25.0, 15.0]) {
          final noisy = _addAwgn(encoded.waveform, snrDb, rng);
          final decAwgn = rx.decodeCodedPacket(noisy);
          expect(decAwgn.packet.packetId, packetId, reason: 'AWGN $snrDb dB');
          expect(decAwgn.packet.payload, payload, reason: 'AWGN $snrDb dB');
        }

        // 3. Mild & moderate within-CP multipath + 20 dB AWGN
        final mpMild = _applyMultipath(encoded.waveform, <(int, double)>[
          (120, 0.35),
        ]);
        final decMpMild = rx.decodeCodedPacket(mpMild);
        expect(decMpMild.packet.packetId, packetId);
        expect(decMpMild.packet.payload, payload);

        final mpCombined = _addAwgn(
          _applyMultipath(encoded.waveform, <(int, double)>[
            (96, 0.40),
            (280, 0.25),
          ]),
          20.0,
          rng,
        );
        final decCombined = rx.decodeCodedPacket(mpCombined);
        expect(decCombined.packet.packetId, packetId);
        expect(decCombined.packet.payload, payload);
      }
    });

    test('coded packet CRC rejects severe destructive channel corruption', () {
      final encoded = tx.encodeCodedPacket(
        ascii.encode('ChirpDrop'),
        packetId: 2026,
      );
      final rng = math.Random(99);
      final extremeNoise = _addAwgn(encoded.waveform, -10.0, rng);
      expect(
        () => rx.decodeCodedPacket(extremeNoise),
        throwsA(isA<OfdmReceiveException>()),
      );
    });
  });
}
