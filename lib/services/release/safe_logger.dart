import 'dart:collection';

import 'package:flutter/foundation.dart';

/// Sanitizes application logs and diagnostic strings so private keys,
/// session keys, pairing bundles, passwords, or raw file payloads never leak.
class ChirpLogSanitizer {
  const ChirpLogSanitizer._();

  static final RegExp _pairingCodePattern = RegExp(
    r'CDP2:[A-Za-z0-9_-]{8,}',
    caseSensitive: false,
  );
  static final RegExp _encryptedFramePattern = RegExp(
    r'\b(ENC1|CDX2):[A-Za-z0-9_+=/:-]{8,}',
    caseSensitive: false,
  );
  static final RegExp _labeledSecretPattern = RegExp(
    r'(privateKey|sessionKey|masterKey|rootKey|sharedSecret|secretKey|passphrase|password|fileContent|plaintext|rawBytes)\s*[:=]\s*([^\s,;\]\}]+|"[^"]*"|\x27[^\x27]*\x27)',
    caseSensitive: false,
  );
  static final RegExp _longHexAfterSecretLabel = RegExp(
    r'(key|secret|token|cipher)\s*[:=]\s*[0-9a-fA-F]{32,}',
    caseSensitive: false,
  );

  /// Redacts potential cryptographic secrets, pairing bundles, or raw content markers.
  static String redactText(String input) {
    var out = input;
    out = out.replaceAll(_pairingCodePattern, 'CDP2:[REDACTED]');
    out = out.replaceAllMapped(
      _encryptedFramePattern,
      (m) => '${m.group(1)}:[REDACTED]',
    );
    out = out.replaceAllMapped(
      _labeledSecretPattern,
      (m) => '${m.group(1)}=[REDACTED]',
    );
    out = out.replaceAllMapped(
      _longHexAfterSecretLabel,
      (m) => '${m.group(1)}=[REDACTED]',
    );
    return out;
  }

  static final RegExp _redactedMarker = RegExp(
    r'(?:(?::=|[:=])\s*|(?<=:))\[REDACTED\]',
  );

  /// Checks whether [text] appears to contain an unredacted pairing token or labeled secret.
  static bool containsPotentialSecret(String text) {
    final withoutRedacted = text
        .replaceAll(_redactedMarker, '')
        .replaceAll('[REDACTED]', '');
    return _pairingCodePattern.hasMatch(withoutRedacted) ||
        _encryptedFramePattern.hasMatch(withoutRedacted) ||
        _labeledSecretPattern.hasMatch(withoutRedacted) ||
        _longHexAfterSecretLabel.hasMatch(withoutRedacted);
  }

  /// Recursively sanitizes string values inside a structured diagnostic/log map.
  static Map<String, Object?> sanitizeMap(Map<String, Object?> raw) {
    final out = <String, Object?>{};
    const blockedKeys = <String>{
      'privateKey',
      'publicKey',
      'sessionKey',
      'masterKey',
      'rootKey',
      'sharedSecret',
      'pairingBundle',
      'fileBytes',
      'fileContent',
      'plaintext',
      'rawBytes',
    };
    for (final entry in raw.entries) {
      if (blockedKeys.contains(entry.key)) {
        continue;
      }
      final v = entry.value;
      if (v is String) {
        out[entry.key] = redactText(v);
      } else if (v is Map<String, Object?>) {
        out[entry.key] = sanitizeMap(v);
      } else {
        out[entry.key] = v;
      }
    }
    return out;
  }
}

enum SafeLogLevel { info, warning, error }

@immutable
class SafeLogEntry {
  const SafeLogEntry({
    required this.timestampUtc,
    required this.level,
    required this.category,
    required this.message,
  });

  final DateTime timestampUtc;
  final SafeLogLevel level;
  final String category;
  final String message;

  String formatLine() =>
      '[${timestampUtc.toIso8601String()}][${level.name.toUpperCase()}][$category] $message';
}

/// Bounded in-memory sanitized logger that strips secrets before recording.
class ChirpSafeLogger {
  ChirpSafeLogger({this.maxEntries = 200});

  final int maxEntries;
  final ListQueue<SafeLogEntry> _entries = ListQueue<SafeLogEntry>();

  List<SafeLogEntry> get entries => List<SafeLogEntry>.unmodifiable(_entries);

  void log(SafeLogLevel level, String category, String message) {
    final sanitizedCategory = ChirpLogSanitizer.redactText(category);
    final sanitizedMessage = ChirpLogSanitizer.redactText(message);
    if (_entries.length >= maxEntries) {
      _entries.removeFirst();
    }
    _entries.addLast(
      SafeLogEntry(
        timestampUtc: DateTime.now().toUtc(),
        level: level,
        category: sanitizedCategory,
        message: sanitizedMessage,
      ),
    );
  }

  void info(String category, String message) =>
      log(SafeLogLevel.info, category, message);

  void warning(String category, String message) =>
      log(SafeLogLevel.warning, category, message);

  void error(String category, String message) =>
      log(SafeLogLevel.error, category, message);

  void clear() => _entries.clear();
}
