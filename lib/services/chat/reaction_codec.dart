import 'dart:convert';

import '../security/encrypted_packet_codec.dart';

/// Validated reaction payload targeting a cross-device [protocolMessageKey].
///
/// When [emoji] is `null`, this represents a reaction removal (`'-'` on wire).
class MessageReactionPayload {
  const MessageReactionPayload({
    required this.protocolMessageKey,
    this.emoji,
  });

  /// Cross-device key (`g:<epoch>:<direction>:<counter>` or `f:<16-hex>`).
  final String protocolMessageKey;

  /// One of [MessageReactionCodec.supportedEmojis], or `null` for removal.
  final String? emoji;

  bool get isRemoval => emoji == null;

  String get wireValue => emoji ?? MessageReactionCodec.clearToken;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is MessageReactionPayload &&
            other.protocolMessageKey == protocolMessageKey &&
            other.emoji == emoji);
  }

  @override
  int get hashCode => Object.hash(protocolMessageKey, emoji);
}

/// Wire codec for encrypted emoji message reactions (`CDR1|1|<key>|<emojiOrClear>`).
///
/// Always fits strictly inside [EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes]
/// (`71` UTF-8 bytes) for single-frame `CD2:` encrypted transmission, and never
/// accepts local `ChatMessage.id` values as target identifiers.
abstract final class MessageReactionCodec {
  static const String prefix = 'CDR1';
  static const int wireVersion = 1;
  static const String clearToken = '-';

  static const int maxWireUtf8Bytes =
      EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes; // 71 B

  /// Strict emoji allowlist supported across ChirpDrop 2.0 UI and transport.
  static const List<String> supportedEmojis = <String>[
    '👍',
    '❤️',
    '😂',
    '😮',
    '😢',
    '🔥',
  ];

  static final Set<String> _supportedEmojiSet = Set<String>.unmodifiable(
    supportedEmojis,
  );

  static final RegExp _ggwaveKeyPattern = RegExp(
    r'^g:([0-9]{1,10}):(1|2):([1-9][0-9]{0,14})$',
  );
  static final RegExp _fileKeyPattern = RegExp(r'^f:[0-9a-f]{16}$');

  static bool isReactionFrame(String plaintext) =>
      plaintext.startsWith('$prefix|');

  static bool isSupportedEmoji(String? emoji) =>
      emoji != null && _supportedEmojiSet.contains(emoji);

  /// Validates that [key] is a canonical `g:<epoch>:<dir>:<counter>` or
  /// `f:<16-lowercase-hex>` protocol identifier (never a local `ChatMessage.id`).
  static bool isValidProtocolMessageKey(String key) {
    if (key.isEmpty || key.contains('|')) return false;
    if (_fileKeyPattern.hasMatch(key)) {
      return true;
    }
    final match = _ggwaveKeyPattern.firstMatch(key);
    if (match == null) return false;
    final epochStr = match.group(1)!;
    final counterStr = match.group(3)!;
    final epoch = int.tryParse(epochStr);
    final counter = int.tryParse(counterStr);
    if (epoch == null || counter == null) return false;
    // Canonical decimal without leading zeroes (`0` allowed only as single `'0'`).
    if (epoch.toString() != epochStr || counter.toString() != counterStr) {
      return false;
    }
    if (epoch < 0 || epoch > 0xFFFFFFFF) return false;
    if (counter <= 0 || counter > EncryptedPacketCodec.maxUint48) return false;
    return true;
  }

  /// Encodes a reaction add/change ([emoji] in [supportedEmojis]) or removal
  /// ([emoji] `null` or `'-'`) targeting [protocolMessageKey].
  static String encodeReaction({
    required String protocolMessageKey,
    String? emoji,
  }) {
    final normalizedEmoji = emoji == clearToken ? null : emoji;
    return encode(
      MessageReactionPayload(
        protocolMessageKey: protocolMessageKey,
        emoji: normalizedEmoji,
      ),
    );
  }

  /// Encodes and validates [payload] into a `CDR1|1|<key>|<emojiOrClear>` string.
  static String encode(MessageReactionPayload payload) {
    if (!isValidProtocolMessageKey(payload.protocolMessageKey)) {
      throw FormatException(
        'Invalid protocolMessageKey "${payload.protocolMessageKey}".',
      );
    }
    final emoji = payload.emoji;
    if (emoji != null && !isSupportedEmoji(emoji)) {
      throw FormatException('Unsupported reaction emoji "$emoji".');
    }
    final frame =
        '$prefix|$wireVersion|${payload.protocolMessageKey}|${payload.wireValue}';
    final utf8Length = utf8.encode(frame).length;
    if (utf8Length > maxWireUtf8Bytes) {
      throw FormatException(
        'Encoded reaction frame ($utf8Length B) exceeded $maxWireUtf8Bytes-byte limit.',
      );
    }
    return frame;
  }

  /// Strictly validates and parses an incoming `CDR1|1|...` wire string.
  ///
  /// Returns `null` for malformed, wrong-version, control-character, invalid-key,
  /// unsupported-emoji, or oversized payloads.
  static MessageReactionPayload? tryParse(String raw) {
    if (raw.isEmpty || utf8.encode(raw).length > maxWireUtf8Bytes) {
      return null;
    }
    for (final rune in raw.runes) {
      if (rune < 0x20 || rune == 0x7F) {
        return null;
      }
    }
    final parts = raw.split('|');
    if (parts.length != 4) return null;
    if (parts[0] != prefix || parts[1] != '$wireVersion') return null;

    final key = parts[2];
    if (!isValidProtocolMessageKey(key)) return null;

    final value = parts[3];
    if (value == clearToken) {
      return MessageReactionPayload(protocolMessageKey: key, emoji: null);
    }
    if (!isSupportedEmoji(value)) {
      return null;
    }
    return MessageReactionPayload(protocolMessageKey: key, emoji: value);
  }
}
