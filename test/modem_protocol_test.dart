import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:chirpdrop/services/modem/modem.dart';
import 'package:flutter_test/flutter_test.dart';

int _bitwiseIeeeCrc32(List<int> data) {
  int crc = 0xFFFFFFFF;
  for (final byte in data) {
    crc ^= byte;
    for (int i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? ((crc >>> 1) ^ 0xEDB88320) : (crc >>> 1);
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

Uint8List _hexToBytes(String hex) {
  assert(hex.length.isEven);
  final out = Uint8List(hex.length ~/ 2);
  for (int i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _bytesToHex(Uint8List bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

String _bitsToBitString(List<int> bits) {
  final sb = StringBuffer();
  for (final b in bits) {
    sb.write(b);
  }
  return sb.toString();
}

void main() {
  group('Packet Framing & IEEE CRC-32', () {
    test('IEEE 802.3 CRC-32 matches check vector and bitwise reference', () {
      expect(computeCrc32(ascii.encode('123456789')), 0xCBF43926);
      expect(computeCrc32(<int>[]), _bitwiseIeeeCrc32(<int>[]));

      final samples = <Uint8List>[
        Uint8List.fromList(<int>[0x00]),
        Uint8List.fromList(<int>[0xFF, 0x96, 0xC5]),
        Uint8List.fromList(utf8.encode('ChirpDrop 2.0 packet framing')),
      ];
      for (final s in samples) {
        expect(computeCrc32(s), _bitwiseIeeeCrc32(s));
      }
    });

    test('round-trips empty, text, binary, all-zero, and all-one payloads', () {
      final vectors = <(int, Uint8List)>[
        (0, Uint8List(0)),
        (1, Uint8List(8)),
        (2, Uint8List.fromList(List<int>.filled(8, 0xFF))),
        (2026, Uint8List.fromList(ascii.encode('ChirpDrop'))),
        (2027, Uint8List.fromList(utf8.encode('ChirpDrop 🚀 UTF-8'))),
        (
          0x12345678,
          Uint8List.fromList(<int>[0x00, 0xFF, 0x96, 0xC5, 0x01, 0xFE]),
        ),
        (
          maxPacketId,
          Uint8List.fromList(List<int>.generate(256, (i) => i)),
        ),
      ];

      for (final (packetId, payload) in vectors) {
        final wire = encodePacket(payload, packetId: packetId);
        expect(wire.length, overheadSize + payload.length);
        expect(wire.sublist(0, 2), packetMagic);
        expect(wire[2], protocolVersion);
        expect(wire[3], defaultFlags);

        final header = inspectPacketHeader(wire.sublist(0, headerSize));
        expect(header.version, protocolVersion);
        expect(header.flags, defaultFlags);
        expect(header.packetId, packetId);
        expect(header.payloadLength, payload.length);
        expect(header.totalLength, wire.length);

        final decoded = decodePacket(wire);
        expect(decoded.version, protocolVersion);
        expect(decoded.flags, defaultFlags);
        expect(decoded.packetId, packetId);
        expect(decoded.payload, payload);
        expect(decoded.payloadLength, payload.length);
        expect(decoded.totalLength, wire.length);
        expect(
          decoded.crc32,
          _bitwiseIeeeCrc32(wire.sublist(0, wire.length - crcSize)),
        );
      }
    });

    test('detects single-bit CRC corruption at every byte position', () {
      final wire = encodePacket(
        <int>[0x41, 0x00, 0xFF, 0x96, 0xC5, 0x7A],
        packetId: 42,
      );
      for (int i = 0; i < wire.length; i++) {
        final corrupted = Uint8List.fromList(wire);
        corrupted[i] ^= 0x01;
        expect(
          () => decodePacket(corrupted),
          throwsA(isA<PacketFramingException>()),
          reason: 'Bit flip at byte $i must be rejected',
        );
      }
    });

    test('rejects truncated, malformed, unsupported, and >16 MiB packets', () {
      final wire = encodePacket(ascii.encode('Hello'), packetId: 99);

      for (final cut in <int>[0, 1, 5, headerSize, wire.length - crcSize, wire.length - 1]) {
        expect(
          () => decodePacket(wire.sublist(0, cut)),
          throwsA(isA<PacketFramingException>()),
        );
      }

      // Bad magic
      final badMagic = Uint8List.fromList(wire)..[0] = 0x58;
      expect(
        () => inspectPacketHeader(badMagic),
        throwsA(isA<PacketFramingException>()),
      );

      // Unsupported version
      final badVersion = Uint8List.fromList(wire)..[2] = 2;
      expect(
        () => inspectPacketHeader(badVersion),
        throwsA(isA<PacketFramingException>()),
      );

      // Unsupported flags
      final badFlags = Uint8List.fromList(wire)..[3] = 1;
      expect(
        () => inspectPacketHeader(badFlags),
        throwsA(isA<PacketFramingException>()),
      );

      // Trailing bytes rejected by default, permitted with allowTrailing=true
      final withTrailing = Uint8List.fromList(<int>[...wire, 0x96, 0xC5]);
      expect(
        () => decodePacket(withTrailing),
        throwsA(isA<PacketFramingException>()),
      );
      final trimmed = decodePacket(withTrailing, allowTrailing: true);
      expect(trimmed.payload, ascii.encode('Hello'));
      expect(trimmed.totalLength, wire.length);

      // Header declaring > 16 MiB payload rejected; exact 16 MiB header accepted
      final overLimitHeader = Uint8List(headerSize);
      overLimitHeader[0] = 0x43;
      overLimitHeader[1] = 0x44;
      overLimitHeader[2] = protocolVersion;
      ByteData.sublistView(overLimitHeader).setUint32(
        8,
        maxPayloadBytes + 1,
        Endian.big,
      );
      expect(
        () => inspectPacketHeader(overLimitHeader),
        throwsA(isA<PacketFramingException>()),
      );

      final exactLimitHeader = Uint8List.fromList(overLimitHeader);
      ByteData.sublistView(exactLimitHeader).setUint32(
        8,
        maxPayloadBytes,
        Endian.big,
      );
      expect(
        inspectPacketHeader(exactLimitHeader).payloadLength,
        maxPayloadBytes,
      );

      expect(
        () => encodePacket(Uint8List(maxPayloadBytes + 1)),
        throwsA(isA<PacketFramingException>()),
      );
      expect(
        () => encodePacket(<int>[], packetId: -1),
        throwsA(isA<PacketFramingException>()),
      );
      expect(
        () => encodePacket(<int>[], packetId: maxPacketId + 1),
        throwsA(isA<PacketFramingException>()),
      );
    });
  });

  group('Convolutional FEC (K=7, Rate-1/2, G0=0o133, G1=0o171)', () {
    final codec = ConvolutionalFecCodec.instance;

    test('encodes and decodes empty, all-zero, all-one, and binary patterns', () {
      final patterns = <Uint8List>[
        Uint8List(0),
        Uint8List.fromList(List<int>.filled(64, 0)),
        Uint8List.fromList(List<int>.filled(64, 1)),
        Uint8List.fromList(List<int>.generate(97, (i) => (i * 7 + 3) & 1)),
      ];

      for (final bits in patterns) {
        final coded = codec.encodeBits(bits);
        expect(coded.length, 2 * (bits.length + 6));
        final decoded = codec.decodeHardBits(coded, bits.length);
        expect(decoded, bits);
      }
    });

    test('soft-decision Viterbi corrects channel errors and rejects invalid input', () {
      final infoBits = Uint8List.fromList(
        List<int>.generate(128, (i) => ((i * 11 + 5) >> 1) & 1),
      );
      final coded = codec.encodeBits(infoBits);

      // Construct bipolar soft metrics (+ => 0, - => 1) and invert several
      // dispersed bit confidence signs + attenuate uncertain positions.
      final soft = Float64List(coded.length);
      for (int i = 0; i < coded.length; i++) {
        soft[i] = coded[i] == 0 ? 1.0 : -1.0;
      }
      for (final errIdx in <int>[6, 41, 95, 148, 211]) {
        soft[errIdx] = -0.35 * soft[errIdx];
      }

      final recovered = codec.decodeSoft(soft, infoBits.length);
      expect(recovered, infoBits);

      // Weak faded subcarriers weighted near zero with opposing sign errors still decode cleanly
      final noisy = Float64List.fromList(soft);
      noisy[20] = -0.05 * (coded[20] == 0 ? 1.0 : -1.0);
      noisy[21] = -0.05 * (coded[21] == 0 ? 1.0 : -1.0);
      expect(codec.decodeSoft(noisy, infoBits.length), infoBits);

      expect(
        () => codec.decodeSoft(Float64List(coded.length - 1), infoBits.length),
        throwsArgumentError,
      );
      final nanSoft = Float64List.fromList(soft)..[3] = double.nan;
      expect(
        () => codec.decodeSoft(nanSoft, infoBits.length),
        throwsArgumentError,
      );
    });
  });

  group('Frequency Interleaver (Stride 29, Bijection & Inverse)', () {
    test('satisfies bijection, exact inverse, and carrier separation for 1..4 symbols', () {
      for (final nsym in <int>[1, 2, 3, 4]) {
        final interleaver = FrequencyInterleaver(numSymbols: nsym);
        final perm = interleaver.permutation;
        final inv = interleaver.inversePermutation;
        final total = interleaver.totalBits;

        expect(total, 160 * nsym);
        expect(perm.length, total);

        final seen = List<int>.filled(total, 0);
        for (int i = 0; i < total; i++) {
          final dst = perm[i];
          expect(dst, inInclusiveRange(0, total - 1));
          seen[dst]++;
          expect(inv[dst], i);
        }
        expect(seen.every((count) => count == 1), isTrue);

        // Hard-bit round-trip
        final bits = Uint8List.fromList(
          List<int>.generate(total, (i) => (i * 13 + 5) & 1),
        );
        final interleaved = interleaver.interleaveBits(bits);
        expect(interleaver.deinterleaveBits(interleaved), bits);

        // Soft LLR inverse mapping check matching unique real values
        final uniqueSoft = Float64List.fromList(
          List<double>.generate(total, (i) => i * 0.125 - 3.5),
        );
        final scattered = interleaver.interleaveSoft(uniqueSoft);
        final gathered = interleaver.deinterleaveSoft(scattered);
        for (int i = 0; i < total; i++) {
          expect(gathered[i], uniqueSoft[i]);
        }

        // Consecutive coded bits never share the same data frequency carrier
        final carriers = List<int>.generate(
          total,
          (i) => (perm[i] % interleaver.bitsPerSymbol) ~/ 2,
        );
        for (int i = 1; i < carriers.length; i++) {
          expect(carriers[i], isNot(carriers[i - 1]));
        }
        for (int start = 0; start <= total - 16; start++) {
          expect(carriers.sublist(start, start + 16).toSet().length, 16);
        }
      }
    });

    test('rejects invalid carrier counts, symbol counts, and non-coprime strides', () {
      expect(
        () => FrequencyInterleaver(numSymbols: 0),
        throwsArgumentError,
      );
      expect(
        () => FrequencyInterleaver(numCarriers: 80, numSymbols: 2, carrierStride: 10),
        throwsArgumentError,
      );
    });
  });

  group('OFDM Laboratory Golden Reference Vectors', () {
    test('wire packets and CRC-32 match Python ofdm_framing.py exactly', () {
      final referencePackets = <(String, int, Uint8List, String, int)>[
        (
          'empty',
          0,
          Uint8List(0),
          '434401000000000000000000b57ba23c',
          3044778556,
        ),
        (
          'chirpdrop',
          2026,
          Uint8List.fromList(ascii.encode('ChirpDrop')),
          '43440100000007ea00000009436869727044726f706ce5ebf1',
          1827007473,
        ),
        (
          'chirpdroptest',
          2027,
          Uint8List.fromList(ascii.encode('ChirpDropTest')),
          '43440100000007eb0000000d436869727044726f705465737472d38c91',
          1926466705,
        ),
        (
          'binary_edge',
          0x12345678,
          _hexToBytes('00ff96c501fe'),
          '43440100123456780000000600ff96c501fe856874f8',
          2238215416,
        ),
        (
          'all_zero_8',
          1,
          Uint8List(8),
          '4344010000000001000000080000000000000000b8f85ae7',
          3103283943,
        ),
        (
          'all_one_8',
          2,
          Uint8List.fromList(List<int>.filled(8, 0xFF)),
          '434401000000000200000008ffffffffffffffff4154365c',
          1096037980,
        ),
      ];

      for (final (name, pid, payload, expectedWireHex, expectedCrc)
          in referencePackets) {
        final wire = encodePacket(payload, packetId: pid);
        expect(_bytesToHex(wire), expectedWireHex, reason: name);
        expect(
          computeCrc32(wire.sublist(0, wire.length - crcSize)),
          expectedCrc,
          reason: name,
        );
        final decoded = decodePacket(wire);
        expect(decoded.payload, payload, reason: name);
        expect(decoded.packetId, pid, reason: name);
        expect(decoded.crc32, expectedCrc, reason: name);
      }
    });

    test('convolutional FEC and stride-29 interleaver match OFDM lab vectors', () {
      final codec = ConvolutionalFecCodec.instance;

      final wireEmpty = encodePacket(Uint8List(0), packetId: 0);
      final codedEmpty = _bitsToBitString(codec.encodeBytes(wireEmpty));
      expect(codedEmpty.length, 268);
      expect(codedEmpty.substring(0, 32), '00111000111110101000101001111111');
      expect(
        codedEmpty.substring(codedEmpty.length - 32),
        '11111111000010101001100110110000',
      );

      final wireCd = encodePacket(ascii.encode('ChirpDrop'), packetId: 2026);
      final codedCd = codec.encodeBytes(wireCd);
      const expectedCodedCd =
          '0011100011111010100010100111111111110111000000111000111101110000'
          '0000000000000000000000000000000000000000001101011001000001001011'
          '0010000111000000000000000000000000000000000000000000000011100000'
          '0110101110001010100001001001100100101010001010101010011000111011'
          '1011100010000101100010001100111111000010010010111011101111011100'
          '0110110011110101100001100001000100111110001011010110110110001000'
          '0111100000101010001111110111';
      expect(codedCd.length, 412);
      expect(_bitsToBitString(codedCd), expectedCodedCd);

      final wireCdTest = encodePacket(
        ascii.encode('ChirpDropTest'),
        packetId: 2027,
      );
      final codedCdTest = _bitsToBitString(codec.encodeBytes(wireCdTest));
      expect(codedCdTest.length, 476);
      expect(
        codedCdTest.substring(0, 32),
        '00111000111110101000101001111111',
      );
      expect(
        codedCdTest.substring(codedCdTest.length - 32),
        '01111100101101010000111111110111',
      );

      // Permutation head/tail reference vectors for 1, 2, 3 symbols
      final p1 = FrequencyInterleaver(numSymbols: 1).permutation;
      expect(p1.sublist(0, 20), <int>[
        0, 58, 116, 14, 72, 130, 28, 86, 144, 42,
        100, 158, 56, 114, 12, 70, 128, 26, 84, 142,
      ]);
      expect(p1.sublist(p1.length - 20), <int>[
        121, 19, 77, 135, 33, 91, 149, 47, 105, 3,
        61, 119, 17, 75, 133, 31, 89, 147, 45, 103,
      ]);

      final p2 = FrequencyInterleaver(numSymbols: 2).permutation;
      expect(p2.sublist(0, 20), <int>[
        0, 218, 116, 174, 72, 290, 28, 246, 144, 202,
        100, 318, 56, 274, 12, 230, 128, 186, 84, 302,
      ]);

      final il3 = FrequencyInterleaver(numSymbols: 3);
      final p3 = il3.permutation;
      expect(p3.sublist(0, 20), <int>[
        0, 218, 436, 14, 232, 450, 28, 246, 464, 42,
        260, 478, 56, 274, 332, 70, 288, 346, 84, 302,
      ]);
      expect(p3.sublist(p3.length - 20), <int>[
        441, 19, 237, 455, 33, 251, 469, 47, 265, 323,
        61, 279, 337, 75, 293, 351, 89, 307, 365, 103,
      ]);

      const expectedInterleavedCd =
          '0100001101100010010011100000010100010000001000001101100011001000'
          '1100100101000000101001011001110010000100011110110100010001000110'
          '0001010100101000010001001110000100001000011000000000000010000000'
          '0110011100010101100110000000011000101001100100000100000001000000'
          '0001110010101100000001000101101111011000100000010000011010001001'
          '0000001110001101000000100000010000100011110110010000010000010010'
          '1001100001000100001100000100000011000100010010101001110110011000'
          '01010010010100001001101101100111';
      final interleavedCd = il3.interleaveBits(codedCd);
      expect(_bitsToBitString(interleavedCd), expectedInterleavedCd);

      // End-to-end CSI-weighted soft decode across a simulated 20-carrier spectral notch
      final nsym = FrequencyInterleaver.symbolsRequiredForBits(codedCd.length);
      expect(nsym, 3);
      final rxSoft = Float64List(il3.totalBits);
      final rng = math.Random(2026);
      for (int i = 0; i < il3.totalBits; i++) {
        final carrier = (i % il3.bitsPerSymbol) ~/ 2;
        final isNotched = carrier >= 24 && carrier < 44;
        final gain = isNotched ? 0.005 : 1.0;
        final sign = interleavedCd[i] == 0 ? 1.0 : -1.0;
        final noise = (rng.nextDouble() - 0.5) * 0.2;
        // Weight CSI reliability (|H|^2 * sign * |y|)
        rxSoft[i] = gain * (gain * sign + noise);
      }

      final deinterleaved = il3.deinterleaveSoft(rxSoft);
      final recoveredWire = codec.decodeSoftToBytes(deinterleaved, wireCd.length);
      expect(recoveredWire, wireCd);

      final recoveredPkt = decodePacket(recoveredWire);
      expect(recoveredPkt.packetId, 2026);
      expect(recoveredPkt.payload, ascii.encode('ChirpDrop'));
    });

    test('matches all_zero_8 and all_one_8 coded tails from OFDM lab', () {
      final codec = ConvolutionalFecCodec.instance;

      final wireZero = encodePacket(Uint8List(8), packetId: 1);
      final codedZero = _bitsToBitString(codec.encodeBytes(wireZero));
      expect(codedZero.length, 396);
      expect(
        codedZero.substring(codedZero.length - 32),
        '01010100010011100011100001011011',
      );

      final wireOne = encodePacket(
        Uint8List.fromList(List<int>.filled(8, 0xFF)),
        packetId: 2,
      );
      final codedOne = _bitsToBitString(codec.encodeBytes(wireOne));
      expect(codedOne.length, 396);
      expect(
        codedOne.substring(codedOne.length - 32),
        '01000100000101100011010110110000',
      );
    });
  });
}
