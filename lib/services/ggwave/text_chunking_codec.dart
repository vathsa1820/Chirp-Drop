import 'dart:collection';
import 'dart:convert';

import '../profile/user_profile_service.dart';
import '../security/chirp_crypto.dart';
import '../security/encrypted_packet_codec.dart';
import '../transfer/sha256.dart';
import 'ggwave_native.dart';
import 'ggwave_service.dart';

/// Exception thrown when encoding or parsing malformed ChirpText chunk frames.
class TextChunkFormatException extends FormatException {
  const TextChunkFormatException(super.message);
}

/// Parsed representation of a single `CDT1|...` chunk wire frame.
class ParsedTextChunk {
  const ParsedTextChunk({
    required this.messageId,
    required this.chunkIndex,
    required this.totalChunks,
    required this.integrityHashHex,
    required this.textSlice,
    required this.wireFrame,
  });

  final String messageId;
  final int chunkIndex;
  final int totalChunks;
  final String integrityHashHex;
  final String textSlice;
  final String wireFrame;
}

/// Reassembly outcome produced by [TextChunkReassembler.ingest].
enum TextReassemblyStatus {
  /// Non-chunked message (short text, `CDUP|` profile frame, etc.) passed through untouched.
  passthrough,

  /// Valid chunk stored; still waiting for remaining chunks of this message.
  incomplete,

  /// Exact duplicate of a previously accepted (or recently completed) chunk.
  duplicate,

  /// All chunks received in order or out-of-order and SHA-256 integrity verified.
  completed,

  /// Malformed `CDT1|` frame, inconsistent metadata/duplicate conflict, or SHA-256 mismatch.
  rejected,
}

/// Summary of an incomplete chunked message purged on TTL expiry or capacity eviction.
class ExpiredIncompleteTextMessage {
  const ExpiredIncompleteTextMessage({
    required this.senderKey,
    required this.messageId,
    required this.receivedChunks,
    required this.totalChunks,
    required this.createdAtUtc,
    required this.lastUpdatedAtUtc,
  });

  final String senderKey;
  final String messageId;
  final int receivedChunks;
  final int totalChunks;
  final DateTime createdAtUtc;
  final DateTime lastUpdatedAtUtc;
}

/// Result returned by [TextChunkReassembler.ingest].
class TextReassemblyResult {
  const TextReassemblyResult({
    required this.status,
    this.messageId,
    this.assembledText,
    this.receivedChunks = 0,
    this.totalChunks = 0,
    this.chunkIndex,
    this.integrityHashHex,
    this.errorMessage,
    this.expiredMessages = const <ExpiredIncompleteTextMessage>[],
  });

  final TextReassemblyStatus status;
  final String? messageId;
  final String? assembledText;
  final int receivedChunks;
  final int totalChunks;
  final int? chunkIndex;
  final String? integrityHashHex;
  final String? errorMessage;
  final List<ExpiredIncompleteTextMessage> expiredMessages;

  bool get isCompleteMessage =>
      status == TextReassemblyStatus.passthrough ||
      status == TextReassemblyStatus.completed;
}

/// Result returned by [TextChunkingCodec.encodeMessage].
class EncodedTextMessage {
  const EncodedTextMessage({
    required this.frames,
    required this.isChunked,
    required this.messageId,
    required this.totalUtf8Bytes,
    required this.integrityHashHex,
  });

  /// Ordered wire strings ready for single-frame or multi-frame ChirpText TX.
  ///
  /// When [isChunked] is `false`, contains a single element identical to the
  /// original short message.
  final List<String> frames;
  final bool isChunked;
  final String? messageId;
  final int totalUtf8Bytes;
  final String? integrityHashHex;
}

/// Application-layer ChirpText chunking codec layered strictly *inside* existing
/// GGWave `<= 71`-byte encrypted (`CD2:`) or `<= 140`-byte unencrypted payloads.
///
/// Short messages that fit within [maxChunkBytes] are returned unmodified for
/// 100% backward compatibility with existing short-message and `CDUP|` traffic.
class TextChunkingCodec {
  const TextChunkingCodec._();

  /// Wire frame prefix distinguishing chunked ChirpText from plain text and `CDUP|`.
  static const String prefix = 'CDT1';

  /// Default plaintext budget inside a `CD2:` encrypted GGWave message (`71` B).
  static const int defaultEncryptedChunkBytes =
      EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes;

  /// Default plaintext budget for unencrypted Broadcast Room messages (`140` B).
  static const int defaultPlaintextChunkBytes = GgwaveConfig.maxTextBytes;

  /// Default integrity digest prefix length (`8` hex chars = 32-bit SHA-256 prefix).
  static const int integrityPrefixLength = 8;

  /// Default random message ID hex length (`6` hex chars = 24 bits).
  static const int defaultMessageIdHexLength = 6;

  /// Conservative upper bound on chunk count per single acoustic message burst.
  static const int defaultMaxTotalChunks = 64;

  static final RegExp _hexPattern = RegExp(r'^[0-9a-fA-F]+$');

  /// Returns `true` when [frame] carries the `CDT1|` multi-chunk prefix.
  static bool isChunkFrame(String frame) => frame.startsWith('$prefix|');

  /// Computes the lowercase hex SHA-256 integrity prefix for [fullText].
  static String computeIntegrityHex(String fullText) {
    final fullHex = computeSha256Hex(utf8.encode(fullText));
    return fullHex.substring(0, integrityPrefixLength);
  }

  /// Encodes [text] into one unchunked frame (if it fits in [maxChunkBytes])
  /// or multiple `CDT1|...` chunks strictly fitting `<= maxChunkBytes` UTF-8 bytes
  /// without splitting Unicode characters or emoji clusters.
  static EncodedTextMessage encodeMessage(
    String text, {
    int maxChunkBytes = defaultEncryptedChunkBytes,
    int maxTotalChunks = defaultMaxTotalChunks,
    String? messageId,
  }) {
    if (text.isEmpty) {
      throw ArgumentError.value(text, 'text', 'Text must not be empty.');
    }
    if (maxTotalChunks < 2 || maxTotalChunks > 999) {
      throw ArgumentError.value(
        maxTotalChunks,
        'maxTotalChunks',
        'Must be in 2..999.',
      );
    }

    final fullUtf8Len = utf8.encode(text).length;
    if (fullUtf8Len <= maxChunkBytes && !isChunkFrame(text)) {
      return EncodedTextMessage(
        frames: List<String>.unmodifiable(<String>[text]),
        isChunked: false,
        messageId: null,
        totalUtf8Bytes: fullUtf8Len,
        integrityHashHex: null,
      );
    }

    if (ProfileShareCodec.isProfileShareFrame(text)) {
      throw const TextChunkFormatException(
        'Profile-sharing frames (CDUP) must fit in a single frame and cannot be chunked.',
      );
    }

    final resolvedId = _resolveMessageId(messageId);
    final integrityHex = computeIntegrityHex(text);
    final units = _splitIntoAtomicClusters(
      text,
      maxChunkBytes: maxChunkBytes,
      maxTotalChunks: maxTotalChunks,
      resolvedId: resolvedId,
      integrityHex: integrityHex,
    );

    // Converge total-chunk digit width (`1..3` digits) so every chunk frame is
    // guaranteed <= maxChunkBytes after formatting `<index>/<total>`.
    int assumedTotalDigits = 1;
    late List<String> slices;
    while (true) {
      slices = _partitionClustersIntoSlices(
        units,
        maxChunkBytes: maxChunkBytes,
        messageId: resolvedId,
        integrityHex: integrityHex,
        assumedTotalDigits: assumedTotalDigits,
      );
      if (slices.length > maxTotalChunks) {
        throw GgwavePayloadTooLargeException(
          'Message requires ${slices.length} ChirpText chunks (max $maxTotalChunks).',
        );
      }
      final neededDigits = slices.length.toString().length;
      if (neededDigits <= assumedTotalDigits) {
        break;
      }
      assumedTotalDigits = neededDigits;
    }

    // If a short literal message starts with the reserved CDT1| prefix and fits
    // in 1 slice, split cleanly across 2 slices so CDT1 framing stays valid.
    if (slices.length == 1 && units.length >= 2) {
      final mid = units.length ~/ 2;
      slices = <String>[
        units.sublist(0, mid).join(),
        units.sublist(mid).join(),
      ];
    }
    final total = slices.length;
    if (total < 2) {
      throw const TextChunkFormatException(
        'Chunked encoding requires at least 2 chunks.',
      );
    }

    final frames = <String>[];
    for (int i = 0; i < total; i++) {
      final frame = _formatChunkFrame(
        messageId: resolvedId,
        chunkIndex: i,
        totalChunks: total,
        integrityHashHex: integrityHex,
        textSlice: slices[i],
      );
      final encodedLen = utf8.encode(frame).length;
      if (encodedLen > maxChunkBytes) {
        throw StateError(
          'Internal chunking overflow: frame $i encoded to $encodedLen B > $maxChunkBytes B.',
        );
      }
      frames.add(frame);
    }

    return EncodedTextMessage(
      frames: List<String>.unmodifiable(frames),
      isChunked: true,
      messageId: resolvedId,
      totalUtf8Bytes: fullUtf8Len,
      integrityHashHex: integrityHex,
    );
  }

  /// Parses and validates a `CDT1|<id>|<index>/<total>|<hash8>|<slice>|` wire frame.
  static ParsedTextChunk parseChunkFrame(
    String wireFrame, {
    int maxTotalChunks = 999,
  }) {
    if (!isChunkFrame(wireFrame)) {
      throw const TextChunkFormatException('Missing CDT1| chunk prefix.');
    }
    if (!wireFrame.endsWith('|')) {
      throw const TextChunkFormatException(
        'Truncated CDT1 chunk frame (missing trailing delimiter).',
      );
    }

    final p0 = wireFrame.indexOf('|'); // after CDT1
    final p1 = wireFrame.indexOf('|', p0 + 1); // after messageId
    final p2 = p1 >= 0 ? wireFrame.indexOf('|', p1 + 1) : -1; // after index/total
    final p3 = p2 >= 0 ? wireFrame.indexOf('|', p2 + 1) : -1; // after hash8
    final lastPipe = wireFrame.length - 1;
    if (p1 < 0 || p2 < 0 || p3 < 0 || p3 >= lastPipe) {
      throw const TextChunkFormatException('Malformed CDT1 chunk header fields.');
    }

    final msgId = wireFrame.substring(p0 + 1, p1);
    if (msgId.length < 4 ||
        msgId.length > 16 ||
        !_hexPattern.hasMatch(msgId)) {
      throw TextChunkFormatException('Invalid chunk messageId "$msgId".');
    }

    final seqPart = wireFrame.substring(p1 + 1, p2);
    final slash = seqPart.indexOf('/');
    if (slash <= 0 || slash >= seqPart.length - 1) {
      throw TextChunkFormatException('Invalid chunk index/total "$seqPart".');
    }
    final indexStr = seqPart.substring(0, slash);
    final totalStr = seqPart.substring(slash + 1);
    final chunkIndex = int.tryParse(indexStr);
    final totalChunks = int.tryParse(totalStr);
    if (chunkIndex == null ||
        totalChunks == null ||
        indexStr != '$chunkIndex' ||
        totalStr != '$totalChunks') {
      throw TextChunkFormatException('Non-canonical chunk sequence "$seqPart".');
    }
    if (totalChunks < 2 || totalChunks > maxTotalChunks) {
      throw TextChunkFormatException(
        'totalChunks=$totalChunks out of allowed range 2..$maxTotalChunks.',
      );
    }
    if (chunkIndex < 0 || chunkIndex >= totalChunks) {
      throw TextChunkFormatException(
        'chunkIndex=$chunkIndex out of range 0..${totalChunks - 1}.',
      );
    }

    final hashHex = wireFrame.substring(p2 + 1, p3).toLowerCase();
    if (hashHex.length != integrityPrefixLength ||
        !_hexPattern.hasMatch(hashHex)) {
      throw TextChunkFormatException(
        'Invalid chunk integrity hash "$hashHex".',
      );
    }

    final slice = wireFrame.substring(p3 + 1, lastPipe);
    if (slice.isEmpty) {
      throw const TextChunkFormatException('Chunk text slice must not be empty.');
    }

    return ParsedTextChunk(
      messageId: msgId.toUpperCase(),
      chunkIndex: chunkIndex,
      totalChunks: totalChunks,
      integrityHashHex: hashHex,
      textSlice: slice,
      wireFrame: wireFrame,
    );
  }

  static String _resolveMessageId(String? requested) {
    if (requested != null) {
      final norm = requested.trim().toUpperCase();
      if (norm.length < 4 || norm.length > 16 || !_hexPattern.hasMatch(norm)) {
        throw ArgumentError.value(
          requested,
          'messageId',
          'Must be 4..16 hex characters.',
        );
      }
      return norm;
    }
    final bytes = ChirpCryptoUtils.randomBytes(defaultMessageIdHexLength ~/ 2);
    return bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join();
  }

  static String _formatChunkFrame({
    required String messageId,
    required int chunkIndex,
    required int totalChunks,
    required String integrityHashHex,
    required String textSlice,
  }) {
    return '$prefix|$messageId|$chunkIndex/$totalChunks|$integrityHashHex|$textSlice|';
  }

  static int _headerBytesFor({
    required String messageId,
    required int chunkIndex,
    required int totalDigits,
    required String integrityHashHex,
  }) {
    // "CDT1|" + msgId + "|" + idx + "/" + total + "|" + hash8 + "|" + trailing "|"
    final len =
        prefix.length +
        1 +
        messageId.length +
        1 +
        chunkIndex.toString().length +
        1 +
        totalDigits +
        1 +
        integrityHashHex.length +
        1 +
        1;
    return len; // ASCII-only header: character count == UTF-8 byte count.
  }

  /// Splits [text] into user-perceived extended grapheme/emoji units using code
  /// points (`runes`) so multi-byte UTF-8, surrogate pairs, variation selectors,
  /// skin tones, regional flags, combining marks, and ZWJ emoji clusters stay
  /// intact unless a single cluster exceeds one chunk's maximum payload budget.
  static List<String> _splitIntoAtomicClusters(
    String text, {
    required int maxChunkBytes,
    required int maxTotalChunks,
    required String resolvedId,
    required String integrityHex,
  }) {
    final codePoints = text.runes.toList(growable: false);
    final rawClusters = <String>[];

    int i = 0;
    while (i < codePoints.length) {
      final buf = StringBuffer()..writeCharCode(codePoints[i]);
      final first = codePoints[i];
      i++;

      // Keep regional-indicator pairs (2 flags) together.
      if (_isRegionalIndicator(first) &&
          i < codePoints.length &&
          _isRegionalIndicator(codePoints[i])) {
        buf.writeCharCode(codePoints[i]);
        i++;
      }

      // Consume trailing extenders (combining marks, skin tones, VS15/16, tags, keycap)
      // and ZWJ-joined emoji sequences.
      while (i < codePoints.length) {
        final next = codePoints[i];
        if (next == 0x200D && i + 1 < codePoints.length) {
          // Zero-width joiner followed by next emoji/character in cluster.
          buf.writeCharCode(next);
          i++;
          buf.writeCharCode(codePoints[i]);
          i++;
          continue;
        }
        if (_isClusterExtender(next)) {
          buf.writeCharCode(next);
          i++;
          continue;
        }
        break;
      }

      rawClusters.add(buf.toString());
    }

    final maxDigits = maxTotalChunks.toString().length;
    final minAllowedPayload =
        maxChunkBytes -
        _headerBytesFor(
          messageId: resolvedId,
          chunkIndex: maxTotalChunks - 1,
          totalDigits: maxDigits,
          integrityHashHex: integrityHex,
        );
    if (minAllowedPayload < 4) {
      throw ArgumentError.value(
        maxChunkBytes,
        'maxChunkBytes',
        'Chunk budget ($maxChunkBytes B) is too small for CDT1 chunk header.',
      );
    }

    final safeUnits = <String>[];
    for (final cluster in rawClusters) {
      if (utf8.encode(cluster).length <= minAllowedPayload) {
        safeUnits.add(cluster);
        continue;
      }
      // Rare ultra-long ZWJ sequence: fall back cleanly to code-point boundary.
      for (final cp in cluster.runes) {
        final ch = String.fromCharCode(cp);
        if (utf8.encode(ch).length > minAllowedPayload) {
          throw GgwavePayloadTooLargeException(
            'Single character exceeds max chunk payload ($minAllowedPayload B).',
          );
        }
        safeUnits.add(ch);
      }
    }
    return safeUnits;
  }

  static List<String> _partitionClustersIntoSlices(
    List<String> clusters, {
    required int maxChunkBytes,
    required String messageId,
    required String integrityHex,
    required int assumedTotalDigits,
  }) {
    final slices = <String>[];
    final current = StringBuffer();
    int currentBytes = 0;

    int chunkIndex = 0;
    int maxPayload =
        maxChunkBytes -
        _headerBytesFor(
          messageId: messageId,
          chunkIndex: chunkIndex,
          totalDigits: assumedTotalDigits,
          integrityHashHex: integrityHex,
        );
    if (maxPayload < 1) {
      throw GgwavePayloadTooLargeException(
        'Chunk budget ($maxChunkBytes B) cannot accommodate CDT1 header.',
      );
    }

    for (final cluster in clusters) {
      final clBytes = utf8.encode(cluster).length;
      if (clBytes > maxPayload) {
        throw GgwavePayloadTooLargeException(
          'Character cluster ($clBytes B) exceeds chunk payload budget ($maxPayload B).',
        );
      }
      if (currentBytes + clBytes > maxPayload) {
        slices.add(current.toString());
        current.clear();
        currentBytes = 0;
        chunkIndex++;
        maxPayload =
            maxChunkBytes -
            _headerBytesFor(
              messageId: messageId,
              chunkIndex: chunkIndex,
              totalDigits: assumedTotalDigits,
              integrityHashHex: integrityHex,
            );
        if (maxPayload < clBytes) {
          throw GgwavePayloadTooLargeException(
            'Remaining chunk payload ($maxPayload B) too small for character ($clBytes B).',
          );
        }
      }
      current.write(cluster);
      currentBytes += clBytes;
    }

    if (current.isNotEmpty) {
      slices.add(current.toString());
    }
    return slices;
  }

  static bool _isRegionalIndicator(int cp) => cp >= 0x1F1E6 && cp <= 0x1F1FF;

  static bool _isClusterExtender(int cp) {
    // Combining Diacritical Marks / Extended / Half Marks / ZWJ modifiers
    if (cp >= 0x0300 && cp <= 0x036F) return true;
    if (cp >= 0x1AB0 && cp <= 0x1AFF) return true;
    if (cp >= 0x1DC0 && cp <= 0x1DFF) return true;
    if (cp >= 0x20D0 && cp <= 0x20FF) return true; // includes keycap 0x20E3
    if (cp >= 0xFE00 && cp <= 0xFE0F) return true; // variation selectors
    if (cp >= 0xFE20 && cp <= 0xFE2F) return true;
    if (cp >= 0x1F3FB && cp <= 0x1F3FF) return true; // Fitzpatrick skin tones
    if (cp >= 0xE0020 && cp <= 0xE007F) return true; // emoji tag sequences
    if (cp == 0x200D) return true; // trailing ZWJ fallback
    return false;
  }
}

class _PendingTextMessageBuffer {
  _PendingTextMessageBuffer({
    required this.senderKey,
    required this.messageId,
    required this.totalChunks,
    required this.integrityHashHex,
    required this.createdAtUtc,
  }) : slices = List<String?>.filled(totalChunks, null),
       lastUpdatedAtUtc = createdAtUtc;

  final String senderKey;
  final String messageId;
  final int totalChunks;
  final String integrityHashHex;
  final DateTime createdAtUtc;
  DateTime lastUpdatedAtUtc;
  final List<String?> slices;
  int receivedCount = 0;

  bool get isComplete => receivedCount == totalChunks;
}

/// Stateful reassembler for `CDT1|...` chunked ChirpText frames supporting:
/// - transparent pass-through of legacy short messages and `CDUP|` profile frames,
/// - out-of-order and duplicate chunk handling,
/// - metadata/hash consistency checking + end-to-end SHA-256 verification, and
/// - automatic TTL cleanup of expired incomplete buffers.
class TextChunkReassembler {
  TextChunkReassembler({
    this.incompleteTtl = const Duration(seconds: 90),
    this.completedHistoryTtl = const Duration(seconds: 120),
    this.maxPendingMessages = 32,
    this.maxTotalChunks = TextChunkingCodec.defaultMaxTotalChunks,
    DateTime Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().toUtc()) {
    if (incompleteTtl <= Duration.zero) {
      throw ArgumentError.value(
        incompleteTtl,
        'incompleteTtl',
        'Must be positive.',
      );
    }
    if (completedHistoryTtl <= Duration.zero) {
      throw ArgumentError.value(
        completedHistoryTtl,
        'completedHistoryTtl',
        'Must be positive.',
      );
    }
    if (maxPendingMessages < 1) {
      throw ArgumentError.value(
        maxPendingMessages,
        'maxPendingMessages',
        'Must be >= 1.',
      );
    }
  }

  final Duration incompleteTtl;
  final Duration completedHistoryTtl;
  final int maxPendingMessages;
  final int maxTotalChunks;
  final DateTime Function() _clock;

  final LinkedHashMap<String, _PendingTextMessageBuffer> _pending =
      LinkedHashMap<String, _PendingTextMessageBuffer>();
  final LinkedHashMap<String, ({String hashHex, int totalChunks, DateTime completedAtUtc})>
  _recentlyCompleted =
      LinkedHashMap<String, ({String hashHex, int totalChunks, DateTime completedAtUtc})>();
  final List<ExpiredIncompleteTextMessage> _expiredHistory =
      <ExpiredIncompleteTextMessage>[];

  int get pendingMessageCount => _pending.length;

  List<ExpiredIncompleteTextMessage> get expiredHistory =>
      List<ExpiredIncompleteTextMessage>.unmodifiable(_expiredHistory);

  /// Purges incomplete buffers older than [incompleteTtl] (and stale completed
  /// deduplication entries older than [completedHistoryTtl]).
  List<ExpiredIncompleteTextMessage> purgeExpired({DateTime? now}) {
    final cutoffNow = (now ?? _clock()).toUtc();
    final expiredNow = <ExpiredIncompleteTextMessage>[];

    final pendingKeys = List<String>.from(_pending.keys);
    for (final key in pendingKeys) {
      final entry = _pending[key]!;
      if (cutoffNow.difference(entry.lastUpdatedAtUtc) >= incompleteTtl) {
        _pending.remove(key);
        final summary = ExpiredIncompleteTextMessage(
          senderKey: entry.senderKey,
          messageId: entry.messageId,
          receivedChunks: entry.receivedCount,
          totalChunks: entry.totalChunks,
          createdAtUtc: entry.createdAtUtc,
          lastUpdatedAtUtc: entry.lastUpdatedAtUtc,
        );
        expiredNow.add(summary);
        _expiredHistory.add(summary);
        while (_expiredHistory.length > 64) {
          _expiredHistory.removeAt(0);
        }
      }
    }

    final completedKeys = List<String>.from(_recentlyCompleted.keys);
    for (final key in completedKeys) {
      final entry = _recentlyCompleted[key]!;
      if (cutoffNow.difference(entry.completedAtUtc) >= completedHistoryTtl) {
        _recentlyCompleted.remove(key);
      }
    }

    return expiredNow;
  }

  /// Processes one decoded ChirpText frame (plaintext after any `CD2:` decryption).
  TextReassemblyResult ingest(
    String frame, {
    String senderKey = 'default',
    DateTime? now,
  }) {
    final currentTime = (now ?? _clock()).toUtc();
    final expired = purgeExpired(now: currentTime);

    if (!TextChunkingCodec.isChunkFrame(frame)) {
      return TextReassemblyResult(
        status: TextReassemblyStatus.passthrough,
        assembledText: frame,
        receivedChunks: 1,
        totalChunks: 1,
        expiredMessages: expired,
      );
    }

    final ParsedTextChunk parsed;
    try {
      parsed = TextChunkingCodec.parseChunkFrame(
        frame,
        maxTotalChunks: maxTotalChunks,
      );
    } on TextChunkFormatException catch (e) {
      return TextReassemblyResult(
        status: TextReassemblyStatus.rejected,
        errorMessage: e.message,
        expiredMessages: expired,
      );
    }

    final compositeKey = '$senderKey::${parsed.messageId}';

    final doneBefore = _recentlyCompleted[compositeKey];
    if (doneBefore != null) {
      if (doneBefore.hashHex == parsed.integrityHashHex &&
          doneBefore.totalChunks == parsed.totalChunks) {
        return TextReassemblyResult(
          status: TextReassemblyStatus.duplicate,
          messageId: parsed.messageId,
          receivedChunks: parsed.totalChunks,
          totalChunks: parsed.totalChunks,
          integrityHashHex: parsed.integrityHashHex,
          expiredMessages: expired,
        );
      }
      // Different hash/total reusing an active recent messageId: reject collision.
      return TextReassemblyResult(
        status: TextReassemblyStatus.rejected,
        messageId: parsed.messageId,
        errorMessage:
            'Inconsistent chunk metadata for recently completed message ${parsed.messageId}.',
        expiredMessages: expired,
      );
    }

    var buf = _pending[compositeKey];
    if (buf == null) {
      while (_pending.length >= maxPendingMessages) {
        final oldestKey = _pending.keys.first;
        final evicted = _pending.remove(oldestKey)!;
        final summary = ExpiredIncompleteTextMessage(
          senderKey: evicted.senderKey,
          messageId: evicted.messageId,
          receivedChunks: evicted.receivedCount,
          totalChunks: evicted.totalChunks,
          createdAtUtc: evicted.createdAtUtc,
          lastUpdatedAtUtc: evicted.lastUpdatedAtUtc,
        );
        expired.add(summary);
        _expiredHistory.add(summary);
      }
      buf = _PendingTextMessageBuffer(
        senderKey: senderKey,
        messageId: parsed.messageId,
        totalChunks: parsed.totalChunks,
        integrityHashHex: parsed.integrityHashHex,
        createdAtUtc: currentTime,
      );
      _pending[compositeKey] = buf;
    } else {
      if (buf.totalChunks != parsed.totalChunks ||
          buf.integrityHashHex != parsed.integrityHashHex) {
        _pending.remove(compositeKey);
        return TextReassemblyResult(
          status: TextReassemblyStatus.rejected,
          messageId: parsed.messageId,
          errorMessage:
              'Inconsistent chunk metadata for message ${parsed.messageId}: '
              'expected ${buf.totalChunks} chunks/${buf.integrityHashHex}, '
              'got ${parsed.totalChunks}/${parsed.integrityHashHex}.',
          expiredMessages: expired,
        );
      }
    }

    final existingSlice = buf.slices[parsed.chunkIndex];
    if (existingSlice != null) {
      if (existingSlice != parsed.textSlice) {
        _pending.remove(compositeKey);
        return TextReassemblyResult(
          status: TextReassemblyStatus.rejected,
          messageId: parsed.messageId,
          errorMessage:
              'Conflicting duplicate payload at chunk ${parsed.chunkIndex} for message ${parsed.messageId}.',
          expiredMessages: expired,
        );
      }
      buf.lastUpdatedAtUtc = currentTime;
      return TextReassemblyResult(
        status: TextReassemblyStatus.duplicate,
        messageId: parsed.messageId,
        receivedChunks: buf.receivedCount,
        totalChunks: buf.totalChunks,
        integrityHashHex: buf.integrityHashHex,
        expiredMessages: expired,
      );
    }

    buf.slices[parsed.chunkIndex] = parsed.textSlice;
    buf.receivedCount++;
    buf.lastUpdatedAtUtc = currentTime;

    if (!buf.isComplete) {
      return TextReassemblyResult(
        status: TextReassemblyStatus.incomplete,
        messageId: parsed.messageId,
        receivedChunks: buf.receivedCount,
        totalChunks: buf.totalChunks,
        chunkIndex: parsed.chunkIndex,
        integrityHashHex: buf.integrityHashHex,
        expiredMessages: expired,
      );
    }

    _pending.remove(compositeKey);
    final combined = StringBuffer();
    for (int i = 0; i < buf.totalChunks; i++) {
      combined.write(buf.slices[i]!);
    }
    final assembled = combined.toString();
    final computedHash = TextChunkingCodec.computeIntegrityHex(assembled);
    if (computedHash != buf.integrityHashHex) {
      return TextReassemblyResult(
        status: TextReassemblyStatus.rejected,
        messageId: parsed.messageId,
        integrityHashHex: buf.integrityHashHex,
        errorMessage:
            'Reassembled SHA-256 mismatch for message ${parsed.messageId}: '
            'computed $computedHash != expected ${buf.integrityHashHex}.',
        expiredMessages: expired,
      );
    }

    _recentlyCompleted[compositeKey] = (
      hashHex: buf.integrityHashHex,
      totalChunks: buf.totalChunks,
      completedAtUtc: currentTime,
    );
    while (_recentlyCompleted.length > 64) {
      _recentlyCompleted.remove(_recentlyCompleted.keys.first);
    }

    return TextReassemblyResult(
      status: TextReassemblyStatus.completed,
      messageId: parsed.messageId,
      assembledText: assembled,
      receivedChunks: buf.totalChunks,
      totalChunks: buf.totalChunks,
      chunkIndex: parsed.chunkIndex,
      integrityHashHex: buf.integrityHashHex,
      expiredMessages: expired,
    );
  }

  /// Clears all active pending and completed deduplication state.
  void clear() {
    _pending.clear();
    _recentlyCompleted.clear();
    _expiredHistory.clear();
  }
}
