import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

/// Supported AEAD cipher suites for ChirpDrop 2.0 Protocol v2.
enum ChirpCipherSuite {
  /// RFC 8439 ChaCha20-Poly1305 (256-bit key, 96-bit nonce, 128-bit Poly1305 tag).
  /// Selected as primary default for constant-time pure-Dart software execution
  /// across both Windows x86-64 and Android ARM devices without hardware AES.
  chaCha20Poly1305(0x01, 'ChaCha20-Poly1305'),

  /// NIST SP 800-38D AES-256-GCM (256-bit key, 96-bit nonce, 128-bit GCM tag).
  aes256Gcm(0x02, 'AES-256-GCM');

  const ChirpCipherSuite(this.wireId, this.displayName);

  final int wireId;
  final String displayName;

  static ChirpCipherSuite fromWireId(int id) {
    for (final suite in ChirpCipherSuite.values) {
      if (suite.wireId == id) return suite;
    }
    throw UnsupportedSecurityProtocolException(
      'Unsupported AEAD cipher suite wire ID: 0x${id.toRadixString(16).padLeft(2, '0')}.',
    );
  }
}

/// Base exception for ChirpDrop offline security, AEAD, and key management.
class ChirpSecurityException implements Exception {
  const ChirpSecurityException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() => cause == null
      ? 'ChirpSecurityException: $message'
      : 'ChirpSecurityException: $message ($cause)';
}

/// Thrown when AEAD tag authentication fails (tampering, corruption, wrong key/AAD).
class AuthenticationFailedException extends ChirpSecurityException {
  const AuthenticationFailedException([
    super.message = 'AEAD authentication tag verification failed.',
    super.cause,
  ]);
}

/// Thrown when a duplicate, stale, or replayed frame counter/nonce is observed.
class ReplayDetectedException extends ChirpSecurityException {
  const ReplayDetectedException(super.message);
}

/// Thrown when a per-key monotonic counter reaches its uint48 ceiling.
class NonceExhaustedException extends ChirpSecurityException {
  const NonceExhaustedException(super.message);
}

/// Thrown when an unknown security envelope or unsupported version is decoded.
class UnsupportedSecurityProtocolException extends ChirpSecurityException {
  const UnsupportedSecurityProtocolException(super.message);
}

/// Thrown when plaintext v1 traffic arrives while encryption is strictly required.
class SecurityDowngradeException extends ChirpSecurityException {
  const SecurityDowngradeException([
    super.message =
        'Rejected unauthenticated plaintext packet while encryption is required.',
  ]);
}

/// Thrown during offline X25519 pairing validation or untrusted peer access.
class PairingVerificationException extends ChirpSecurityException {
  const PairingVerificationException(super.message, [super.cause]);
}

/// Cryptographic utility helpers for secure memory erasure, CSPRNG, and encodings.
abstract final class ChirpCryptoUtils {
  static final math.Random _secureRandom = math.Random.secure();

  /// Generates [length] bytes from the OS cryptographically secure PRNG.
  static Uint8List randomBytes(int length) {
    if (length < 0) {
      throw ArgumentError.value(length, 'length', 'Must be non-negative.');
    }
    final out = Uint8List(length);
    for (int i = 0; i < length; i++) {
      out[i] = _secureRandom.nextInt(256);
    }
    return out;
  }

  /// Overwrites sensitive key/plaintext byte buffers in memory.
  static void zeroBytes(List<int>? bytes) {
    if (bytes == null || bytes.isEmpty) return;
    if (bytes is Uint8List) {
      bytes.fillRange(0, bytes.length, 0);
      return;
    }
    for (int i = 0; i < bytes.length; i++) {
      bytes[i] = 0;
    }
  }

  /// Constant-time comparison of two equal-length byte buffers.
  static bool constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    int diff = 0;
    for (int i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  /// Encodes binary bytes into URL-safe Base64 without `=` padding.
  static String encodeBase64UrlNoPad(List<int> bytes) {
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// Decodes unpadded (or padded) URL-safe Base64 strictly.
  static Uint8List decodeBase64UrlNoPad(String input) {
    final normalizedLen = (input.length + 3) & ~3;
    final padded = input.padRight(normalizedLen, '=');
    return Uint8List.fromList(base64Url.decode(padded));
  }

  /// Formats a human-readable `XXXX-XXXX-XXXX` SHA-256 fingerprint of a public key.
  static String formatFingerprint(List<int> publicKeyBytes) {
    final digest = const DartSha256().hashSync(publicKeyBytes).bytes;
    final hex = StringBuffer();
    for (int i = 0; i < 6; i++) {
      hex.write(digest[i].toRadixString(16).padLeft(2, '0').toUpperCase());
    }
    final s = hex.toString();
    return '${s.substring(0, 4)}-${s.substring(4, 8)}-${s.substring(8, 12)}';
  }
}

/// Authenticated Encryption with Associated Data (AEAD) wrapper backed by
/// `package:cryptography` (`DartChacha20.poly1305Aead` / `DartAesGcm.with256bits`).
class ChirpAeadCipher {
  const ChirpAeadCipher(this.suite);

  final ChirpCipherSuite suite;

  static const int keyLengthBytes = 32;
  static const int nonceLengthBytes = 12;
  static const int tagLengthBytes = 16;

  static final DartChacha20 _chaCha = DartChacha20.poly1305Aead();
  static final DartAesGcm _aesGcm = DartAesGcm.with256bits();

  DartCipher get _cipher =>
      suite == ChirpCipherSuite.chaCha20Poly1305 ? _chaCha : _aesGcm;

  /// Encrypts and authenticates [plaintext] with 256-bit [key], unique 12-byte
  /// [nonce], and [aad] synchronously, returning `(ciphertext, mac)`.
  ({Uint8List ciphertext, Uint8List mac}) sealSync({
    required Uint8List plaintext,
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
  }) {
    _validateKeyAndNonce(key, nonce);
    final secretKey = SecretKeyData(key);
    final box = switch (suite) {
      ChirpCipherSuite.chaCha20Poly1305 => _chaCha.encryptSync(
        plaintext,
        secretKey: secretKey,
        nonce: nonce,
        aad: aad,
      ),
      ChirpCipherSuite.aes256Gcm => _aesGcm.encryptSync(
        plaintext,
        secretKeyData: secretKey,
        nonce: nonce,
        aad: aad,
      ),
    };
    return (
      ciphertext: Uint8List.fromList(box.cipherText),
      mac: Uint8List.fromList(box.mac.bytes),
    );
  }

  /// Async AEAD seal equivalent using the standard `Cipher.encrypt` contract.
  Future<({Uint8List ciphertext, Uint8List mac})> seal({
    required Uint8List plaintext,
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
  }) async {
    _validateKeyAndNonce(key, nonce);
    final box = await _cipher.encrypt(
      plaintext,
      secretKey: SecretKeyData(key),
      nonce: nonce,
      aad: aad,
    );
    return (
      ciphertext: Uint8List.fromList(box.cipherText),
      mac: Uint8List.fromList(box.mac.bytes),
    );
  }

  /// Authenticates [mac] and [aad], then decrypts [ciphertext] synchronously.
  /// Throws [AuthenticationFailedException] on any tampering, corruption, or wrong key.
  Uint8List openSync({
    required Uint8List ciphertext,
    required Uint8List mac,
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
  }) {
    _validateKeyAndNonce(key, nonce);
    if (mac.length != tagLengthBytes) {
      throw AuthenticationFailedException(
        'Expected $tagLengthBytes-byte AEAD tag, got ${mac.length}.',
      );
    }
    try {
      final box = SecretBox(ciphertext, nonce: nonce, mac: Mac(mac));
      final secretKey = SecretKeyData(key);
      final clear = switch (suite) {
        ChirpCipherSuite.chaCha20Poly1305 => _chaCha.decryptSync(
          box,
          secretKey: secretKey,
          aad: aad,
        ),
        ChirpCipherSuite.aes256Gcm => _aesGcm.decryptSync(
          box,
          secretKeyData: secretKey,
          aad: aad,
        ),
      };
      return Uint8List.fromList(clear);
    } on SecretBoxAuthenticationError catch (e) {
      throw AuthenticationFailedException(
        '${suite.displayName} authentication failed.',
        e,
      );
    }
  }

  /// Async AEAD decrypt equivalent using `Cipher.decrypt`.
  Future<Uint8List> open({
    required Uint8List ciphertext,
    required Uint8List mac,
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
  }) async {
    _validateKeyAndNonce(key, nonce);
    if (mac.length != tagLengthBytes) {
      throw AuthenticationFailedException(
        'Expected $tagLengthBytes-byte AEAD tag, got ${mac.length}.',
      );
    }
    try {
      final clear = await _cipher.decrypt(
        SecretBox(ciphertext, nonce: nonce, mac: Mac(mac)),
        secretKey: SecretKeyData(key),
        aad: aad,
      );
      return Uint8List.fromList(clear);
    } on SecretBoxAuthenticationError catch (e) {
      throw AuthenticationFailedException(
        '${suite.displayName} authentication failed.',
        e,
      );
    }
  }

  void _validateKeyAndNonce(Uint8List key, Uint8List nonce) {
    if (key.length != keyLengthBytes) {
      throw ChirpSecurityException(
        'Expected $keyLengthBytes-byte secret key, got ${key.length}.',
      );
    }
    if (nonce.length != nonceLengthBytes) {
      throw ChirpSecurityException(
        'Expected $nonceLengthBytes-byte AEAD nonce, got ${nonce.length}.',
      );
    }
  }
}

/// Offline Curve25519 (X25519) key agreement and HKDF-SHA256 key derivation.
abstract final class ChirpKeyDerivation {
  static const int x25519KeyLength = 32;
  static const int rootKeyLength = 32;

  static final X25519 _x25519 = DartX25519();
  static final DartHmac _hmacSha256 = DartHmac(const DartSha256());
  static final Hkdf _hkdfSha256 = Hkdf(
    hmac: _hmacSha256,
    outputLength: rootKeyLength,
  );

  /// Synchronous RFC 5869 HKDF-SHA256 (32-byte output) using `DartHmac`.
  static Uint8List _hkdfSha256Sync({
    required Uint8List ikm,
    required Uint8List salt,
    required List<int> info,
  }) {
    final extractSink = _hmacSha256.newMacSinkSync(
      secretKeyData: SecretKeyData(salt),
    )
      ..add(ikm)
      ..close();
    final prk = extractSink.macBytes;
    final expandSink = _hmacSha256.newMacSinkSync(
      secretKeyData: SecretKeyData(prk),
    );
    expandSink.add(info);
    expandSink.add(const <int>[0x01]);
    expandSink.close();
    final okm = Uint8List.fromList(expandSink.macBytes);
    ChirpCryptoUtils.zeroBytes(prk);
    return okm;
  }

  /// Computes a 32-byte HMAC-SHA256 authentication tag synchronously.
  static Uint8List computeHmacSha256Sync({
    required Uint8List key,
    required List<int> message,
  }) {
    final sink = _hmacSha256.newMacSinkSync(
      secretKeyData: SecretKeyData(key),
    )
      ..add(message)
      ..close();
    return Uint8List.fromList(sink.macBytes);
  }

  /// Generates a fresh Curve25519 identity keypair backed by `Random.secure()`.
  static Future<SimpleKeyPairData> generateIdentityKeyPair() async {
    final pair = await _x25519.newKeyPair();
    return pair.extract();
  }

  /// Reconstructs an X25519 keypair from stored 32-byte private key bytes.
  static Future<SimpleKeyPairData> keyPairFromSeed(Uint8List seedBytes) async {
    if (seedBytes.length != x25519KeyLength) {
      throw ChirpSecurityException(
        'X25519 private seed must be $x25519KeyLength bytes, got ${seedBytes.length}.',
      );
    }
    final kp = await _x25519.newKeyPairFromSeed(seedBytes);
    return kp.extract();
  }

  /// Computes ECDH shared secret and validates contributory behavior
  /// (rejecting low-order points that produce all-zero shared secrets).
  static Future<Uint8List> computeSharedSecret({
    required SimpleKeyPair localKeyPair,
    required Uint8List remotePublicKeyBytes,
  }) async {
    if (remotePublicKeyBytes.length != x25519KeyLength) {
      throw PairingVerificationException(
        'Remote X25519 public key must be $x25519KeyLength bytes, got ${remotePublicKeyBytes.length}.',
      );
    }
    bool allZeroPub = true;
    for (final b in remotePublicKeyBytes) {
      if (b != 0) {
        allZeroPub = false;
        break;
      }
    }
    if (allZeroPub) {
      throw const PairingVerificationException(
        'Rejected invalid all-zero X25519 public key.',
      );
    }

    final remotePub = SimplePublicKey(
      remotePublicKeyBytes,
      type: KeyPairType.x25519,
    );
    final secret = await _x25519.sharedSecretKey(
      keyPair: localKeyPair,
      remotePublicKey: remotePub,
    );
    final bytes = Uint8List.fromList(await secret.extractBytes());
    bool allZeroSecret = true;
    for (final b in bytes) {
      if (b != 0) {
        allZeroSecret = false;
        break;
      }
    }
    if (allZeroSecret) {
      ChirpCryptoUtils.zeroBytes(bytes);
      throw const PairingVerificationException(
        'Rejected low-order X25519 key resulting in all-zero shared secret.',
      );
    }
    return bytes;
  }

  /// Orders two byte arrays lexicographically so both peers compute identical
  /// transcripts regardless of initiator/responder role.
  static ({Uint8List low, Uint8List high, bool firstIsLow}) canonicalOrder(
    Uint8List a,
    Uint8List b,
  ) {
    final len = math.min(a.length, b.length);
    for (int i = 0; i < len; i++) {
      if (a[i] != b[i]) {
        final aLow = a[i] < b[i];
        return aLow
            ? (low: a, high: b, firstIsLow: true)
            : (low: b, high: a, firstIsLow: false);
      }
    }
    final aLow = a.length <= b.length;
    return aLow
        ? (low: a, high: b, firstIsLow: true)
        : (low: b, high: a, firstIsLow: false);
  }

  /// Derives the unsigned 32-bit canonical `pairId` (always non-zero) from
  /// both peers' static public keys.
  static int derivePairId(Uint8List pubA, Uint8List pubB) {
    final ordered = canonicalOrder(pubA, pubB);
    final transcript = Uint8List(ordered.low.length + ordered.high.length + 14)
      ..setAll(0, ascii.encode('ChirpDrop-v2|'))
      ..setAll(13, ordered.low)
      ..[13 + ordered.low.length] = 0x7C
      ..setAll(14 + ordered.low.length, ordered.high);
    final digest = const DartSha256().hashSync(transcript).bytes;
    return ByteData.sublistView(Uint8List.fromList(digest)).getUint32(0, Endian.big) | 1;
  }

  /// Derives a symmetric 6-digit Short Authentication String (SAS) for
  /// out-of-band / visual MITM verification during offline pairing.
  static Future<String> deriveSasCode({
    required Uint8List sharedSecret,
    required Uint8List localPub,
    required Uint8List localNonce,
    required Uint8List remotePub,
    required Uint8List remoteNonce,
  }) async {
    final orderedPub = canonicalOrder(localPub, remotePub);
    final orderedNonce = canonicalOrder(localNonce, remoteNonce);
    final salt = Uint8List.fromList(<int>[...orderedNonce.low, ...orderedNonce.high]);
    final info = Uint8List.fromList(<int>[
      ...ascii.encode('ChirpDrop-v2-SAS|'),
      ...orderedPub.low,
      ...orderedPub.high,
    ]);
    final out = await _hkdfSha256.deriveKey(
      secretKey: SecretKeyData(sharedSecret),
      nonce: salt,
      info: info,
    );
    final bytes = await out.extractBytes();
    final value =
        ByteData.sublistView(Uint8List.fromList(bytes)).getUint32(0, Endian.big) %
        1000000;
    return value.toString().padLeft(6, '0');
  }

  /// Derives the persistent 256-bit paired `rootKey` from the ECDH secret and
  /// canonical public pairing transcripts via HKDF-SHA256.
  static Future<Uint8List> deriveRootKey({
    required Uint8List sharedSecret,
    required Uint8List localPub,
    required Uint8List localNonce,
    required Uint8List remotePub,
    required Uint8List remoteNonce,
  }) async {
    final orderedPub = canonicalOrder(localPub, remotePub);
    final orderedNonce = canonicalOrder(localNonce, remoteNonce);
    final salt = Uint8List.fromList(<int>[...orderedNonce.low, ...orderedNonce.high]);
    final info = Uint8List.fromList(<int>[
      ...ascii.encode('ChirpDrop-v2-root|'),
      ...orderedPub.low,
      ...orderedPub.high,
    ]);
    final derived = await _hkdfSha256.deriveKey(
      secretKey: SecretKeyData(sharedSecret),
      nonce: salt,
      info: info,
    );
    return Uint8List.fromList(await derived.extractBytes());
  }

  /// Derives rotated epoch root key (`rootKey_{epoch}`) from [currentRootKey].
  static Uint8List deriveRotatedRootKeySync({
    required Uint8List currentRootKey,
    required int pairId,
    required int nextEpoch,
    required Uint8List rotationSalt,
  }) {
    final info = ascii.encode('ChirpDrop-v2-rotate|pair=$pairId|epoch=$nextEpoch');
    return _hkdfSha256Sync(
      ikm: currentRootKey,
      salt: rotationSalt,
      info: info,
    );
  }

  /// Derives an independent 256-bit domain-separated, directional session key
  /// synchronously via HKDF-SHA256 (`file_data`, `file_ack`, `ggwave_text`, etc.).
  static Uint8List deriveSessionKeySync({
    required Uint8List rootKey,
    required Uint8List salt,
    required String domain,
    required int pairId,
    required int keyEpoch,
    required int senderDir,
    required ChirpCipherSuite cipherSuite,
  }) {
    if (rootKey.length != rootKeyLength) {
      throw ChirpSecurityException(
        'rootKey must be $rootKeyLength bytes, got ${rootKey.length}.',
      );
    }
    final info = ascii.encode(
      'ChirpDrop-v2|$domain|pair=$pairId|epoch=$keyEpoch|dir=$senderDir|cipher=${cipherSuite.wireId}',
    );
    return _hkdfSha256Sync(
      ikm: rootKey,
      salt: salt,
      info: info,
    );
  }
}

/// Sliding anti-replay window tracking authenticated monotonically increasing
/// uint48 counters (`>= 1`). Always call [checkAcceptable] before decrypting,
/// and [commitAccepted] ONLY AFTER AEAD tag verification succeeds.
class ReplayProtectionWindow {
  ReplayProtectionWindow({
    this.windowSize = defaultWindowSize,
    int initialHighestAccepted = 0,
    List<int>? seenBitmapWords,
  }) : _highestAccepted = initialHighestAccepted {
    if (windowSize <= 0 || windowSize % 64 != 0) {
      throw ArgumentError.value(
        windowSize,
        'windowSize',
        'Must be a positive multiple of 64.',
      );
    }
    final wordCount = windowSize ~/ 64;
    _bitmap = Uint32List(wordCount * 2);
    if (seenBitmapWords != null) {
      final copyLen = math.min(_bitmap.length, seenBitmapWords.length);
      for (int i = 0; i < copyLen; i++) {
        _bitmap[i] = seenBitmapWords[i] & 0xFFFFFFFF;
      }
    }
  }

  static const int defaultWindowSize = 256;
  static const int maxUint48 = 0xFFFFFFFFFFFF;

  final int windowSize;
  int _highestAccepted;
  late final Uint32List _bitmap;

  int get highestAccepted => _highestAccepted;

  List<int> exportBitmapWords() => List<int>.unmodifiable(_bitmap);

  /// Validates whether [counter] is fresh (`>= 1` and not already seen / too old)
  /// WITHOUT mutating internal state. Throws [ReplayDetectedException] on replay.
  void checkAcceptable(int counter) {
    if (counter <= 0 || counter > maxUint48) {
      throw ReplayDetectedException(
        'Invalid frame counter $counter; must be in [1, $maxUint48].',
      );
    }
    if (counter > _highestAccepted) {
      return;
    }
    final delta = _highestAccepted - counter;
    if (delta >= windowSize) {
      throw ReplayDetectedException(
        'Replayed or stale frame counter $counter (highest=$_highestAccepted, window=$windowSize).',
      );
    }
    if (_isBitSet(delta)) {
      throw ReplayDetectedException(
        'Duplicate/replayed frame counter $counter already authenticated.',
      );
    }
  }

  /// Records [counter] as seen AFTER AEAD authentication has succeeded.
  void commitAccepted(int counter) {
    checkAcceptable(counter);
    if (counter > _highestAccepted) {
      final shift = counter - _highestAccepted;
      _shiftWindowLeft(shift);
      _highestAccepted = counter;
      _setBit(0);
    } else {
      final delta = _highestAccepted - counter;
      _setBit(delta);
    }
  }

  void _shiftWindowLeft(int bits) {
    if (bits >= windowSize) {
      _bitmap.fillRange(0, _bitmap.length, 0);
      return;
    }
    for (int i = windowSize - 1; i >= bits; i--) {
      if (_isBitSet(i - bits)) {
        _setBit(i);
      } else {
        _clearBit(i);
      }
    }
    for (int i = 0; i < bits; i++) {
      _clearBit(i);
    }
  }

  bool _isBitSet(int delta) {
    final word = delta >> 5;
    final bit = delta & 31;
    return (_bitmap[word] & (1 << bit)) != 0;
  }

  void _setBit(int delta) {
    final word = delta >> 5;
    final bit = delta & 31;
    _bitmap[word] |= (1 << bit);
  }

  void _clearBit(int delta) {
    final word = delta >> 5;
    final bit = delta & 31;
    _bitmap[word] &= ~(1 << bit);
  }
}
