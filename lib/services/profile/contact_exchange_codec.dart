import 'dart:convert';
import 'dart:io' show Directory, File, Platform;

import 'package:flutter/foundation.dart';

import 'user_profile_service.dart';

/// Validated contact card metadata exchanged over ChirpDrop's encrypted channel.
///
/// Strictly excludes local avatar paths and all cryptographic device keys or
/// pairing trust material.
class ContactCardPayload {
  const ContactCardPayload({
    required this.chirpDropId,
    required this.displayName,
    this.about = '',
  });

  factory ContactCardPayload.fromProfile(UserProfileRecord profile) {
    return ContactCardPayload(
      chirpDropId: profile.chirpDropId,
      displayName: profile.displayName,
      about: profile.about,
    );
  }

  final String chirpDropId;
  final String displayName;
  final String about;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is ContactCardPayload &&
            other.chirpDropId == chirpDropId &&
            other.displayName == displayName &&
            other.about == about);
  }

  @override
  int get hashCode => Object.hash(chirpDropId, displayName, about);
}

/// Wire codec for exchangeable contact cards (`CDC1|1|<8-hex>|<name>|<about>`).
///
/// Kept distinct from [ProfileShareCodec] (`CDUP|1|...`) so silent verified peer
/// profile updates remain unaffected while contact cards support up to full
/// display-name (`40` UTF-8 bytes) and About (`96` UTF-8 bytes) limits.
abstract final class ContactCardCodec {
  static const String prefix = 'CDC1';
  static const int wireVersion = 1;

  /// `"CDC1|1|" (7) + 8-char compact ID (8) + "||" (2) + 40 B name + 96 B about.`
  static const int maxWireUtf8Bytes =
      7 +
      8 +
      2 +
      UserProfileValidator.maxDisplayNameUtf8Bytes +
      UserProfileValidator.maxAboutUtf8Bytes; // 153 B

  static bool isContactCardFrame(String plaintext) =>
      plaintext.startsWith('$prefix|');

  static String encodeProfile(UserProfileRecord profile) =>
      encode(ContactCardPayload.fromProfile(profile));

  /// Encodes and validates [payload] into a canonical `CDC1|1|...` wire string.
  static String encode(ContactCardPayload payload) {
    final compactId = ProfileShareCodec.compactHexId(payload.chirpDropId);
    final sanitizedName = UserProfileValidator.sanitizeDisplayNameOrNull(
      payload.displayName,
    );
    if (sanitizedName == null) {
      throw const FormatException('Contact display name cannot be empty.');
    }
    final sanitizedAbout = UserProfileValidator.sanitizeAbout(payload.about);
    final frame = '$prefix|$wireVersion|$compactId|$sanitizedName|$sanitizedAbout';
    if (utf8.encode(frame).length > maxWireUtf8Bytes) {
      throw const FormatException(
        'Contact card wire payload exceeded maximum UTF-8 byte limit.',
      );
    }
    return frame;
  }

  /// Strictly validates and parses an incoming `CDC1|1|...` wire string.
  ///
  /// Returns `null` for malformed, wrong-version, control-char, invalid-ID, or
  /// oversized payloads.
  static ContactCardPayload? tryParse(String raw) {
    if (raw.isEmpty || utf8.encode(raw).length > maxWireUtf8Bytes) {
      return null;
    }
    for (final rune in raw.runes) {
      if (rune < 0x20 || rune == 0x7F) {
        return null;
      }
    }
    final parts = raw.split('|');
    if (parts.length != 5) return null;
    if (parts[0] != prefix || parts[1] != '$wireVersion') return null;

    final normalizedId = ProfileShareCodec.normalizeChirpDropId(parts[2]);
    if (normalizedId == null) return null;

    final cleanedName = UserProfileValidator.stripUnsafeChars(parts[3]);
    if (cleanedName.isEmpty ||
        cleanedName.length > UserProfileValidator.maxDisplayNameChars ||
        utf8.encode(cleanedName).length >
            UserProfileValidator.maxDisplayNameUtf8Bytes) {
      return null;
    }

    final cleanedAbout = UserProfileValidator.stripUnsafeChars(parts[4]);
    if (cleanedAbout.length > UserProfileValidator.maxAboutChars ||
        utf8.encode(cleanedAbout).length >
            UserProfileValidator.maxAboutUtf8Bytes) {
      return null;
    }

    return ContactCardPayload(
      chirpDropId: normalizedId,
      displayName: cleanedName,
      about: cleanedAbout,
    );
  }
}

/// Locally saved address-book entry created from a received contact card.
///
/// Stored completely separate from cryptographic device trust (`PairedPeerRecord`)
/// and never carries pairing keys, verification flags, or trust credentials.
class SavedContactRecord {
  const SavedContactRecord({
    required this.chirpDropId,
    required this.displayName,
    required this.about,
    required this.savedAtUtc,
    this.sourcePairId,
  });

  final String chirpDropId;
  final String displayName;
  final String about;
  final DateTime savedAtUtc;

  /// Optional informational reference to the peer session that delivered it.
  /// Never confers cryptographic trust.
  final int? sourcePairId;

  SavedContactRecord copyWith({
    String? displayName,
    String? about,
    DateTime? savedAtUtc,
    int? sourcePairId,
    bool clearSourcePairId = false,
  }) {
    return SavedContactRecord(
      chirpDropId: chirpDropId,
      displayName: displayName ?? this.displayName,
      about: about ?? this.about,
      savedAtUtc: savedAtUtc ?? this.savedAtUtc,
      sourcePairId:
          clearSourcePairId ? null : (sourcePairId ?? this.sourcePairId),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'chirpDropId': chirpDropId,
    'displayName': displayName,
    'about': about,
    'savedAtUtc': savedAtUtc.toUtc().toIso8601String(),
    if (sourcePairId != null) 'sourcePairId': sourcePairId,
  };

  static SavedContactRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final rawId = raw['chirpDropId'];
    final rawName = raw['displayName'];
    final rawAbout = raw['about'];
    final rawSavedAt = raw['savedAtUtc'];
    final rawSourcePairId = raw['sourcePairId'];

    if (rawId is! String || rawName is! String) return null;
    final normalizedId = ProfileShareCodec.normalizeChirpDropId(rawId);
    final sanitizedName = UserProfileValidator.sanitizeDisplayNameOrNull(
      rawName,
    );
    if (normalizedId == null || sanitizedName == null) return null;

    final sanitizedAbout = UserProfileValidator.sanitizeAbout(
      rawAbout is String ? rawAbout : '',
    );
    final savedAt =
        rawSavedAt is String
            ? (DateTime.tryParse(rawSavedAt)?.toUtc() ??
                DateTime.now().toUtc())
            : DateTime.now().toUtc();
    final sourcePairId = rawSourcePairId is int ? rawSourcePairId : null;

    return SavedContactRecord(
      chirpDropId: normalizedId,
      displayName: sanitizedName,
      about: sanitizedAbout,
      savedAtUtc: savedAt,
      sourcePairId: sourcePairId,
    );
  }
}

/// Persistent non-privileged contact book stored in `chirpdrop_saved_contacts.json`.
///
/// Deduplicates records by normalized `CD-XXXX-XXXX` [chirpDropId] and never
/// creates, modifies, or relies on cryptographic device pairing records.
class ContactBookStore extends ChangeNotifier {
  ContactBookStore({
    Directory? storageDirectory,
    this.inMemoryOnly = false,
  }) : storageDirectory =
           storageDirectory ?? UserProfileStore.defaultStorageDirectory();

  static const String _fileName = 'chirpdrop_saved_contacts.json';
  static const int _schemaVersion = 1;

  final Directory storageDirectory;
  final bool inMemoryOnly;

  bool _initialized = false;
  final Map<String, SavedContactRecord> _contacts =
      <String, SavedContactRecord>{};
  Future<void> _persistChain = Future<void>.value();

  File get _contactsFile =>
      File('${storageDirectory.path}${Platform.pathSeparator}$_fileName');

  bool get isInitialized => _initialized;
  int get count => _contacts.length;

  /// Waits for any queued atomic disk writes to finish.
  Future<void> flushPersistence() => _persistChain;

  /// Returns all saved contacts sorted case-insensitively by display name.
  List<SavedContactRecord> get contacts {
    final list = _contacts.values.toList(growable: false)
      ..sort(_compareContacts);
    return List<SavedContactRecord>.unmodifiable(list);
  }

  static int _compareContacts(SavedContactRecord a, SavedContactRecord b) {
    final nameCmp = a.displayName.toLowerCase().compareTo(
      b.displayName.toLowerCase(),
    );
    if (nameCmp != 0) return nameCmp;
    return a.chirpDropId.compareTo(b.chirpDropId);
  }

  Future<void> initialize() async {
    if (_initialized) return;
    _contacts.clear();
    if (!inMemoryOnly) {
      await _loadFromDisk();
    }
    _initialized = true;
    notifyListeners();
  }

  Future<void> _loadFromDisk() async {
    try {
      final file = _contactsFile;
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      final List<Object?>? entries;
      if (decoded is Map && decoded['version'] == _schemaVersion) {
        final list = decoded['contacts'];
        entries = list is List ? list : null;
      } else if (decoded is List) {
        entries = decoded;
      } else {
        entries = null;
      }
      if (entries == null) return;
      for (final item in entries) {
        final parsed = SavedContactRecord.fromJson(item);
        if (parsed != null) {
          _contacts[parsed.chirpDropId] = parsed;
        }
      }
    } catch (_) {
      // Ignore corrupt local contact cache cleanly without breaking startup.
    }
  }

  SavedContactRecord? findByChirpDropId(String chirpDropId) {
    final normalized = ProfileShareCodec.normalizeChirpDropId(chirpDropId);
    if (normalized == null) return null;
    return _contacts[normalized];
  }

  bool contains(String chirpDropId) => findByChirpDropId(chirpDropId) != null;

  /// Adds or updates a saved contact from a validated [ContactCardPayload].
  ///
  /// Deduplicates by normalized [payload.chirpDropId] and never touches
  /// `OfflinePairingManager` or device trust.
  Future<SavedContactRecord> upsertFromPayload(
    ContactCardPayload payload, {
    int? sourcePairId,
    DateTime? savedAtUtc,
  }) async {
    return saveContact(
      chirpDropId: payload.chirpDropId,
      displayName: payload.displayName,
      about: payload.about,
      sourcePairId: sourcePairId,
      savedAtUtc: savedAtUtc,
    );
  }

  /// Adds a new contact or updates an existing entry with matching normalized
  /// [chirpDropId].
  Future<SavedContactRecord> saveContact({
    required String chirpDropId,
    required String displayName,
    String about = '',
    int? sourcePairId,
    DateTime? savedAtUtc,
  }) async {
    await initialize();
    final normalizedId = ProfileShareCodec.normalizeChirpDropId(chirpDropId);
    if (normalizedId == null) {
      throw FormatException('Invalid ChirpDrop ID "$chirpDropId".');
    }
    final sanitizedName = UserProfileValidator.sanitizeDisplayNameOrNull(
      displayName,
    );
    if (sanitizedName == null) {
      throw const FormatException('Contact display name cannot be empty.');
    }
    final sanitizedAbout = UserProfileValidator.sanitizeAbout(about);
    final existing = _contacts[normalizedId];
    final record = SavedContactRecord(
      chirpDropId: normalizedId,
      displayName: sanitizedName,
      about: sanitizedAbout,
      savedAtUtc: (savedAtUtc ?? DateTime.now()).toUtc(),
      sourcePairId: sourcePairId ?? existing?.sourcePairId,
    );
    _contacts[normalizedId] = record;
    notifyListeners();
    await _persist();
    return record;
  }

  /// Updates an existing saved contact identified by normalized [chirpDropId].
  /// Returns `null` if no matching contact exists.
  Future<SavedContactRecord?> updateContact({
    required String chirpDropId,
    required String displayName,
    String? about,
    int? sourcePairId,
    DateTime? savedAtUtc,
  }) async {
    await initialize();
    final normalizedId = ProfileShareCodec.normalizeChirpDropId(chirpDropId);
    if (normalizedId == null) return null;
    final existing = _contacts[normalizedId];
    if (existing == null) return null;

    final sanitizedName = UserProfileValidator.sanitizeDisplayNameOrNull(
      displayName,
    );
    if (sanitizedName == null) {
      throw const FormatException('Contact display name cannot be empty.');
    }
    final updated = existing.copyWith(
      displayName: sanitizedName,
      about:
          about != null ? UserProfileValidator.sanitizeAbout(about) : null,
      sourcePairId: sourcePairId,
      savedAtUtc: (savedAtUtc ?? DateTime.now()).toUtc(),
    );
    _contacts[normalizedId] = updated;
    notifyListeners();
    await _persist();
    return updated;
  }

  /// Deletes the saved contact with matching normalized [chirpDropId].
  /// Returns `true` if a record existed and was removed.
  Future<bool> deleteContact(String chirpDropId) async {
    await initialize();
    final normalizedId = ProfileShareCodec.normalizeChirpDropId(chirpDropId);
    if (normalizedId == null) return false;
    final removed = _contacts.remove(normalizedId);
    if (removed == null) return false;
    notifyListeners();
    await _persist();
    return true;
  }

  /// Searches saved contacts case-insensitively by display name, ChirpDrop ID,
  /// or About text.
  List<SavedContactRecord> search(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return contacts;
    final compactQuery = q.replaceAll('-', '');
    final matches = _contacts.values
        .where((c) {
          final idLower = c.chirpDropId.toLowerCase();
          final compactIdLower = idLower.replaceAll('-', '');
          return c.displayName.toLowerCase().contains(q) ||
              idLower.contains(q) ||
              (compactQuery.isNotEmpty &&
                  compactIdLower.contains(compactQuery)) ||
              c.about.toLowerCase().contains(q);
        })
        .toList(growable: false)
      ..sort(_compareContacts);
    return List<SavedContactRecord>.unmodifiable(matches);
  }

  /// Removes all saved contacts from memory and disk.
  Future<void> clearAll() async {
    await initialize();
    if (_contacts.isEmpty) return;
    _contacts.clear();
    notifyListeners();
    await _persist();
  }

  Future<void> _persist() {
    if (inMemoryOnly) return Future<void>.value();
    final snapshot = jsonEncode(<String, Object?>{
      'version': _schemaVersion,
      'contacts': contacts.map((c) => c.toJson()).toList(growable: false),
    });
    final next = _persistChain.then((_) async {
      await storageDirectory.create(recursive: true);
      final target = _contactsFile;
      final tmp = File('${target.path}.tmp');
      await tmp.writeAsString(snapshot, flush: true);
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
    });
    _persistChain = next.catchError((_) {});
    return next;
  }
}
