import 'dart:io' show File, FileMode;
import 'dart:math' as math;
import 'dart:typed_data';

final Uint32List _sha256Init = _computeInitialHashValues();
final Uint32List _sha256K = _computeRoundConstants();

List<int> _firstPrimes(int count) {
  final primes = <int>[];
  int candidate = 2;
  while (primes.length < count) {
    bool isPrime = true;
    final limit = math.sqrt(candidate).floor();
    for (int i = 0; i < primes.length; i++) {
      final p = primes[i];
      if (p > limit) break;
      if (candidate % p == 0) {
        isPrime = false;
        break;
      }
    }
    if (isPrime) {
      primes.add(candidate);
    }
    candidate++;
  }
  return primes;
}

double _cubeRoot(int value) {
  double x = math.pow(value.toDouble(), 1.0 / 3.0).toDouble();
  final target = value.toDouble();
  // Refine cube root with Newton iterations for full IEEE-754 double precision.
  for (int i = 0; i < 6; i++) {
    x = (2.0 * x + target / (x * x)) / 3.0;
  }
  return x;
}

int _fracBits32(double root) {
  final frac = root - root.floorToDouble();
  return (frac * 4294967296.0).floor() & 0xFFFFFFFF;
}

Uint32List _computeInitialHashValues() {
  final primes = _firstPrimes(8);
  final out = Uint32List(8);
  for (int i = 0; i < 8; i++) {
    out[i] = _fracBits32(math.sqrt(primes[i].toDouble()));
  }
  return out;
}

Uint32List _computeRoundConstants() {
  final primes = _firstPrimes(64);
  final out = Uint32List(64);
  for (int i = 0; i < 64; i++) {
    out[i] = _fracBits32(_cubeRoot(primes[i]));
  }
  return out;
}

int _rotr32(int value, int shift) {
  final v = value & 0xFFFFFFFF;
  return ((v >>> shift) | (v << (32 - shift))) & 0xFFFFFFFF;
}

void _compressSha256Block(Uint32List h, Uint32List w, ByteData block) {
  for (int i = 0; i < 16; i++) {
    w[i] = block.getUint32(i * 4, Endian.big);
  }
  for (int i = 16; i < 64; i++) {
    final s0 =
        _rotr32(w[i - 15], 7) ^ _rotr32(w[i - 15], 18) ^ (w[i - 15] >>> 3);
    final s1 =
        _rotr32(w[i - 2], 17) ^ _rotr32(w[i - 2], 19) ^ (w[i - 2] >>> 10);
    w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF;
  }

  int a = h[0];
  int b = h[1];
  int c = h[2];
  int d = h[3];
  int e = h[4];
  int f = h[5];
  int g = h[6];
  int hh = h[7];

  for (int i = 0; i < 64; i++) {
    final s1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
    final ch = (e & f) ^ ((~e & 0xFFFFFFFF) & g);
    final temp1 = (hh + s1 + ch + _sha256K[i] + w[i]) & 0xFFFFFFFF;
    final s0 = _rotr32(a, 2) ^ _rotr32(a, 13) ^ _rotr32(a, 22);
    final maj = (a & b) ^ (a & c) ^ (b & c);
    final temp2 = (s0 + maj) & 0xFFFFFFFF;

    hh = g;
    g = f;
    f = e;
    e = (d + temp1) & 0xFFFFFFFF;
    d = c;
    c = b;
    b = a;
    a = (temp1 + temp2) & 0xFFFFFFFF;
  }

  h[0] = (h[0] + a) & 0xFFFFFFFF;
  h[1] = (h[1] + b) & 0xFFFFFFFF;
  h[2] = (h[2] + c) & 0xFFFFFFFF;
  h[3] = (h[3] + d) & 0xFFFFFFFF;
  h[4] = (h[4] + e) & 0xFFFFFFFF;
  h[5] = (h[5] + f) & 0xFFFFFFFF;
  h[6] = (h[6] + g) & 0xFFFFFFFF;
  h[7] = (h[7] + hh) & 0xFFFFFFFF;
}

/// Computes the 32-byte FIPS 180-4 SHA-256 digest of [data].
Uint8List computeSha256(List<int> data) {
  final hasher = IncrementalSha256()..add(data);
  return hasher.digest();
}

/// Constant-memory streaming FIPS 180-4 SHA-256 accumulator.
class IncrementalSha256 {
  IncrementalSha256() : _h = Uint32List.fromList(_sha256Init) {
    _blockView = ByteData.sublistView(_blockBuffer);
  }

  final Uint32List _h;
  final Uint32List _w = Uint32List(64);
  final Uint8List _blockBuffer = Uint8List(64);
  late final ByteData _blockView;

  int _blockOffset = 0;
  int _totalBytes = 0;
  Uint8List? _cachedDigest;

  int get bytesProcessed => _totalBytes;
  bool get isFinalized => _cachedDigest != null;

  /// Appends [bytes] (from [start] to [end]) without loading the full payload.
  void add(List<int> bytes, [int start = 0, int? end]) {
    if (_cachedDigest != null) {
      throw StateError('Cannot add bytes after digest() has been called.');
    }
    final resolvedEnd = end ?? bytes.length;
    RangeError.checkValidRange(start, resolvedEnd, bytes.length);
    if (start == resolvedEnd) return;

    if (bytes is Uint8List) {
      _addUint8List(bytes, start, resolvedEnd);
      return;
    }

    for (int i = start; i < resolvedEnd; i++) {
      final b = bytes[i];
      if (b < 0 || b > 0xFF) {
        throw ArgumentError.value(b, 'bytes[$i]', 'Byte value must be in 0..255.');
      }
      _blockBuffer[_blockOffset++] = b;
      _totalBytes++;
      if (_blockOffset == 64) {
        _compressSha256Block(_h, _w, _blockView);
        _blockOffset = 0;
      }
    }
  }

  void _addUint8List(Uint8List bytes, int start, int end) {
    int cursor = start;
    if (_blockOffset > 0) {
      final needed = 64 - _blockOffset;
      final available = end - cursor;
      final copyLen = available < needed ? available : needed;
      _blockBuffer.setRange(_blockOffset, _blockOffset + copyLen, bytes, cursor);
      _blockOffset += copyLen;
      cursor += copyLen;
      _totalBytes += copyLen;
      if (_blockOffset == 64) {
        _compressSha256Block(_h, _w, _blockView);
        _blockOffset = 0;
      }
    }

    while (end - cursor >= 64) {
      _compressSha256Block(_h, _w, ByteData.sublistView(bytes, cursor, cursor + 64));
      cursor += 64;
      _totalBytes += 64;
    }

    final remaining = end - cursor;
    if (remaining > 0) {
      _blockBuffer.setRange(0, remaining, bytes, cursor);
      _blockOffset = remaining;
      _totalBytes += remaining;
    }
  }

  /// Finalizes padding and returns the 32-byte SHA-256 digest (idempotent).
  Uint8List digest() {
    final existing = _cachedDigest;
    if (existing != null) {
      return Uint8List.fromList(existing);
    }

    _blockBuffer[_blockOffset++] = 0x80;
    if (_blockOffset > 56) {
      for (int i = _blockOffset; i < 64; i++) {
        _blockBuffer[i] = 0;
      }
      _compressSha256Block(_h, _w, _blockView);
      _blockOffset = 0;
    }

    for (int i = _blockOffset; i < 56; i++) {
      _blockBuffer[i] = 0;
    }

    final bitLen = _totalBytes * 8;
    _blockView.setUint32(56, (bitLen ~/ 0x100000000) & 0xFFFFFFFF, Endian.big);
    _blockView.setUint32(60, bitLen & 0xFFFFFFFF, Endian.big);
    _compressSha256Block(_h, _w, _blockView);

    final out = Uint8List(32);
    final outView = ByteData.sublistView(out);
    for (int i = 0; i < 8; i++) {
      outView.setUint32(i * 4, _h[i], Endian.big);
    }
    _cachedDigest = out;
    return Uint8List.fromList(out);
  }
}

/// Streams [file] in fixed [bufferBytes] blocks to compute SHA-256 without
/// loading the entire file into memory, verifying file size and mtime stability.
Future<({Uint8List digest, int fileSize, DateTime modifiedUtc})>
computeFileSha256Streaming(File file, {int bufferBytes = 65536}) async {
  if (bufferBytes < 64) {
    throw ArgumentError.value(bufferBytes, 'bufferBytes', 'Must be >= 64.');
  }
  final statBefore = await file.stat();
  final expectedSize = statBefore.size;
  final expectedModified = statBefore.modified.toUtc();

  final hasher = IncrementalSha256();
  final scratch = Uint8List(bufferBytes);
  final raf = await file.open(mode: FileMode.read);
  try {
    while (true) {
      final read = await raf.readInto(scratch);
      if (read <= 0) break;
      hasher.add(scratch, 0, read);
    }
  } finally {
    await raf.close();
  }

  final statAfter = await file.stat();
  if (hasher.bytesProcessed != expectedSize ||
      statAfter.size != expectedSize ||
      statAfter.modified.toUtc() != expectedModified) {
    throw StateError(
      'Source file "${file.path}" was modified while calculating SHA-256.',
    );
  }

  return (
    digest: hasher.digest(),
    fileSize: expectedSize,
    modifiedUtc: expectedModified,
  );
}

/// Synchronously streams [file] in fixed [bufferBytes] blocks using
/// `RandomAccessFile` without loading the entire file into memory.
({Uint8List digest, int fileSize, DateTime modifiedUtc})
computeFileSha256StreamingSync(File file, {int bufferBytes = 65536}) {
  if (bufferBytes < 64) {
    throw ArgumentError.value(bufferBytes, 'bufferBytes', 'Must be >= 64.');
  }
  final statBefore = file.statSync();
  final expectedSize = statBefore.size;
  final expectedModified = statBefore.modified.toUtc();

  final hasher = IncrementalSha256();
  final scratch = Uint8List(bufferBytes);
  final raf = file.openSync(mode: FileMode.read);
  try {
    while (true) {
      final read = raf.readIntoSync(scratch);
      if (read <= 0) break;
      hasher.add(scratch, 0, read);
    }
  } finally {
    raf.closeSync();
  }

  final statAfter = file.statSync();
  if (hasher.bytesProcessed != expectedSize ||
      statAfter.size != expectedSize ||
      statAfter.modified.toUtc() != expectedModified) {
    throw StateError(
      'Source file "${file.path}" was modified while calculating SHA-256.',
    );
  }

  return (
    digest: hasher.digest(),
    fileSize: expectedSize,
    modifiedUtc: expectedModified,
  );
}

/// Formats a byte digest as lowercase hexadecimal.
String formatDigestHex(List<int> digest) {
  final sb = StringBuffer();
  for (final b in digest) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

/// Computes lowercase hexadecimal SHA-256 string for [data].
String computeSha256Hex(List<int> data) => formatDigestHex(computeSha256(data));

/// Constant-time digest comparison returning `true` only when [a] and [b]
/// have identical lengths and byte values.
bool digestsEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  int diff = 0;
  for (int i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}
