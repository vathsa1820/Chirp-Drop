import 'dart:convert';
import 'dart:typed_data';

import 'chirp_crypto.dart';

/// Inner payload types authenticated inside a ChirpDrop Protocol v2 AEAD envelope.
enum EncryptedContextType {
  fileMeta(0x01, 'file_data'),
  fileChunk(0x02, 'file_data'),
  fileAck(0x03, 'file_ack'),
  pairing(0x04, 'pairing'),
  ofdmText(0x05, 'ofdm_text'),
  capabilities(0x06, 'capabilities');

  const EncryptedContextType(this.wireId, this.kdfDomain);

  final int wireId;
  final String kdfDomain;

  static EncryptedContextType fromWireId(int id) {
    for (final t in EncryptedContextType.values) {
      if (t.wireId == id) return t;
    }
    throw UnsupportedSecurityProtocolException(
      'Unknown encrypted envelope context type 0x${id.toRadixString(16).padLeft(2, '0')}.',
    );
  }
}

/// Unencrypted, AAD-authenticated header parsed from a Protocol v2 envelope.
class EncryptedEnvelopeHeader {
  const EncryptedEnvelopeHeader({
    required this.version,
    required this.cipherSuite,
    required this.contextType,
    required this.pairId,
    required this.keyEpoch,
    required this.sessionSalt,
    required this.senderDirection,
    required this.frameCounter,
  });

  final int version;
  final ChirpCipherSuite cipherSuite;
  final EncryptedContextType contextType;
  final int pairId;
  final int keyEpoch;
  final Uint8List sessionSalt;
  final int senderDirection;
  final int frameCounter;
}

/// Binary AEAD envelope codec for ChirpDrop 2.0 Protocol Version 2.
///
/// Envelope layout (carried inside outer `CD v1` framing):
/// `[0] 0xE2` magic | `[1] 0x02` version | `[2] cipherId` | `[3] contextType` |
/// `[4..7] pairId (u32 BE)` | `[8..11] keyEpoch (u32 BE)` |
/// `[12..27] sessionSalt (16 B)` | `[28] senderDir (1 B)` |
/// `[29..34] frameCounter (u48 BE)` | `[35..] ciphertext` | `[last 16] AEAD tag`
abstract final class EncryptedPacketCodec {
  static const int envelopeMagic = 0xE2;
  static const int wireProtocolVersion = 2;
  static const int sessionSaltLength = 16;
  static const int envelopeHeaderSize = 35;
  static const int totalOverheadBytes =
      envelopeHeaderSize + ChirpAeadCipher.tagLengthBytes; // 51 B

  static const int maxUint48 = 0xFFFFFFFFFFFF;

  /// GGWave compact ASCII `"CD2:"` encrypted text framing limits.
  static const String ggwaveEnvelopePrefix = 'CD2:';
  static const int ggwaveMaxTotalChars = 140;
  static const int ggwaveHeaderSize = 15; // [verCipher, pairId(4), epoch(4), counter(6)]
  static const int ggwaveMaxBinaryBytes = 102; // base64url(102) == 136 chars; +4 == 140
  static const int ggwaveMaxPlaintextUtf8Bytes =
      ggwaveMaxBinaryBytes - ggwaveHeaderSize - ChirpAeadCipher.tagLengthBytes; // 71 B

  /// Inspects whether [payload] begins with the Protocol v2 encrypted magic byte.
  static bool isEncryptedEnvelope(List<int> payload) {
    return payload.isNotEmpty && payload[0] == envelopeMagic;
  }

  /// Inspects whether a GGWave UTF-8 string uses the `"CD2:"` encrypted envelope.
  static bool isEncryptedGgwaveText(String message) {
    return message.startsWith(ggwaveEnvelopePrefix);
  }

  /// Builds deterministic injective 12-byte AEAD nonce for binary transfer frames.
  static Uint8List buildTransferNonce({
    required EncryptedContextType contextType,
    required int senderDirection,
    required int keyEpoch,
    required int frameCounter,
  }) {
    if (senderDirection != 1 && senderDirection != 2) {
      throw ChirpSecurityException(
        'senderDirection must be 1 or 2, got $senderDirection.',
      );
    }
    if (frameCounter <= 0 || frameCounter > maxUint48) {
      throw ReplayDetectedException(
        'frameCounter must be in [1, $maxUint48], got $frameCounter.',
      );
    }
    final nonce = Uint8List(ChirpAeadCipher.nonceLengthBytes);
    final view = ByteData.sublistView(nonce);
    nonce[0] = contextType.wireId;
    nonce[1] = senderDirection;
    view.setUint32(2, keyEpoch & 0xFFFFFFFF, Endian.big);
    _setUint48BigEndian(nonce, 6, frameCounter);
    return nonce;
  }

  /// Builds deterministic injective 12-byte AEAD nonce for compact GGWave text.
  static Uint8List buildGgwaveTextNonce({
    required int senderDirection,
    required int keyEpoch,
    required int messageCounter,
  }) {
    return buildTransferNonce(
      contextType: EncryptedContextType.ofdmText,
      senderDirection: senderDirection,
      keyEpoch: keyEpoch,
      frameCounter: messageCounter,
    );
  }

  /// Builds Associated Authenticated Data binding outer packet context and header.
  static Uint8List buildTransferAad({
    required Uint8List headerBytes,
    required int outerPacketId,
  }) {
    final domain = ascii.encode('ChirpDrop-v2-AEAD|');
    final aad = Uint8List(domain.length + 4 + headerBytes.length);
    aad.setAll(0, domain);
    ByteData.sublistView(aad).setUint32(
      domain.length,
      outerPacketId & 0xFFFFFFFF,
      Endian.big,
    );
    aad.setAll(domain.length + 4, headerBytes);
    return aad;
  }

  /// Parses the unencrypted authenticated header prefix of a Protocol v2 envelope.
  static EncryptedEnvelopeHeader inspectEnvelopeHeader(List<int> envelope) {
    if (envelope.length < totalOverheadBytes) {
      throw UnsupportedSecurityProtocolException(
        'Truncated encrypted envelope: got ${envelope.length} bytes, '
        'minimum is $totalOverheadBytes.',
      );
    }
    if (envelope[0] != envelopeMagic) {
      throw UnsupportedSecurityProtocolException(
        'Invalid encrypted envelope magic 0x${envelope[0].toRadixString(16)}.',
      );
    }
    final version = envelope[1];
    if (version != wireProtocolVersion) {
      throw UnsupportedSecurityProtocolException(
        'Unsupported encrypted envelope version $version (expected $wireProtocolVersion).',
      );
    }

    final cipherSuite = ChirpCipherSuite.fromWireId(envelope[2]);
    final contextType = EncryptedContextType.fromWireId(envelope[3]);
    final raw = envelope is Uint8List ? envelope : Uint8List.fromList(envelope);
    final view = ByteData.sublistView(raw);

    final pairId = view.getUint32(4, Endian.big);
    final keyEpoch = view.getUint32(8, Endian.big);
    final salt = Uint8List.fromList(Uint8List.sublistView(raw, 12, 28));
    final senderDir = raw[28];
    if (senderDir != 1 && senderDir != 2) {
      throw UnsupportedSecurityProtocolException(
        'Malformed sender direction byte $senderDir.',
      );
    }
    final frameCounter = _getUint48BigEndian(raw, 29);

    return EncryptedEnvelopeHeader(
      version: version,
      cipherSuite: cipherSuite,
      contextType: contextType,
      pairId: pairId,
      keyEpoch: keyEpoch,
      sessionSalt: salt,
      senderDirection: senderDir,
      frameCounter: frameCounter,
    );
  }

  /// Encrypts [plaintext] into a Protocol v2 AEAD envelope synchronously.
  static Uint8List sealEnvelopeSync({
    required Uint8List plaintext,
    required ChirpCipherSuite cipherSuite,
    required EncryptedContextType contextType,
    required int pairId,
    required int keyEpoch,
    required Uint8List sessionSalt,
    required int senderDirection,
    required int frameCounter,
    required int outerPacketId,
    required Uint8List sessionKey,
  }) {
    if (sessionSalt.length != sessionSaltLength) {
      throw ChirpSecurityException(
        'sessionSalt must be $sessionSaltLength bytes, got ${sessionSalt.length}.',
      );
    }
    final header = Uint8List(envelopeHeaderSize);
    final view = ByteData.sublistView(header);
    header[0] = envelopeMagic;
    header[1] = wireProtocolVersion;
    header[2] = cipherSuite.wireId;
    header[3] = contextType.wireId;
    view.setUint32(4, pairId & 0xFFFFFFFF, Endian.big);
    view.setUint32(8, keyEpoch & 0xFFFFFFFF, Endian.big);
    header.setAll(12, sessionSalt);
    header[28] = senderDirection;
    _setUint48BigEndian(header, 29, frameCounter);

    final nonce = buildTransferNonce(
      contextType: contextType,
      senderDirection: senderDirection,
      keyEpoch: keyEpoch,
      frameCounter: frameCounter,
    );
    final aad = buildTransferAad(
      headerBytes: header,
      outerPacketId: outerPacketId,
    );

    final sealed = ChirpAeadCipher(cipherSuite).sealSync(
      plaintext: plaintext,
      key: sessionKey,
      nonce: nonce,
      aad: aad,
    );

    final out = Uint8List(
      envelopeHeaderSize + sealed.ciphertext.length + ChirpAeadCipher.tagLengthBytes,
    );
    out.setAll(0, header);
    out.setAll(envelopeHeaderSize, sealed.ciphertext);
    out.setAll(
      envelopeHeaderSize + sealed.ciphertext.length,
      sealed.mac,
    );
    return out;
  }

  /// Authenticates AAD + AEAD MAC and decrypts [envelope] synchronously.
  static ({EncryptedEnvelopeHeader header, Uint8List plaintext}) openEnvelopeSync({
    required List<int> envelope,
    required int outerPacketId,
    required Uint8List sessionKey,
    ReplayProtectionWindow? replayWindow,
  }) {
    final header = inspectEnvelopeHeader(envelope);
    replayWindow?.checkAcceptable(header.frameCounter);

    final raw = envelope is Uint8List ? envelope : Uint8List.fromList(envelope);
    final headerBytes = Uint8List.sublistView(raw, 0, envelopeHeaderSize);
    final tagOffset = raw.length - ChirpAeadCipher.tagLengthBytes;
    final ciphertext = Uint8List.sublistView(raw, envelopeHeaderSize, tagOffset);
    final mac = Uint8List.sublistView(raw, tagOffset, raw.length);

    final nonce = buildTransferNonce(
      contextType: header.contextType,
      senderDirection: header.senderDirection,
      keyEpoch: header.keyEpoch,
      frameCounter: header.frameCounter,
    );
    final aad = buildTransferAad(
      headerBytes: headerBytes,
      outerPacketId: outerPacketId,
    );

    final clear = ChirpAeadCipher(header.cipherSuite).openSync(
      ciphertext: ciphertext,
      mac: mac,
      key: sessionKey,
      nonce: nonce,
      aad: aad,
    );

    // Commit counter ONLY after AEAD authentication succeeds.
    replayWindow?.commitAccepted(header.frameCounter);
    return (header: header, plaintext: clear);
  }

  /// Encrypts a short UTF-8 message into a `<= 140` byte ASCII `"CD2:..."` GGWave packet.
  static String sealGgwaveTextSync({
    required String utf8Text,
    required ChirpCipherSuite cipherSuite,
    required int pairId,
    required int keyEpoch,
    required int senderDirection,
    required int messageCounter,
    required Uint8List textSessionKey,
  }) {
    final plainBytes = Uint8List.fromList(utf8.encode(utf8Text));
    if (plainBytes.isEmpty) {
      throw const ChirpSecurityException('Cannot encrypt an empty GGWave message.');
    }
    if (plainBytes.length > ggwaveMaxPlaintextUtf8Bytes) {
      throw ChirpSecurityException(
        'Encrypted GGWave UTF-8 message is ${plainBytes.length} bytes '
        '(max $ggwaveMaxPlaintextUtf8Bytes B).',
      );
    }

    final header = Uint8List(ggwaveHeaderSize);
    final view = ByteData.sublistView(header);
    header[0] = (wireProtocolVersion << 4) | (cipherSuite.wireId & 0x0F);
    view.setUint32(1, pairId & 0xFFFFFFFF, Endian.big);
    view.setUint32(5, keyEpoch & 0xFFFFFFFF, Endian.big);
    _setUint48BigEndian(header, 9, messageCounter);

    final nonce = buildGgwaveTextNonce(
      senderDirection: senderDirection,
      keyEpoch: keyEpoch,
      messageCounter: messageCounter,
    );
    final domain = ascii.encode('ChirpDrop-v2-GGWave|$senderDirection');
    final aad = Uint8List.fromList(<int>[...domain, ...header]);

    try {
      final sealed = ChirpAeadCipher(cipherSuite).sealSync(
        plaintext: plainBytes,
        key: textSessionKey,
        nonce: nonce,
        aad: aad,
      );
      final combined = Uint8List(
        ggwaveHeaderSize + sealed.ciphertext.length + ChirpAeadCipher.tagLengthBytes,
      );
      combined.setAll(0, header);
      combined.setAll(ggwaveHeaderSize, sealed.ciphertext);
      combined.setAll(ggwaveHeaderSize + sealed.ciphertext.length, sealed.mac);
      final wireText =
          '$ggwaveEnvelopePrefix${ChirpCryptoUtils.encodeBase64UrlNoPad(combined)}';
      if (wireText.length > ggwaveMaxTotalChars) {
        throw ChirpSecurityException(
          'Encrypted GGWave wire length ${wireText.length} exceeded $ggwaveMaxTotalChars.',
        );
      }
      return wireText;
    } finally {
      ChirpCryptoUtils.zeroBytes(plainBytes);
    }
  }

  /// Inspects header metadata from a `"CD2:..."` GGWave packet without decrypting.
  static ({
    int version,
    ChirpCipherSuite cipherSuite,
    int pairId,
    int keyEpoch,
    int messageCounter,
    Uint8List binaryPayload,
  }) inspectGgwaveText(String wireText) {
    if (!isEncryptedGgwaveText(wireText)) {
      throw const UnsupportedSecurityProtocolException(
        'Missing "CD2:" encrypted GGWave envelope prefix.',
      );
    }
    final encoded = wireText.substring(ggwaveEnvelopePrefix.length);
    final Uint8List raw;
    try {
      raw = ChirpCryptoUtils.decodeBase64UrlNoPad(encoded);
    } catch (e) {
      throw UnsupportedSecurityProtocolException(
        'Malformed Base64url payload in encrypted GGWave text: $e',
      );
    }
    if (raw.length <= ggwaveHeaderSize + ChirpAeadCipher.tagLengthBytes) {
      throw UnsupportedSecurityProtocolException(
        'Truncated encrypted GGWave text (${raw.length} B).',
      );
    }

    final version = (raw[0] >>> 4) & 0x0F;
    if (version != wireProtocolVersion) {
      throw UnsupportedSecurityProtocolException(
        'Unsupported encrypted GGWave version $version.',
      );
    }
    final cipherSuite = ChirpCipherSuite.fromWireId(raw[0] & 0x0F);
    final view = ByteData.sublistView(raw);
    final pairId = view.getUint32(1, Endian.big);
    final keyEpoch = view.getUint32(5, Endian.big);
    final counter = _getUint48BigEndian(raw, 9);
    return (
      version: version,
      cipherSuite: cipherSuite,
      pairId: pairId,
      keyEpoch: keyEpoch,
      messageCounter: counter,
      binaryPayload: raw,
    );
  }

  /// Authenticates and decrypts a `"CD2:..."` GGWave packet into UTF-8 text.
  static ({String text, int messageCounter, ChirpCipherSuite cipherSuite})
  openGgwaveTextSync({
    required String wireText,
    required int expectedPairId,
    required int expectedKeyEpoch,
    required int remoteSenderDirection,
    required Uint8List remoteTextKey,
    ReplayProtectionWindow? replayWindow,
  }) {
    final parsed = inspectGgwaveText(wireText);
    if (parsed.pairId != expectedPairId) {
      throw AuthenticationFailedException(
        'GGWave packet pairId mismatch (${parsed.pairId} != $expectedPairId).',
      );
    }
    if (parsed.keyEpoch != expectedKeyEpoch) {
      throw AuthenticationFailedException(
        'GGWave packet keyEpoch mismatch (${parsed.keyEpoch} != $expectedKeyEpoch).',
      );
    }
    replayWindow?.checkAcceptable(parsed.messageCounter);

    final raw = parsed.binaryPayload;
    final header = Uint8List.sublistView(raw, 0, ggwaveHeaderSize);
    final tagOffset = raw.length - ChirpAeadCipher.tagLengthBytes;
    final ciphertext = Uint8List.sublistView(raw, ggwaveHeaderSize, tagOffset);
    final mac = Uint8List.sublistView(raw, tagOffset, raw.length);

    final nonce = buildGgwaveTextNonce(
      senderDirection: remoteSenderDirection,
      keyEpoch: parsed.keyEpoch,
      messageCounter: parsed.messageCounter,
    );
    final domain = ascii.encode('ChirpDrop-v2-GGWave|$remoteSenderDirection');
    final aad = Uint8List.fromList(<int>[...domain, ...header]);

    final clear = ChirpAeadCipher(parsed.cipherSuite).openSync(
      ciphertext: ciphertext,
      mac: mac,
      key: remoteTextKey,
      nonce: nonce,
      aad: aad,
    );
    try {
      final text = utf8.decode(clear, allowMalformed: false);
      replayWindow?.commitAccepted(parsed.messageCounter);
      return (
        text: text,
        messageCounter: parsed.messageCounter,
        cipherSuite: parsed.cipherSuite,
      );
    } on FormatException catch (e) {
      throw AuthenticationFailedException(
        'Decrypted GGWave plaintext is not valid UTF-8.',
        e,
      );
    } finally {
      ChirpCryptoUtils.zeroBytes(clear);
    }
  }

  static void _setUint48BigEndian(Uint8List out, int offset, int value) {
    final view = ByteData.sublistView(out);
    final hi16 = (value ~/ 0x100000000) & 0xFFFF;
    final lo32 = value & 0xFFFFFFFF;
    view.setUint16(offset, hi16, Endian.big);
    view.setUint32(offset + 2, lo32, Endian.big);
  }

  static int _getUint48BigEndian(Uint8List input, int offset) {
    final view = ByteData.sublistView(input);
    final hi16 = view.getUint16(offset, Endian.big);
    final lo32 = view.getUint32(offset + 2, Endian.big);
    return hi16 * 0x100000000 + lo32;
  }
}

/// Formats stable cross-device `protocolMessageKey` identifiers derived from
/// already-transmitted encrypted protocol metadata without changing wire formats.
abstract final class ProtocolMessageKey {
  /// Formats `g:<epoch>:<direction>:<counter>` for GGWave `CD2:` messages.
  static String ggwave({
    required int keyEpoch,
    required int senderDirection,
    required int messageCounter,
  }) {
    return 'g:$keyEpoch:$senderDirection:$messageCounter';
  }

  /// Formats lowercase hexadecimal bytes for diagnostics/sessionSalt exposure.
  static String saltBytesToHex(List<int> bytes) {
    final buf = StringBuffer();
    for (final b in bytes) {
      buf.write((b & 0xFF).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  /// Formats `f:<first-16-hex-characters-of-sessionSalt>` for encrypted OFDM
  /// file transfers (`>= 8` salt bytes required).
  static String fileFromSaltBytes(List<int> sessionSalt) {
    if (sessionSalt.length < 8) {
      throw ArgumentError.value(
        sessionSalt.length,
        'sessionSalt.length',
        'Requires at least 8 bytes (16 hex chars) for file protocolMessageKey.',
      );
    }
    return 'f:${saltBytesToHex(sessionSalt.sublist(0, 8))}';
  }
}
