import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../services/chat/reaction_codec.dart';
import '../services/profile/contact_exchange_codec.dart';
import 'home_models.dart';

/// Security/channel status displayed honestly in the chat header.
enum PeerConnectionState {
  verified,
  pendingTrust,
  offlineAcoustic,
}

extension PeerConnectionStateMeta on PeerConnectionState {
  String get label => switch (this) {
    PeerConnectionState.verified => 'Verified • Encrypted',
    PeerConnectionState.pendingTrust => 'Verify Pairing',
    PeerConnectionState.offlineAcoustic => 'Offline Acoustic',
  };
}

enum MessageDeliveryState {
  sending,
  sent,
  delivered,
  verified,
  failed,
}

enum ChatFileType {
  image,
  video,
  pdf,
  zip,
  document,
}

enum FileTransferCardStatus {
  transferring,
  paused,
  completed,
  cancelled,
}

ChatFileType inferChatFileType(String fileName) {
  final dot = fileName.lastIndexOf('.');
  final ext = dot >= 0 ? fileName.substring(dot + 1).toLowerCase() : '';
  return switch (ext) {
    'png' || 'jpg' || 'jpeg' || 'webp' || 'gif' => ChatFileType.image,
    'mp4' || 'mov' || 'mkv' || 'webm' => ChatFileType.video,
    'pdf' => ChatFileType.pdf,
    'zip' || '7z' || 'tar' || 'gz' || 'rar' => ChatFileType.zip,
    _ => ChatFileType.document,
  };
}

String formatByteSizeLabel(int bytes) {
  if (bytes < 1024) {
    return '$bytes B';
  }
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(2)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
}

class ChatAttachment {
  const ChatAttachment({
    required this.fileName,
    String? sizeLabel,
    String? fileSizeLabel,
    required this.fileType,
    this.fileBytes = 0,
    this.localFilePath,
    this.previewBytes,
    this.sha256Hex,
    String? metaLabel,
  }) : sizeLabel = sizeLabel ?? fileSizeLabel ?? '',
       _explicitMetaLabel = metaLabel;

  final String fileName;
  final String sizeLabel;
  final ChatFileType fileType;
  final int fileBytes;
  final String? localFilePath;
  final Uint8List? previewBytes;
  final String? sha256Hex;
  final String? _explicitMetaLabel;

  String get fileSizeLabel => sizeLabel;
  String? get metaLabel =>
      _explicitMetaLabel ?? (sha256Hex != null ? 'SHA-256 verified' : null);

  String get extensionBadge {
    final dot = fileName.lastIndexOf('.');
    if (dot >= 0 && dot < fileName.length - 1) {
      return fileName.substring(dot + 1).toUpperCase();
    }
    return switch (fileType) {
      ChatFileType.image => 'IMG',
      ChatFileType.video => 'VID',
      ChatFileType.pdf => 'PDF',
      ChatFileType.zip => 'ZIP',
      ChatFileType.document => 'FILE',
    };
  }
}

class ChatTransferData {
  const ChatTransferData({
    required this.fileName,
    required this.sizeLabel,
    required this.fileType,
    required this.progress,
    required this.speedLabel,
    required this.etaLabel,
    required this.status,
    required this.isOutgoing,
  });

  final String fileName;
  final String sizeLabel;
  final ChatFileType fileType;
  final double progress;
  final String speedLabel;
  final String etaLabel;
  final FileTransferCardStatus status;
  final bool isOutgoing;

  String get fileSizeLabel => sizeLabel;

  ChatTransferData copyWith({
    double? progress,
    String? speedLabel,
    String? etaLabel,
    FileTransferCardStatus? status,
  }) {
    return ChatTransferData(
      fileName: fileName,
      sizeLabel: sizeLabel,
      fileType: fileType,
      progress: progress ?? this.progress,
      speedLabel: speedLabel ?? this.speedLabel,
      etaLabel: etaLabel ?? this.etaLabel,
      status: status ?? this.status,
      isOutgoing: isOutgoing,
    );
  }
}

/// Immutable contact card preview stored on a [ChatMessage].
///
/// Holds display metadata only; never implies device pairing or trust.
class ChatContactCardData {
  const ChatContactCardData({
    required this.chirpDropId,
    required this.displayName,
    this.about = '',
  });

  factory ChatContactCardData.fromPayload(ContactCardPayload payload) {
    return ChatContactCardData(
      chirpDropId: payload.chirpDropId,
      displayName: payload.displayName,
      about: payload.about,
    );
  }

  final String chirpDropId;
  final String displayName;
  final String about;

  ContactCardPayload toPayload() => ContactCardPayload(
    chirpDropId: chirpDropId,
    displayName: displayName,
    about: about,
  );

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is ChatContactCardData &&
            other.chirpDropId == chirpDropId &&
            other.displayName == displayName &&
            other.about == about);
  }

  @override
  int get hashCode => Object.hash(chirpDropId, displayName, about);
}

class ChatMessage {
  static const String reactionActorLocal = 'local';
  static const String reactionActorPeer = 'peer';

  const ChatMessage({
    required this.id,
    required this.isSent,
    required this.timeLabel,
    required this.deliveryState,
    this.dateGroupLabel,
    this.text,
    this.attachment,
    this.transfer,
    this.contactCard,
    this.isEncrypted = false,
    this.timestampEpochMs,
    this.failureReason,
    this.protocolMessageKey,
    this.reactions = const <String, String>{},
  });

  final String id;
  final bool isSent;
  final String timeLabel;
  final MessageDeliveryState deliveryState;
  final String? dateGroupLabel;
  final String? text;
  final ChatAttachment? attachment;
  final ChatTransferData? transfer;
  final ChatContactCardData? contactCard;
  final bool isEncrypted;
  final int? timestampEpochMs;
  final String? failureReason;
  final String? protocolMessageKey;

  /// One emoji reaction per participant (`'local'` and `'peer'`).
  final Map<String, String> reactions;

  String? get dateSeparatorLabel => dateGroupLabel;
  String get timestampLabel => timeLabel;

  bool get hasFilePayload => attachment != null || transfer != null;

  String? get localReaction => reactions[reactionActorLocal];
  String? get peerReaction => reactions[reactionActorPeer];

  /// Aggregates active participant reactions by emoji for compact chip display.
  List<({String emoji, int count, bool isLocal})> get groupedReactions {
    if (reactions.isEmpty) {
      return const <({String emoji, int count, bool isLocal})>[];
    }
    final counts = <String, int>{};
    for (final actor in const <String>[reactionActorLocal, reactionActorPeer]) {
      final emoji = reactions[actor];
      if (emoji != null && MessageReactionCodec.isSupportedEmoji(emoji)) {
        counts[emoji] = (counts[emoji] ?? 0) + 1;
      }
    }
    final local = localReaction;
    final ordered = <({String emoji, int count, bool isLocal})>[];
    for (final emoji in MessageReactionCodec.supportedEmojis) {
      final count = counts[emoji];
      if (count != null && count > 0) {
        ordered.add((emoji: emoji, count: count, isLocal: local == emoji));
      }
    }
    return ordered;
  }

  /// Returns an updated copy with [participant]'s reaction set or removed (`null`).
  ChatMessage withReaction({
    required String participant,
    String? emoji,
  }) {
    if (participant != reactionActorLocal &&
        participant != reactionActorPeer) {
      throw ArgumentError.value(
        participant,
        'participant',
        'Must be "$reactionActorLocal" or "$reactionActorPeer".',
      );
    }
    if (emoji != null && !MessageReactionCodec.isSupportedEmoji(emoji)) {
      throw ArgumentError.value(emoji, 'emoji', 'Unsupported reaction emoji.');
    }
    final next = <String, String>{};
    for (final entry in reactions.entries) {
      if ((entry.key == reactionActorLocal ||
              entry.key == reactionActorPeer) &&
          MessageReactionCodec.isSupportedEmoji(entry.value)) {
        next[entry.key] = entry.value;
      }
    }
    if (emoji == null) {
      next.remove(participant);
    } else {
      next[participant] = emoji;
    }
    return copyWith(reactions: Map<String, String>.unmodifiable(next));
  }

  ChatMessage copyWith({
    MessageDeliveryState? deliveryState,
    ChatTransferData? transfer,
    ChatContactCardData? contactCard,
    bool? isEncrypted,
    int? timestampEpochMs,
    String? failureReason,
    String? protocolMessageKey,
    Map<String, String>? reactions,
    bool clearFailureReason = false,
  }) {
    return ChatMessage(
      id: id,
      isSent: isSent,
      timeLabel: timeLabel,
      deliveryState: deliveryState ?? this.deliveryState,
      dateGroupLabel: dateGroupLabel,
      text: text,
      attachment: attachment,
      transfer: transfer ?? this.transfer,
      contactCard: contactCard ?? this.contactCard,
      isEncrypted: isEncrypted ?? this.isEncrypted,
      timestampEpochMs: timestampEpochMs ?? this.timestampEpochMs,
      failureReason:
          clearFailureReason ? null : (failureReason ?? this.failureReason),
      protocolMessageKey: protocolMessageKey ?? this.protocolMessageKey,
      reactions:
          reactions != null
              ? Map<String, String>.unmodifiable(reactions)
              : this.reactions,
    );
  }
}

class ChatThreadProfile {
  const ChatThreadProfile({
    required this.id,
    required this.peerName,
    required this.deviceLabel,
    required this.initials,
    required this.gradientColors,
    required this.initialConnectionState,
    required this.initialMessages,
    this.pairId,
    this.peerFingerprint,
  });

  final String id;
  final String peerName;
  final String deviceLabel;
  final String initials;
  final List<Color> gradientColors;
  final PeerConnectionState initialConnectionState;
  final List<ChatMessage> initialMessages;
  final int? pairId;
  final String? peerFingerprint;

  factory ChatThreadProfile.fromConversation(
    ConversationPreview conversation, {
    List<ChatMessage>? messages,
  }) {
    final connectionState =
        conversation.isTrustedPeer
            ? PeerConnectionState.verified
            : (conversation.pairId != null
                ? PeerConnectionState.pendingTrust
                : PeerConnectionState.offlineAcoustic);
    return ChatThreadProfile(
      id: conversation.id,
      peerName: conversation.senderName,
      deviceLabel: conversation.deviceName,
      initials: conversation.initials,
      gradientColors: conversation.gradientColors,
      initialConnectionState: connectionState,
      initialMessages: messages ?? const <ChatMessage>[],
      pairId: conversation.pairId,
      peerFingerprint: conversation.peerFingerprint,
    );
  }
}
