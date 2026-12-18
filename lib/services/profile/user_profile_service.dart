import 'dart:convert';
import 'dart:io' show Directory, File, FileSystemException, Platform;

import 'package:flutter/foundation.dart';

import '../attachment_picker.dart';
import '../security/chirp_crypto.dart';
import '../security/encrypted_packet_codec.dart';

/// Validated profile metadata exchanged strictly over an authenticated peer session.
class SharedUserProfilePayload {
  const SharedUserProfilePayload({
    required this.chirpDropId,
    required this.displayName,
    this.about = '',
  });

  final String chirpDropId;
  final String displayName;
  final String about;
}

/// Persisted user profile for a verified remote peer keyed exclusively by [pairId].
/// Stored completely separate from cryptographic device trust (`PairedPeerRecord`).
class PeerUserProfile {
  const PeerUserProfile({
    required this.pairId,
    required this.chirpDropId,
    required this.displayName,
    required this.about,
    required this.updatedAtUtc,
  });

  final int pairId;
  final String chirpDropId;
  final String displayName;
  final String about;
  final DateTime updatedAtUtc;

  Map<String, dynamic> toJson() => {
    'pairId': pairId,
    'chirpDropId': chirpDropId,
    'displayName': displayName,
    'about': about,
    'updatedAtUtc': updatedAtUtc.toUtc().toIso8601String(),
  };

  static PeerUserProfile? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final pairId = raw['pairId'];
    final id = raw['chirpDropId'];
    final name = raw['displayName'];
    final about = raw['about'];
    final updated = raw['updatedAtUtc'];
    if (pairId is! int || id is! String || name is! String) return null;
    final normalizedId = ProfileShareCodec.normalizeChirpDropId(id);
    final sanitizedName = UserProfileValidator.sanitizeDisplayNameOrNull(name);
    if (normalizedId == null || sanitizedName == null) return null;
    return PeerUserProfile(
      pairId: pairId,
      chirpDropId: normalizedId,
      displayName: sanitizedName,
      about: UserProfileValidator.sanitizeAbout(about is String ? about : ''),
      updatedAtUtc:
          updated is String
              ? (DateTime.tryParse(updated)?.toUtc() ??
                  DateTime.now().toUtc())
              : DateTime.now().toUtc(),
    );
  }
}

/// Local user profile model kept strictly independent of cryptographic X25519 keys.
class UserProfileRecord {
  const UserProfileRecord({
    required this.chirpDropId,
    required this.displayName,
    required this.about,
    this.photoPath,
    required this.updatedAtUtc,
  });

  static const String defaultDisplayName = 'ChirpDrop User';
  static const String defaultAbout = 'Offline acoustic messaging';

  final String chirpDropId;
  final String displayName;
  final String about;
  final String? photoPath;
  final DateTime updatedAtUtc;

  bool get hasExistingPhoto {
    final p = photoPath;
    if (p == null || p.trim().isEmpty) return false;
    try {
      return File(p).existsSync();
    } catch (_) {
      return false;
    }
  }

  UserProfileRecord copyWith({
    String? displayName,
    String? about,
    String? photoPath,
    bool clearPhotoPath = false,
    DateTime? updatedAtUtc,
  }) {
    return UserProfileRecord(
      chirpDropId: chirpDropId,
      displayName: displayName ?? this.displayName,
      about: about ?? this.about,
      photoPath: clearPhotoPath ? null : (photoPath ?? this.photoPath),
      updatedAtUtc: updatedAtUtc ?? this.updatedAtUtc,
    );
  }

  Map<String, dynamic> toJson() => {
    'version': 1,
    'chirpDropId': chirpDropId,
    'displayName': displayName,
    'about': about,
    if (photoPath != null) 'photoPath': photoPath,
    'updatedAtUtc': updatedAtUtc.toUtc().toIso8601String(),
  };

  static UserProfileRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final idRaw = raw['chirpDropId'];
    final nameRaw = raw['displayName'];
    final aboutRaw = raw['about'];
    final photoRaw = raw['photoPath'];
    final updatedRaw = raw['updatedAtUtc'];
    if (idRaw is! String) return null;
    final normalizedId = ProfileShareCodec.normalizeChirpDropId(idRaw);
    if (normalizedId == null) return null;

    final validName =
        (nameRaw is String
            ? UserProfileValidator.sanitizeDisplayNameOrNull(nameRaw)
            : null) ??
        defaultDisplayName;
    final validAbout = UserProfileValidator.sanitizeAbout(
      aboutRaw is String ? aboutRaw : defaultAbout,
    );
    final validPhoto =
        photoRaw is String && photoRaw.trim().isNotEmpty
            ? photoRaw.trim()
            : null;
    return UserProfileRecord(
      chirpDropId: normalizedId,
      displayName: validName,
      about: validAbout,
      photoPath: validPhoto,
      updatedAtUtc:
          updatedRaw is String
              ? (DateTime.tryParse(updatedRaw)?.toUtc() ??
                  DateTime.now().toUtc())
              : DateTime.now().toUtc(),
    );
  }
}

/// Validation & UTF-8 boundary rules for local and received user profile fields.
abstract final class UserProfileValidator {
  static const int maxDisplayNameChars = 28;
  static const int maxDisplayNameUtf8Bytes = 40;
  static const int maxAboutChars = 72;
  static const int maxAboutUtf8Bytes = 96;
  static const int maxPhotoBytes = 8 * 1024 * 1024;
  static const Set<String> allowedPhotoExtensions = {
    'png',
    'jpg',
    'jpeg',
    'webp',
    'gif',
    'bmp',
  };

  static String stripUnsafeChars(String input) {
    final buf = StringBuffer();
    for (final rune in input.runes) {
      if (rune < 0x20 || rune == 0x7F) continue;
      if (rune == 0x7C) {
        buf.write(' '); // Pipe delimiter reserved on acoustic wire.
      } else {
        buf.writeCharCode(rune);
      }
    }
    return buf.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String? sanitizeDisplayNameOrNull(String raw) {
    final cleaned = stripUnsafeChars(raw);
    if (cleaned.isEmpty) return null;
    return truncateUtf8(
      cleaned,
      maxChars: maxDisplayNameChars,
      maxBytes: maxDisplayNameUtf8Bytes,
    );
  }

  static String validateDisplayNameOrThrow(String raw) {
    final cleaned = stripUnsafeChars(raw);
    if (cleaned.isEmpty) {
      throw const FormatException('Display name cannot be empty.');
    }
    if (cleaned.length > maxDisplayNameChars ||
        utf8.encode(cleaned).length > maxDisplayNameUtf8Bytes) {
      throw const FormatException(
        'Display name must be 28 characters or fewer.',
      );
    }
    return cleaned;
  }

  static String sanitizeAbout(String raw) {
    final cleaned = stripUnsafeChars(raw);
    if (cleaned.isEmpty) return '';
    return truncateUtf8(
      cleaned,
      maxChars: maxAboutChars,
      maxBytes: maxAboutUtf8Bytes,
    );
  }

  static String validateAboutOrThrow(String raw) {
    final cleaned = stripUnsafeChars(raw);
    if (cleaned.length > maxAboutChars ||
        utf8.encode(cleaned).length > maxAboutUtf8Bytes) {
      throw const FormatException('About text must be 72 characters or fewer.');
    }
    return cleaned;
  }

  static String truncateUtf8(
    String value, {
    required int maxChars,
    required int maxBytes,
  }) {
    final out = StringBuffer();
    var charCount = 0;
    var byteCount = 0;
    for (final rune in value.runes) {
      final char = String.fromCharCode(rune);
      final encodedLen = utf8.encode(char).length;
      if (charCount + 1 > maxChars || byteCount + encodedLen > maxBytes) {
        break;
      }
      out.write(char);
      charCount++;
      byteCount += encodedLen;
    }
    return out.toString().trim();
  }

  static bool hasAllowedImageExtension(String fileName) {
    final norm = fileName.trim().toLowerCase();
    final dot = norm.lastIndexOf('.');
    if (dot < 0 || dot == norm.length - 1) return false;
    return allowedPhotoExtensions.contains(norm.substring(dot + 1));
  }
}

/// Compact validated wire codec (`CDUP|1|...`) designed to fit strictly inside
/// [EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes] (71 bytes) so profile
/// metadata is always AEAD-encrypted and replay-protected via [PeerSecuritySession].
abstract final class ProfileShareCodec {
  static const String prefix = 'CDUP';
  static const int wireVersion = 1;
  static const int maxWireUtf8Bytes =
      EncryptedPacketCodec.ggwaveMaxPlaintextUtf8Bytes;
  static final RegExp _chirpIdFormatted = RegExp(
    r'^CD-([0-9A-F]{4})-([0-9A-F]{4})$',
  );
  static final RegExp _hex8 = RegExp(r'^[0-9A-F]{8}$');

  static bool isProfileShareFrame(String plaintext) =>
      plaintext.startsWith('$prefix|');

  /// Generates a fresh opaque user-facing `CD-XXXX-XXXX` identifier using CSPRNG.
  static String generateChirpDropId() {
    final bytes = ChirpCryptoUtils.randomBytes(4);
    final hex = bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join();
    return 'CD-${hex.substring(0, 4)}-${hex.substring(4, 8)}';
  }

  static String? normalizeChirpDropId(String raw) {
    final upper = raw.trim().toUpperCase();
    final formatted = _chirpIdFormatted.firstMatch(upper);
    if (formatted != null) {
      return 'CD-${formatted.group(1)}-${formatted.group(2)}';
    }
    if (_hex8.hasMatch(upper)) {
      return 'CD-${upper.substring(0, 4)}-${upper.substring(4, 8)}';
    }
    return null;
  }

  static String compactHexId(String chirpDropId) {
    final norm = normalizeChirpDropId(chirpDropId);
    if (norm == null) {
      throw FormatException('Invalid ChirpDrop ID "$chirpDropId".');
    }
    return norm.substring(3).replaceAll('-', '');
  }

  /// Encodes a local profile into <= 71 UTF-8 bytes for encrypted acoustic sharing.
  static String encode(UserProfileRecord profile) {
    final compactId = compactHexId(profile.chirpDropId);
    final rawName =
        UserProfileValidator.sanitizeDisplayNameOrNull(profile.displayName) ??
        UserProfileRecord.defaultDisplayName;
    final rawAbout = UserProfileValidator.sanitizeAbout(profile.about);

    final header = '$prefix|$wireVersion|$compactId|';
    final headerBytes = utf8.encode(header).length;
    const minReserveForAbout = 0;
    final maxNameBudget = maxWireUtf8Bytes - headerBytes - 1 - minReserveForAbout;
    final wiredName = UserProfileValidator.truncateUtf8(
      rawName,
      maxChars: 24,
      maxBytes: maxNameBudget.clamp(4, 24),
    );
    final remainingForAbout =
        maxWireUtf8Bytes -
        utf8.encode('$header$wiredName|').length;
    final wiredAbout =
        remainingForAbout > 0
            ? UserProfileValidator.truncateUtf8(
              rawAbout,
              maxChars: 36,
              maxBytes: remainingForAbout,
            )
            : '';

    final frame = '$header$wiredName|$wiredAbout';
    if (utf8.encode(frame).length > maxWireUtf8Bytes) {
      throw const FormatException('Profile share frame exceeded 71-byte cap.');
    }
    return frame;
  }

  /// Strictly validates an incoming `CDUP|1|...` profile metadata frame.
  /// Returns `null` for malformed, oversized, control-char, or invalid-version payloads.
  static SharedUserProfilePayload? tryParse(String raw) {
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

    final id = normalizeChirpDropId(parts[2]);
    if (id == null) return null;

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

    return SharedUserProfilePayload(
      chirpDropId: id,
      displayName: cleanedName,
      about: cleanedAbout,
    );
  }
}

/// Persistent store for the local user profile and verified peer profile views.
class UserProfileStore extends ChangeNotifier {
  UserProfileStore({
    Directory? storageDirectory,
    this.inMemoryOnly = false,
  }) : storageDirectory = storageDirectory ?? defaultStorageDirectory();

  static const String _profileFileName = 'chirpdrop_user_profile.json';
  static const String _peersFileName = 'chirpdrop_peer_profiles.json';

  final Directory storageDirectory;
  final bool inMemoryOnly;

  bool _initialized = false;
  late UserProfileRecord _profile;
  final Map<int, PeerUserProfile> _peerProfiles = <int, PeerUserProfile>{};

  static Directory defaultStorageDirectory() {
    if (Platform.isAndroid) {
      final base = PlatformStoragePaths.cachedAndroidResumeDir;
      if (base != null && base.isNotEmpty) {
        return Directory('$base${Platform.pathSeparator}profile');
      }
    } else if (Platform.isIOS || Platform.isMacOS) {
      final base = PlatformStoragePaths.cachedAppleAppSupportDir;
      if (base != null && base.isNotEmpty) {
        return Directory('$base${Platform.pathSeparator}profile');
      }
    }
    return Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}chirpdrop_profile',
    );
  }

  File get _profileFile =>
      File('${storageDirectory.path}${Platform.pathSeparator}$_profileFileName');

  File get _peersFile =>
      File('${storageDirectory.path}${Platform.pathSeparator}$_peersFileName');

  bool get isInitialized => _initialized;

  UserProfileRecord get profile {
    if (!_initialized) {
      return UserProfileRecord(
        chirpDropId: 'CD-0000-0000',
        displayName: UserProfileRecord.defaultDisplayName,
        about: UserProfileRecord.defaultAbout,
        updatedAtUtc: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      );
    }
    return _profile;
  }

  Map<int, PeerUserProfile> get peerProfiles =>
      Map<int, PeerUserProfile>.unmodifiable(_peerProfiles);

  PeerUserProfile? profileForPeer(int pairId) => _peerProfiles[pairId];

  Future<void> initialize() async {
    if (_initialized) return;

    if (!inMemoryOnly) {
      await _loadFromDisk();
    } else {
      _profile = UserProfileRecord(
        chirpDropId: ProfileShareCodec.generateChirpDropId(),
        displayName: UserProfileRecord.defaultDisplayName,
        about: UserProfileRecord.defaultAbout,
        updatedAtUtc: DateTime.now().toUtc(),
      );
    }
    _initialized = true;
    notifyListeners();
  }

  Future<void> _loadFromDisk() async {
    UserProfileRecord? loaded;
    try {
      if (await _profileFile.exists()) {
        final raw = await _profileFile.readAsString();
        final decoded = jsonDecode(raw);
        loaded = UserProfileRecord.fromJson(decoded);
      }
    } catch (_) {
      loaded = null;
    }

    if (loaded == null) {
      loaded = UserProfileRecord(
        chirpDropId: ProfileShareCodec.generateChirpDropId(),
        displayName: UserProfileRecord.defaultDisplayName,
        about: UserProfileRecord.defaultAbout,
        updatedAtUtc: DateTime.now().toUtc(),
      );
      _profile = loaded;
      await _saveProfileToDisk();
    } else {
      // If saved photo file was deleted outside the app, recover gracefully.
      if (loaded.photoPath != null && !loaded.hasExistingPhoto) {
        loaded = loaded.copyWith(
          clearPhotoPath: true,
          updatedAtUtc: DateTime.now().toUtc(),
        );
        _profile = loaded;
        await _saveProfileToDisk();
      } else {
        _profile = loaded;
      }
    }

    try {
      if (await _peersFile.exists()) {
        final rawPeers = await _peersFile.readAsString();
        final decodedPeers = jsonDecode(rawPeers);
        if (decodedPeers is List) {
          for (final entry in decodedPeers) {
            final parsed = PeerUserProfile.fromJson(entry);
            if (parsed != null) {
              _peerProfiles[parsed.pairId] = parsed;
            }
          }
        }
      }
    } catch (_) {
      // Ignore corrupt peer profile cache cleanly; cryptographic trust is unaffected.
    }
  }

  /// Updates user-editable display name and about without touching ChirpDrop ID
  /// or any cryptographic device keys.
  Future<UserProfileRecord> updateDetails({
    required String displayName,
    required String about,
  }) async {
    await initialize();
    final validName = UserProfileValidator.validateDisplayNameOrThrow(displayName);
    final validAbout = UserProfileValidator.validateAboutOrThrow(about);
    _profile = _profile.copyWith(
      displayName: validName,
      about: validAbout,
      updatedAtUtc: DateTime.now().toUtc(),
    );
    await _saveProfileToDisk();
    notifyListeners();
    return _profile;
  }

  /// Validates and saves a chosen gallery/image file as the user's local profile photo.
  /// Copies image bytes into persistent local storage when disk-backed so Android
  /// temporary cache files remain preserved across restarts.
  Future<UserProfileRecord> setProfilePhotoFromPath(String sourcePath) async {
    await initialize();
    final trimmed = sourcePath.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('No image path selected.');
    }
    if (!UserProfileValidator.hasAllowedImageExtension(trimmed)) {
      throw const FormatException(
        'Please select a PNG, JPG, JPEG, WEBP, GIF, or BMP image.',
      );
    }
    final sourceFile = File(trimmed);
    if (!await sourceFile.exists()) {
      throw FileSystemException('Selected image file was not found.', trimmed);
    }
    final Uint8List bytes = await sourceFile.readAsBytes();
    if (bytes.isEmpty) {
      throw const FormatException('Selected image file is empty.');
    }
    if (bytes.length > UserProfileValidator.maxPhotoBytes) {
      throw const FormatException('Profile image must be 8 MiB or smaller.');
    }

    final previousManagedPhoto = _profile.photoPath;
    String finalPath = trimmed;

    if (!inMemoryOnly) {
      await storageDirectory.create(recursive: true);
      final dot = trimmed.lastIndexOf('.');
      final ext =
          dot >= 0 ? trimmed.substring(dot).toLowerCase() : '.png';
      final ts = DateTime.now().toUtc().microsecondsSinceEpoch;
      final dest = File(
        '${storageDirectory.path}${Platform.pathSeparator}avatar_$ts$ext',
      );
      await dest.writeAsBytes(bytes, flush: true);
      finalPath = dest.path;
      await _deleteManagedPhotoIfOwned(previousManagedPhoto);
    }

    _profile = _profile.copyWith(
      photoPath: finalPath,
      updatedAtUtc: DateTime.now().toUtc(),
    );
    await _saveProfileToDisk();
    notifyListeners();
    return _profile;
  }

  /// Removes the custom profile photo and restores default monogram avatar behavior.
  Future<UserProfileRecord> removeProfilePhoto() async {
    await initialize();
    final oldPath = _profile.photoPath;
    _profile = _profile.copyWith(
      clearPhotoPath: true,
      updatedAtUtc: DateTime.now().toUtc(),
    );
    await _deleteManagedPhotoIfOwned(oldPath);
    await _saveProfileToDisk();
    notifyListeners();
    return _profile;
  }

  /// Applies validated profile metadata received from an authenticated [pairId] peer.
  /// Never touches cryptographic trust (`PairedPeerRecord`) or creates new peers.
  Future<PeerUserProfile?> applyVerifiedPeerProfile({
    required int pairId,
    required SharedUserProfilePayload payload,
  }) async {
    await initialize();
    final normalizedId = ProfileShareCodec.normalizeChirpDropId(
      payload.chirpDropId,
    );
    final sanitizedName = UserProfileValidator.sanitizeDisplayNameOrNull(
      payload.displayName,
    );
    if (normalizedId == null || sanitizedName == null) {
      return null;
    }
    final entry = PeerUserProfile(
      pairId: pairId,
      chirpDropId: normalizedId,
      displayName: sanitizedName,
      about: UserProfileValidator.sanitizeAbout(payload.about),
      updatedAtUtc: DateTime.now().toUtc(),
    );
    final nextMap = Map<int, PeerUserProfile>.of(_peerProfiles)..[pairId] = entry;
    await _savePeersToDisk(nextMap);
    _peerProfiles[pairId] = entry;
    notifyListeners();
    return entry;
  }

  /// Removes cached peer profile metadata when a contact is deleted/unpaired.
  Future<void> removePeerProfile(int pairId) async {
    if (!_initialized && _peerProfiles.isEmpty) {
      return;
    }
    if (_peerProfiles.remove(pairId) != null) {
      await _savePeersToDisk();
      notifyListeners();
    }
  }

  Future<void> _deleteManagedPhotoIfOwned(String? path) async {
    if (inMemoryOnly || path == null || path.trim().isEmpty) return;
    try {
      final normDir = storageDirectory.path.replaceAll('\\', '/').toLowerCase();
      final normPath = path.replaceAll('\\', '/').toLowerCase();
      if (normPath.startsWith(normDir)) {
        final f = File(path);
        if (await f.exists()) {
          await f.delete();
        }
      }
    } catch (_) {}
  }

  Future<void> _saveProfileToDisk() async {
    if (inMemoryOnly) return;
    await storageDirectory.create(recursive: true);
    final tmp = File('${_profileFile.path}.tmp');
    await tmp.writeAsString(jsonEncode(_profile.toJson()), flush: true);
    if (await _profileFile.exists()) {
      await _profileFile.delete();
    }
    await tmp.rename(_profileFile.path);
  }

  Future<void> _savePeersToDisk([Map<int, PeerUserProfile>? overrideMap]) async {
    if (inMemoryOnly) return;
    await storageDirectory.create(recursive: true);
    final tmp = File('${_peersFile.path}.tmp');
    final source = overrideMap ?? _peerProfiles;
    final list = source.values.map((e) => e.toJson()).toList();
    await tmp.writeAsString(jsonEncode(list), flush: true);
    if (await _peersFile.exists()) {
      await _peersFile.delete();
    }
    await tmp.rename(_peersFile.path);
  }
}
