import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

enum DeviceKind {
  laptop,
  phone,
  desktop,
  tablet,
}

enum PreviewAttachmentType {
  none,
  photo,
  pdf,
  document,
  zip,
  archive,
  transferring,
}

enum HomeNavDestination {
  chats,
  nearby,
  transfers,
  settings,
  profile,
}

extension HomeNavDestinationMeta on HomeNavDestination {
  String get label => switch (this) {
    HomeNavDestination.chats => 'Chats',
    HomeNavDestination.nearby => 'Contacts',
    HomeNavDestination.transfers => 'File Transfer',
    HomeNavDestination.settings => 'Security',
    HomeNavDestination.profile => 'Profile',
  };
}

class LocalProfile {
  const LocalProfile({
    required this.displayName,
    required this.initials,
    required this.deviceName,
    required this.statusLabel,
    required this.gradientColors,
    this.chirpDropId = 'CD-0000-0000',
    this.about = 'Offline acoustic messaging',
    this.photoPath,
    this.platformLabel = 'This Device',
  });

  final String displayName;
  final String initials;
  final String deviceName;
  final String statusLabel;
  final List<Color> gradientColors;
  final String chirpDropId;
  final String about;
  final String? photoPath;
  final String platformLabel;

  /// Builds a factual offline acoustic profile for the running device without
  /// fabricating Wi-Fi Direct, Bluetooth, or cloud connection claims.
  factory LocalProfile.offlineAcoustic({
    String? displayName,
    String? deviceName,
    String statusLabel = 'Offline Acoustic',
    String chirpDropId = 'CD-0000-0000',
    String about = 'Offline acoustic messaging',
    String? photoPath,
  }) {
    final platformLabel =
        kIsWeb
            ? 'This Device'
            : Platform.isWindows
            ? 'Windows PC'
            : Platform.isAndroid
            ? 'Android Phone'
            : Platform.isMacOS
            ? 'Mac'
            : Platform.isIOS
            ? 'iPhone'
            : 'This Device';
    final resolvedDisplay =
        (displayName != null && displayName.trim().isNotEmpty)
            ? displayName.trim()
            : 'ChirpDrop';
    final resolvedDevice =
        (deviceName != null && deviceName.trim().isNotEmpty)
            ? deviceName.trim()
            : platformLabel;
    return LocalProfile(
      displayName: resolvedDisplay,
      initials: initialsFromName(resolvedDisplay),
      deviceName: resolvedDevice,
      statusLabel: statusLabel,
      gradientColors: const [Color(0xFF70B9B3), Color(0xFF426A85)],
      chirpDropId: chirpDropId,
      about: about,
      photoPath: photoPath,
      platformLabel: platformLabel,
    );
  }
}

class NearbyPeer {
  const NearbyPeer({
    required this.id,
    required this.displayName,
    required this.deviceName,
    required this.initials,
    required this.kind,
    required this.gradientColors,
    this.isOnline = false,
    this.pairId,
    this.fingerprintPrefix,
    this.isTrusted = false,
    this.unreadCount = 0,
  });

  final String id;
  final String displayName;
  final String deviceName;
  final String initials;
  final DeviceKind kind;
  final List<Color> gradientColors;
  final bool isOnline;
  final int? pairId;
  final String? fingerprintPrefix;
  final bool isTrusted;
  final int unreadCount;
}

class ConversationPreview {
  const ConversationPreview({
    required this.id,
    required this.senderName,
    required this.deviceName,
    required this.initials,
    required this.timeLabel,
    required this.lastMessage,
    required this.isOutgoing,
    required this.unreadCount,
    required this.isOnline,
    required this.deviceKind,
    required this.gradientColors,
    this.attachmentType = PreviewAttachmentType.none,
    this.hasActiveTransfer = false,
    this.transferProgress = 0.0,
    this.transferFileName,
    this.pairId,
    this.peerFingerprint,
    this.isTrustedPeer = false,
    this.lastActivityEpochMs = 0,
  });

  final String id;
  final String senderName;
  final String deviceName;
  final String initials;
  final String timeLabel;
  final String lastMessage;
  final bool isOutgoing;
  final int unreadCount;
  final bool isOnline;
  final DeviceKind deviceKind;
  final List<Color> gradientColors;
  final PreviewAttachmentType attachmentType;
  final bool hasActiveTransfer;
  final double transferProgress;
  final String? transferFileName;
  final int? pairId;
  final String? peerFingerprint;
  final bool isTrustedPeer;
  final int lastActivityEpochMs;

  String get contactName => senderName;
  String get messagePreview => lastMessage;
  String get timestampLabel => timeLabel;
  List<Color> get avatarGradient => gradientColors;
  PreviewAttachmentType get trailingAttachmentType => attachmentType;
  bool get trailingAttachmentBadge =>
      attachmentType == PreviewAttachmentType.photo;

  ConversationPreview copyWith({
    String? senderName,
    String? deviceName,
    String? initials,
    String? timeLabel,
    String? lastMessage,
    bool? isOutgoing,
    int? unreadCount,
    bool? isOnline,
    DeviceKind? deviceKind,
    List<Color>? gradientColors,
    PreviewAttachmentType? attachmentType,
    bool? hasActiveTransfer,
    double? transferProgress,
    String? transferFileName,
    bool clearTransferFileName = false,
    int? pairId,
    String? peerFingerprint,
    bool? isTrustedPeer,
    int? lastActivityEpochMs,
  }) {
    return ConversationPreview(
      id: id,
      senderName: senderName ?? this.senderName,
      deviceName: deviceName ?? this.deviceName,
      initials: initials ?? this.initials,
      timeLabel: timeLabel ?? this.timeLabel,
      lastMessage: lastMessage ?? this.lastMessage,
      isOutgoing: isOutgoing ?? this.isOutgoing,
      unreadCount: unreadCount ?? this.unreadCount,
      isOnline: isOnline ?? this.isOnline,
      deviceKind: deviceKind ?? this.deviceKind,
      gradientColors: gradientColors ?? this.gradientColors,
      attachmentType: attachmentType ?? this.attachmentType,
      hasActiveTransfer: hasActiveTransfer ?? this.hasActiveTransfer,
      transferProgress: transferProgress ?? this.transferProgress,
      transferFileName:
          clearTransferFileName
              ? null
              : (transferFileName ?? this.transferFileName),
      pairId: pairId ?? this.pairId,
      peerFingerprint: peerFingerprint ?? this.peerFingerprint,
      isTrustedPeer: isTrustedPeer ?? this.isTrustedPeer,
      lastActivityEpochMs: lastActivityEpochMs ?? this.lastActivityEpochMs,
    );
  }
}

/// Deterministic avatar gradient palette keyed by device name or pair ID.
List<Color> avatarGradientForSeed(Object seed) {
  const palettes = <List<Color>>[
    [Color(0xFF7FA6DC), Color(0xFF4F66A3)],
    [Color(0xFF70B9B3), Color(0xFF3E6F79)],
    [Color(0xFF9F8EDB), Color(0xFF5D4D91)],
    [Color(0xFF6394B8), Color(0xFF365474)],
    [Color(0xFF9D84B4), Color(0xFF644D7D)],
  ];
  final idx = seed.hashCode.abs() % palettes.length;
  return palettes[idx];
}

/// Computes uppercase two-letter initials from a peer or device display name.
String initialsFromName(String raw) {
  final parts = raw
      .trim()
      .split(RegExp(r'\s+'))
      .where((p) => p.isNotEmpty)
      .toList(growable: false);
  if (parts.isEmpty) return 'CD';
  if (parts.length == 1) {
    final single = parts.first;
    return single.length >= 2
        ? single.substring(0, 2).toUpperCase()
        : single.toUpperCase();
  }
  return '${parts.first[0]}${parts.last[0]}'.toUpperCase();
}
