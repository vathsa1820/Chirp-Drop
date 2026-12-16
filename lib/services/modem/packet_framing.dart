import 'dart:typed_data';

/// Wire format magic bytes identifying ChirpDrop OFDM frames (`"CD"`).
const List<int> packetMagic = <int>[0x43, 0x44];

/// Current ChirpDrop binary packet protocol version.
const int protocolVersion = 1;

/// Default header flags byte (`0x00`).
const int defaultFlags = 0;

/// Fixed packet header size in bytes:
/// Magic (2) + Version (1) + Flags (1) + Packet ID (4) + Payload Length (4).
const int headerSize = 12;

/// Trailing IEEE 802.3 CRC-32 checksum size in bytes.
const int crcSize = 4;

/// Total framing overhead in bytes (`headerSize + crcSize`).
const int overheadSize = headerSize + crcSize;

/// Minimum valid packet byte length (empty payload).
const int minPacketSize = overheadSize;

/// Maximum unsigned 32-bit packet identifier.
const int maxPacketId = 0xFFFFFFFF;

/// Maximum allowed payload size (16 MiB).
const int maxPayloadBytes = 16 * 1024 * 1024;

final Uint32List _crc32Table = _buildCrc32Table();

Uint32List _buildCrc32Table() {
  final table = Uint32List(256);
  for (int i = 0; i < 256; i++) {
    int c = i;
    for (int bit = 0; bit < 8; bit++) {
      c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[i] = c & 0xFFFFFFFF;
  }
  return table;
}

/// Exception thrown when encoding, inspecting, or decoding an invalid packet.
class PacketFramingException implements Exception {
  const PacketFramingException(this.message);

  final String message;

  @override
  String toString() => 'PacketFramingException: $message';
}

/// Validated metadata parsed from a 12-byte ChirpDrop packet header.
class PacketHeader {
  const PacketHeader({
    required this.version,
    required this.flags,
    required this.packetId,
    required this.payloadLength,
    required this.totalLength,
  });

  final int version;
  final int flags;
  final int packetId;
  final int payloadLength;
  final int totalLength;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is PacketHeader &&
            other.version == version &&
            other.flags == flags &&
            other.packetId == packetId &&
            other.payloadLength == payloadLength &&
            other.totalLength == totalLength;
  }

  @override
  int get hashCode =>
      Object.hash(version, flags, packetId, payloadLength, totalLength);
}

/// Validated packet returned by [decodePacket].
class DecodedPacket {
  const DecodedPacket({
    required this.version,
    required this.flags,
    required this.packetId,
    required this.payload,
    required this.payloadLength,
    required this.totalLength,
    required this.crc32,
  });

  final int version;
  final int flags;
  final int packetId;
  final Uint8List payload;
  final int payloadLength;
  final int totalLength;
  final int crc32;
}

/// Computes the standard unsigned 32-bit IEEE 802.3 CRC-32 over [data].
int computeCrc32(List<int> data) {
  int crc = 0xFFFFFFFF;
  for (int i = 0; i < data.length; i++) {
    final byte = data[i];
    if (byte < 0 || byte > 0xFF) {
      throw ArgumentError.value(
        byte,
        'data[$i]',
        'Expected byte value in [0, 255].',
      );
    }
    crc = _crc32Table[(crc ^ byte) & 0xFF] ^ (crc >>> 8);
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// Encodes an arbitrary binary [payload] into a big-endian CRC-32 protected
/// ChirpDrop wire packet:
///
/// `Magic ("CD", 2B) | Version (1B) | Flags (1B) | PacketID (u32) | Length (u32) | Payload | CRC32 (u32)`
Uint8List encodePacket(
  List<int> payload, {
  int packetId = 0,
  int version = protocolVersion,
  int flags = defaultFlags,
}) {
  if (packetId < 0 || packetId > maxPacketId) {
    throw PacketFramingException(
      'packetId must be in [0, $maxPacketId], got $packetId.',
    );
  }
  if (version != protocolVersion) {
    throw PacketFramingException(
      'Unsupported protocol version $version; expected $protocolVersion.',
    );
  }
  if (flags != defaultFlags) {
    throw PacketFramingException(
      'Unsupported flags 0x${flags.toRadixString(16)}; expected 0x00.',
    );
  }

  final payloadLen = payload.length;
  if (payloadLen > maxPayloadBytes) {
    throw PacketFramingException(
      'Payload length ($payloadLen) exceeds maxPayloadBytes ($maxPayloadBytes).',
    );
  }

  final out = Uint8List(overheadSize + payloadLen);
  final view = ByteData.sublistView(out);

  out[0] = packetMagic[0];
  out[1] = packetMagic[1];
  out[2] = version;
  out[3] = flags;
  view.setUint32(4, packetId, Endian.big);
  view.setUint32(8, payloadLen, Endian.big);

  for (int i = 0; i < payloadLen; i++) {
    final b = payload[i];
    if (b < 0 || b > 0xFF) {
      throw ArgumentError.value(
        b,
        'payload[$i]',
        'Expected byte value in [0, 255].',
      );
    }
    out[headerSize + i] = b;
  }

  final bodyEnd = headerSize + payloadLen;
  final crc = computeCrc32(Uint8List.sublistView(out, 0, bodyEnd));
  view.setUint32(bodyEnd, crc, Endian.big);

  return out;
}

/// Parses and validates a 12-byte ChirpDrop packet header prefix.
PacketHeader inspectPacketHeader(List<int> prefix) {
  if (prefix.length < headerSize) {
    throw PacketFramingException(
      'Truncated packet header: got ${prefix.length} bytes, need at least $headerSize.',
    );
  }

  final raw = prefix is Uint8List ? prefix : Uint8List.fromList(prefix);
  if (raw[0] != packetMagic[0] || raw[1] != packetMagic[1]) {
    throw PacketFramingException(
      'Invalid packet magic [0x${raw[0].toRadixString(16)}, 0x${raw[1].toRadixString(16)}]; expected "CD".',
    );
  }

  final version = raw[2];
  if (version != protocolVersion) {
    throw PacketFramingException(
      'Unsupported protocol version $version; supported version is $protocolVersion.',
    );
  }

  final flags = raw[3];
  if (flags != defaultFlags) {
    throw PacketFramingException(
      'Malformed header flags 0x${flags.toRadixString(16).padLeft(2, '0')}; expected 0x00.',
    );
  }

  final view = ByteData.sublistView(raw, 0, headerSize);
  final packetId = view.getUint32(4, Endian.big);
  final payloadLen = view.getUint32(8, Endian.big);

  if (payloadLen > maxPayloadBytes) {
    throw PacketFramingException(
      'Declared payload length ($payloadLen) exceeds maxPayloadBytes ($maxPayloadBytes).',
    );
  }

  return PacketHeader(
    version: version,
    flags: flags,
    packetId: packetId,
    payloadLength: payloadLen,
    totalLength: headerSize + payloadLen + crcSize,
  );
}

/// Validates header, framing length, and IEEE CRC-32 of a received wire [packet].
DecodedPacket decodePacket(
  List<int> packet, {
  bool allowTrailing = false,
}) {
  if (packet.length < minPacketSize) {
    throw PacketFramingException(
      'Truncated packet: got ${packet.length} bytes, minimum valid packet is $minPacketSize bytes.',
    );
  }

  final raw = packet is Uint8List ? packet : Uint8List.fromList(packet);
  final header = inspectPacketHeader(raw);
  final totalLen = header.totalLength;

  if (raw.length < totalLen) {
    throw PacketFramingException(
      'Truncated packet payload/CRC: declared $totalLen bytes '
      '(payload=${header.payloadLength}), got ${raw.length} bytes.',
    );
  }
  if (!allowTrailing && raw.length != totalLen) {
    throw PacketFramingException(
      'Malformed packet length: expected $totalLen bytes, got ${raw.length} bytes '
      '(${raw.length - totalLen} unexpected trailing byte(s)).',
    );
  }

  final bodyEnd = headerSize + header.payloadLength;
  final actualCrc = computeCrc32(Uint8List.sublistView(raw, 0, bodyEnd));
  final expectedCrc = ByteData.sublistView(
    raw,
    bodyEnd,
    totalLen,
  ).getUint32(0, Endian.big);

  if (actualCrc != expectedCrc) {
    throw PacketFramingException(
      'CRC-32 mismatch for packet_id=${header.packetId}: '
      'computed 0x${actualCrc.toRadixString(16).padLeft(8, '0')}, '
      'expected 0x${expectedCrc.toRadixString(16).padLeft(8, '0')}.',
    );
  }

  final payloadCopy = Uint8List.fromList(
    Uint8List.sublistView(raw, headerSize, bodyEnd),
  );

  return DecodedPacket(
    version: header.version,
    flags: header.flags,
    packetId: header.packetId,
    payload: payloadCopy,
    payloadLength: header.payloadLength,
    totalLength: totalLen,
    crc32: actualCrc,
  );
}

/// Converts bytes into an MSB-first sequence of `0`/`1` bits (8 bits per byte),
/// matching `ofdm_transmitter.bytes_to_bits`.
Uint8List bytesToBits(List<int> data) {
  final out = Uint8List(data.length * 8);
  int outIdx = 0;
  for (int i = 0; i < data.length; i++) {
    final byte = data[i];
    if (byte < 0 || byte > 0xFF) {
      throw ArgumentError.value(
        byte,
        'data[$i]',
        'Expected byte value in [0, 255].',
      );
    }
    for (int shift = 7; shift >= 0; shift--) {
      out[outIdx++] = (byte >>> shift) & 1;
    }
  }
  return out;
}

/// Converts an MSB-first bit sequence (`0`/`1`) into bytes,
/// matching `ofdm_receiver.bits_to_bytes`.
Uint8List bitsToBytes(List<int> bits) {
  if (bits.length % 8 != 0) {
    throw ArgumentError.value(
      bits.length,
      'bits.length',
      'Bit length (${bits.length}) must be divisible by 8.',
    );
  }
  final out = Uint8List(bits.length ~/ 8);
  int outIdx = 0;
  for (int i = 0; i < bits.length; i += 8) {
    int byteVal = 0;
    for (int j = 0; j < 8; j++) {
      final b = bits[i + j];
      if (b != 0 && b != 1) {
        throw ArgumentError.value(
          b,
          'bits[${i + j}]',
          'Bit value must be 0 or 1.',
        );
      }
      byteVal = (byteVal << 1) | b;
    }
    out[outIdx++] = byteVal;
  }
  return out;
}
