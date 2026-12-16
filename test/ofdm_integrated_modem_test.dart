import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/modem.dart';
import 'package:flutter_test/flutter_test.dart';

double _nextGaussian(math.Random rng) {
  final u1 = math.max(rng.nextDouble(), 1e-12);
  final u2 = rng.nextDouble();
  return math.sqrt(-2.0 * math.log(u1)) * math.cos(2.0 * math.pi * u2);
}

Float64List _addAwgn(
  List<double> signal,
  double snrDb,
  math.Random rng, {
  required double referenceRms,
}) {
  final noiseStd = referenceRms / math.sqrt(math.pow(10.0, snrDb / 10.0));
  final out = Float64List(signal.length);
  for (int i = 0; i < signal.length; i++) {
    out[i] = signal[i] + _nextGaussian(rng) * noiseStd;
  }
  return out;
}

Float64List _applyMultipath(
  List<double> signal,
  List<(int delaySamples, double gain)> taps,
) {
  final out = Float64List(signal.length);
  for (final (delay, gain) in taps) {
    for (int i = delay; i < signal.length; i++) {
      out[i] += gain * signal[i - delay];
    }
  }
  return out;
}

Float64List _padWithSilence(
  List<double> signal, {
  int preSamples = 0,
  int postSamples = 0,
}) {
  final out = Float64List(preSamples + signal.length + postSamples);
  for (int i = 0; i < signal.length; i++) {
    out[preSamples + i] = signal[i];
  }
  return out;
}

/// Applies an engineered contiguous deep frequency-domain notch across subcarriers
/// inside `ACTIVE_BINS` to simulate severe frequency-selective fading.
Float64List _applyFrequencyNotch(
  List<double> signal, {
  required int notchStartBin,
  required int notchEndBin,
  required double notchGain,
}) {
  int nfft = 1;
  while (nfft < signal.length) {
    nfft <<= 1;
  }
  final fft = Radix2Fft.forSize(nfft);
  final re = Float64List(nfft);
  final im = Float64List(nfft);
  for (int i = 0; i < signal.length; i++) {
    re[i] = signal[i];
  }
  fft.transformInPlace(re, im, inverse: false);

  final binScale = nfft / OfdmConfig.fftSize;
  final lo = (notchStartBin * binScale).floor();
  final hi = (notchEndBin * binScale).ceil();
  for (int k = lo; k <= hi; k++) {
    re[k] *= notchGain;
    im[k] *= notchGain;
    final neg = (nfft - k) % nfft;
    re[neg] *= notchGain;
    im[neg] *= notchGain;
  }

  fft.transformInPlace(re, im, inverse: true);
  return Float64List.sublistView(re, 0, signal.length);
}

void main() {
  final modem = OfdmIntegratedModem();
  const cfo = OfdmCfoEstimator();

  group('Integrated OFDM Frame Loopback Across Packet Types & Lengths', () {
    test('round-trips empty, text, binary, and varied payload lengths cleanly', () {
      final cases = <(int, Uint8List, int)>[
        (0, Uint8List(0), 2), // 16B wire -> 268 coded bits -> 2 symbols
        (1, Uint8List.fromList(ascii.encode('Hi!')), 2), // 19B wire -> 316 bits -> 2 symbols
        (2, Uint8List.fromList(ascii.encode('Hi!!')), 3), // 20B wire -> 332 bits -> 3 symbols
        (2026, Uint8List.fromList(ascii.encode('ChirpDrop')), 3), // 25B wire -> 3 symbols
        (2027, Uint8List.fromList(ascii.encode('ChirpDropTest')), 3), // 29B wire -> 3 symbols
        (2028, Uint8List.fromList(utf8.encode('ChirpDrop 🚀 UTF-8')), 4),
        (
          0x12345678,
          Uint8List.fromList(<int>[0x00, 0xFF, 0x96, 0xC5, 0x01, 0xFE]),
          3,
        ),
        (99, Uint8List.fromList(List<int>.generate(120, (i) => (i * 29 + 7) & 0xFF)), 14),
      ];

      for (final (packetId, payload, expectedSyms) in cases) {
        final tx = modem.encodeFrame(payload, packetId: packetId);
        expect(tx.packetId, packetId);
        expect(tx.payloadBytes, payload.length);
        expect(tx.wireLength, overheadSize + payload.length);
        expect(tx.symbolCount, expectedSyms);
        expect(tx.preambleSamples, 8544);
        expect(tx.totalSamples, 8544 + expectedSyms * 3072);
        expect(tx.peak, lessThanOrEqualTo(0.5));

        final rxAuto = modem.decodeFrame(tx.waveform);
        expect(rxAuto.packetId, packetId, reason: 'payload len=${payload.length}');
        expect(rxAuto.payload, payload);
        expect(rxAuto.symbolCount, expectedSyms);
        expect(rxAuto.wireBytes, tx.wireBytes);
        expect(rxAuto.detectedChirpIndex, 0);
        expect(rxAuto.detectionConfidence, greaterThan(0.99));
        expect(rxAuto.rawHardBitErrorsEstimated, 0);

        final rxExplicit = modem.decodeFrame(
          tx.waveform,
          expectedPayloadLength: payload.length,
        );
        expect(rxExplicit.payload, payload);
      }
    });
  });

  group('Timing Offsets, CFO, AWGN, Multipath & Deep Fading Recovery', () {
    test('recovers packet under timing offsets including capture-style silence margins', () {
      final payload = ascii.encode('ChirpDrop');
      final tx = modem.encodeFrame(payload, packetId: 2026);

      for (final (pre, post) in <(int, int)>[
        (0, 0),
        (321, 500),
        (12000, 24000), // 0.25s pre + 0.50s post acoustic window
      ]) {
        final padded = _padWithSilence(
          tx.waveform,
          preSamples: pre,
          postSamples: post,
        );
        final rx = modem.decodeFrame(padded);
        expect(rx.packetId, 2026);
        expect(rx.payload, payload);
        expect((rx.detectedChirpIndex - pre).abs(), lessThanOrEqualTo(1));
      }
    });

    test('recovers packets under positive and negative CFO', () {
      final payload = ascii.encode('ChirpDropTest');
      final tx = modem.encodeFrame(payload, packetId: 2027);
      const offset = 1500;
      final padded = _padWithSilence(
        tx.waveform,
        preSamples: offset,
        postSamples: 1000,
      );

      for (final cfoHz in <double>[2.5, -3.5, 7.5, -8.0]) {
        final impaired = cfo.applyCfo(padded, cfoHz);
        final rx = modem.decodeFrame(impaired);
        expect(rx.packetId, 2027, reason: 'CFO $cfoHz Hz');
        expect(rx.payload, payload, reason: 'CFO $cfoHz Hz');
        expect((rx.cfoResult.estimatedCfoHz - cfoHz).abs(), lessThan(0.15));
        expect(rx.cfoResult.residualCfoHz.abs(), lessThan(0.05));
      }
    });

    test('recovers packets under AWGN and combined CFO + multipath + AWGN', () {
      final rng = math.Random(2026);
      final payload = Uint8List.fromList(<int>[
        0x43, 0x48, 0x00, 0xFF, 0x96, 0xC5, 0x12, 0x34, 0x56, 0x78,
      ]);
      final tx = modem.encodeFrame(payload, packetId: 777);
      const offset = 4000;
      final padded = _padWithSilence(
        tx.waveform,
        preSamples: offset,
        postSamples: 8000,
      );

      // AWGN at 20 dB and 12 dB SNR
      for (final snrDb in <double>[20.0, 12.0]) {
        final noisy = _addAwgn(padded, snrDb, rng, referenceRms: tx.rms);
        final rx = modem.decodeFrame(noisy);
        expect(rx.packetId, 777, reason: 'AWGN $snrDb dB');
        expect(rx.payload, payload, reason: 'AWGN $snrDb dB');
      }

      // Mild/moderate multipath + positive CFO + 15 dB AWGN
      final mpCfoAwgn = _addAwgn(
        cfo.applyCfo(
          _applyMultipath(padded, <(int, double)>[
            (0, 1.0),
            (180, 0.45),
            (420, 0.25),
          ]),
          3.25,
        ),
        15.0,
        rng,
        referenceRms: tx.rms,
      );
      final rxCombined = modem.decodeFrame(mpCfoAwgn);
      expect(rxCombined.packetId, 777);
      expect(rxCombined.payload, payload);

      // Multipath where delayed reflection is stronger than direct path
      final strongerEcho = _applyMultipath(padded, <(int, double)>[
        (0, 0.55),
        (260, 1.0),
      ]);
      final rxEcho = modem.decodeFrame(strongerEcho);
      expect(rxEcho.packetId, 777);
      expect(rxEcho.payload, payload);
      expect((rxEcho.detectedChirpIndex - offset).abs(), lessThanOrEqualTo(2));
    });

    test('recovers packet through deep frequency-selective fading and spectral notches', () {
      final rng = math.Random(42);
      final payload = ascii.encode('ChirpDrop');
      final tx = modem.encodeFrame(payload, packetId: 2026);
      final padded = _padWithSilence(
        tx.waveform,
        preSamples: 1000,
        postSamples: 1000,
      );

      // 1. Two-ray deep-null FIR channel: [(0, 1.0), (200, 0.92)] creates ~-27.6 dB periodic nulls
      final twoRay = _addAwgn(
        _applyMultipath(padded, <(int, double)>[(0, 1.0), (200, 0.92)]),
        18.0,
        rng,
        referenceRms: tx.rms,
      );
      final rxTwoRay = modem.decodeFrame(twoRay);
      expect(rxTwoRay.packetId, 2026);
      expect(rxTwoRay.payload, payload);
      expect(rxTwoRay.channelEstimate.dynamicRangeDb, greaterThan(15.0));

      // 2. Engineered contiguous 16-bin -40 dB spectral notch across active band + AWGN
      final notched = _addAwgn(
        _applyFrequencyNotch(
          padded,
          notchStartBin: 84,
          notchEndBin: 100,
          notchGain: 0.01, // -40 dB attenuation across contiguous bins
        ),
        18.0,
        rng,
        referenceRms: tx.rms,
      );
      final rxNotch = modem.decodeFrame(notched);
      expect(rxNotch.packetId, 2026);
      expect(rxNotch.payload, payload);
      expect(rxNotch.channelEstimate.dynamicRangeDb, greaterThan(20.0));
    });
  });

  group('Corruption & Truncation Rejection', () {
    test('rejects CRC/symbol corruption and malformed/truncated waveforms', () {
      final tx = modem.encodeFrame(ascii.encode('ChirpDrop'), packetId: 2026);

      // 1. Corrupt payload region only while leaving preamble intact
      final rng = math.Random(7);
      final corruptedPayload = Float64List.fromList(tx.waveform);
      for (int i = tx.preambleSamples; i < corruptedPayload.length; i++) {
        corruptedPayload[i] += 2.5 * _nextGaussian(rng);
      }
      expect(
        () => modem.decodeFrame(corruptedPayload),
        throwsA(isA<OfdmIntegratedException>()),
      );

      // 2. Truncated inside preamble
      expect(
        () => modem.decodeFrame(tx.waveform.sublist(0, 7000)),
        throwsA(isA<OfdmIntegratedException>()),
      );

      // 3. Truncated with < 2 payload symbols
      expect(
        () => modem.decodeFrame(
          tx.waveform.sublist(0, tx.preambleSamples + OfdmConfig.symbolSamples),
        ),
        throwsA(isA<OfdmIntegratedException>()),
      );

      // 4. Truncated mid-way through final OFDM symbol (symbol 3 of 3)
      expect(
        () => modem.decodeFrame(
          tx.waveform.sublist(0, tx.totalSamples - 1200),
        ),
        throwsA(isA<OfdmIntegratedException>()),
      );

      // 5. Truncated removing full 3rd symbol of a 3-symbol packet (fails CRC)
      expect(
        () => modem.decodeFrame(
          tx.waveform.sublist(0, tx.preambleSamples + 2 * OfdmConfig.symbolSamples),
        ),
        throwsA(isA<OfdmIntegratedException>()),
      );
    });
  });

  group('Pilot-Blended Channel Fallback (0.75 * H_ltf + 0.25 * H_pilot_linear)', () {
    Float64List loadMonoPcm16Wav(String path) {
      final bytes = File(path).readAsBytesSync();
      final pcmBytes = ByteData.sublistView(bytes, 44);
      final count = (bytes.length - 44) ~/ 2;
      final out = Float64List(count);
      for (int i = 0; i < count; i++) {
        out[i] = pcmBytes.getInt16(i * 2, Endian.little) / 32768.0;
      }
      return out;
    }

    test('blendLtfAndPilotChannel computes exact 0.75/0.25 piecewise-linear blend', () {
      // Constant LTF gain (2.0 + 1.0j) across all 80 data bins
      final hLtf = List<Complex>.filled(
        OfdmConfig.numDataCarriers,
        const Complex(2.0, 1.0),
      );
      // Pilots ramp linearly with bin index: p[i] = Complex(i * 1.0, -i * 0.5)
      final hPilots = List<Complex>.generate(
        OfdmConfig.numPilotCarriers,
        (i) => Complex(i.toDouble(), -0.5 * i),
      );

      final blended = modem.blendLtfAndPilotChannel(hLtf, hPilots);
      expect(blended.length, OfdmConfig.numDataCarriers);

      // Bin 53 is index 0 in dataBins, 1/6 of the way from pilot[0]=52 to pilot[1]=58.
      // Interpolated pilot = (1/6, -0.5/6); 0.75*(2, 1) + 0.25*(1/6, -0.5/6)
      expect(blended[0].real, closeTo(0.75 * 2.0 + 0.25 * (1.0 / 6.0), 1e-12));
      expect(blended[0].imag, closeTo(0.75 * 1.0 + 0.25 * (-0.5 / 6.0), 1e-12));

      // Tail bins 143..147 (last 5 entries) are beyond last pilot bin 142 and clamp to pilot[15].
      const lastPilot = Complex(15.0, -7.5);
      for (int k = blended.length - 5; k < blended.length; k++) {
        expect(blended[k].real, closeTo(0.75 * 2.0 + 0.25 * lastPilot.real, 1e-12));
        expect(blended[k].imag, closeTo(0.75 * 1.0 + 0.25 * lastPilot.imag, 1e-12));
      }

      // Rejects invalid dimensions and out-of-range weights
      expect(
        () => modem.blendLtfAndPilotChannel(hLtf.sublist(0, 79), hPilots),
        throwsA(isA<OfdmIntegratedException>()),
      );
      expect(
        () => modem.blendLtfAndPilotChannel(hLtf, hPilots, pilotWeight: 1.5),
        throwsA(isA<OfdmIntegratedException>()),
      );
    });

    test('keeps LTF as primary path on static channels and rescues synthetic LTF-to-payload drift', () {
      final payload = utf8.encode('ChirpDrop 2.0');
      final tx = modem.encodeFrame(payload, packetId: 2030);

      // Primary path succeeds without triggering fallback on static channels
      final cleanRx = modem.decodeFrame(tx.waveform);
      expect(cleanRx.usedPilotChannelFallback, isFalse);
      expect(cleanRx.payload, payload);

      // Synthesize severe intra-burst channel change strictly between preamble and payload
      // (preamble untouched; payload undergoes extra 180-deg phase flip on upper half via
      // localized high delay reflection (delay=48, gain=1.6) so LTF estimate misaligns).
      final drifted = Float64List.fromList(tx.waveform);
      final payOrig = tx.waveform.sublist(tx.preambleSamples);
      final payImpaired = _applyMultipath(payOrig, <(int, double)>[
        (0, 0.35),
        (24, 1.5),
        (160, -0.45),
      ]);
      for (int i = 0; i < payImpaired.length; i++) {
        drifted[tx.preambleSamples + i] = payImpaired[i];
      }

      // Primary path alone fails CRC cleanly
      expect(
        () => modem.decodeFrame(
          drifted,
          expectedPayloadLength: payload.length,
          enablePilotChannelFallback: false,
        ),
        throwsA(isA<OfdmIntegratedException>()),
      );

      // Integrated decodeFrame retries with 0.75 * H_ltf + 0.25 * H_pilot_linear and recovers
      final rescued = modem.decodeFrame(
        drifted,
        expectedPayloadLength: payload.length,
      );
      expect(rescued.usedPilotChannelFallback, isTrue);
      expect(rescued.packetId, 2030);
      expect(rescued.payload, payload);
    });

    test('recovers physical BASELINE recording via fallback and preserves LAB29 primary path', () {
      const baselinePath = 'physical_ofdm_2030_baseline_recording.wav';
      if (File(baselinePath).existsSync()) {
        final rxBaseline = loadMonoPcm16Wav(baselinePath);

        // Confirm primary LTF-only path still rejects BASELINE with CRC mismatch
        expect(
          () => modem.decodeFrame(
            rxBaseline,
            expectedPayloadLength: 13,
            enablePilotChannelFallback: false,
          ),
          throwsA(isA<OfdmIntegratedException>()),
        );

        // Fallback recovers exact payload, packet ID, and CRC-32
        final recovered = modem.decodeFrame(
          rxBaseline,
          expectedPayloadLength: 13,
        );
        expect(recovered.usedPilotChannelFallback, isTrue);
        expect(recovered.packetId, 2030);
        expect(utf8.decode(recovered.payload), 'ChirpDrop 2.0');
        expect(recovered.crc32, 0x65234418);
      }

      const lab29Path = 'test/fixtures/physical_fec_packet_recording_29.wav';
      if (File(lab29Path).existsSync()) {
        final rxLab29 = loadMonoPcm16Wav(lab29Path);
        final res29 = modem.decodeFrame(
          rxLab29,
          expectedPayloadLength: 13,
          referenceAmplitude: 0.25,
        );
        expect(res29.usedPilotChannelFallback, isFalse);
        expect(res29.packetId, 2027);
        expect(utf8.decode(res29.payload), 'ChirpDropTest');
      }
    });
  });

  group('Blind Length Detection & Reverberant Tail Resilience', () {
    Float64List loadMonoPcm16Wav(String path) {
      final bytes = File(path).readAsBytesSync();
      final pcmBytes = ByteData.sublistView(bytes, 44);
      final count = (bytes.length - 44) ~/ 2;
      final out = Float64List(count);
      for (int i = 0; i < count; i++) {
        out[i] = pcmBytes.getInt16(i * 2, Endian.little) / 32768.0;
      }
      return out;
    }

    test('blindly decodes valid variable-length frames without expectedPayloadLength', () {
      for (final len in <int>[0, 13, 41, 67]) {
        final payload = Uint8List.fromList(
          List<int>.generate(len, (i) => (i * 37 + 11) & 0xFF),
        );
        final tx = modem.encodeFrame(payload, packetId: 500 + len);
        final padded = _padWithSilence(tx.waveform, preSamples: 2000, postSamples: 4000);

        final decoded = modem.decodeFrame(padded);
        expect(decoded.packetId, 500 + len);
        expect(decoded.payload, payload);
        expect(decoded.symbolCount, tx.symbolCount);
      }
    });

    test('recovers blind frame despite synthetic reverberant trailing symbol (>5% active energy)', () {
      final payload = Uint8List.fromList(List<int>.generate(67, (i) => (i * 73 + 5) & 0xFF));
      final tx = modem.encodeFrame(payload, packetId: 2040);
      expect(tx.symbolCount, 9);

      // Append a synthetic ~9% energy (0.30x amplitude) in-band reverberation copy of
      // the final OFDM symbol immediately after the frame, followed by silence.
      const pre = 1500;
      const post = 6000;
      final tailStart = pre + tx.waveform.length;
      final withReverbTail = Float64List(
        pre + tx.waveform.length + OfdmConfig.symbolSamples + post,
      );
      for (int i = 0; i < tx.waveform.length; i++) {
        withReverbTail[pre + i] = tx.waveform[i];
      }
      final lastSymStart = tx.waveform.length - OfdmConfig.symbolSamples;
      for (int i = 0; i < OfdmConfig.symbolSamples; i++) {
        withReverbTail[tailStart + i] = 0.30 * tx.waveform[lastSymStart + i];
      }

      // Must pass blind decoding by recovering the true 9-symbol packet (trimming the reverb symbol).
      final decoded = modem.decodeFrame(withReverbTail);
      expect(decoded.packetId, 2040);
      expect(decoded.payload, payload);
      expect(decoded.symbolCount, 9);
      expect(decoded.wireBytes, tx.wireBytes);
    });

    test('still rejects corrupted packets even with low-energy trailing symbol and preserves known-length decoding', () {
      final payload = Uint8List.fromList(utf8.encode('ChirpDrop 2.0'));
      final tx = modem.encodeFrame(payload, packetId: 888);

      // Preserve known-length decoding explicitly.
      final explicitOk = modem.decodeFrame(
        _padWithSilence(tx.waveform, preSamples: 400, postSamples: 3000),
        expectedPayloadLength: payload.length,
      );
      expect(explicitOk.payload, payload);
      expect(explicitOk.packetId, 888);

      // Build corrupted frame with a 0.30x trailing reverberant symbol -> must still fail CRC and throw.
      final corrupted = Float64List(
        tx.waveform.length + OfdmConfig.symbolSamples + 3000,
      );
      for (int i = 0; i < tx.waveform.length; i++) {
        corrupted[i] = tx.waveform[i];
      }
      // Wipe symbol 1 so neither 3 nor 4 symbols can pass CRC.
      final sym1Start = tx.preambleSamples + OfdmConfig.symbolSamples;
      for (int i = sym1Start; i < sym1Start + OfdmConfig.symbolSamples; i++) {
        corrupted[i] = 0.0;
      }
      final lastSymStart = tx.waveform.length - OfdmConfig.symbolSamples;
      for (int i = 0; i < OfdmConfig.symbolSamples; i++) {
        corrupted[tx.waveform.length + i] = 0.30 * tx.waveform[lastSymStart + i];
      }

      expect(
        () => modem.decodeFrame(corrupted),
        throwsA(isA<OfdmIntegratedException>()),
      );
      // Known-length decoding on partial/insufficient length also remains strict.
      expect(
        () => modem.decodeFrame(corrupted, expectedPayloadLength: payload.length),
        throwsA(isA<OfdmIntegratedException>()),
      );
    });

    test('blindly decodes physical 32-byte META and CHUNK frames from preserved recording', () {
      const wavPath = 'physical_file_transfer_32b_recording.wav';
      if (!File(wavPath).existsSync()) return;

      final rx = loadMonoPcm16Wav(wavPath);
      final hits = const OfdmSynchronizer().detectChirps(rx, minSeparation: 20000);
      expect(hits.length, greaterThanOrEqualTo(2));

      final slice0 = Float64List.sublistView(
        rx,
        math.max(0, hits[0].sampleIndex - 512),
        math.max(0, hits[1].sampleIndex - 512),
      );
      final slice1 = Float64List.sublistView(
        rx,
        math.max(0, hits[1].sampleIndex - 512),
      );

      // Blindly decode both frames without supplying expectedPayloadLength!
      final metaDecoded = modem.decodeFrame(slice0);
      expect(metaDecoded.packetId, 2040);
      expect(metaDecoded.payload.length, 67);
      expect(metaDecoded.symbolCount, 9);

      final chunkDecoded = modem.decodeFrame(slice1);
      expect(chunkDecoded.packetId, 1);
      expect(chunkDecoded.payload.length, 41);
      expect(chunkDecoded.symbolCount, 6);
    });
  });
}
