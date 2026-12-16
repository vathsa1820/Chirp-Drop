import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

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

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.isSent,
    required this.timeLabel,
    required this.deliveryState,
    this.dateGroupLabel,
    this.text,
    this.attachment,
    this.transfer,
    this.isEncrypted = false,
    this.timestampEpochMs,
    this.failureReason,
  });

  final String id;
  final bool isSent;
  final String timeLabel;
  final MessageDeliveryState deliveryState;
  final String? dateGroupLabel;
  final String? text;
  final ChatAttachment? attachment;
  final ChatTransferData? transfer;
  final bool isEncrypted;
  final int? timestampEpochMs;
  final String? failureReason;

  String? get dateSeparatorLabel => dateGroupLabel;
  String get timestampLabel => timeLabel;

  bool get hasFilePayload => attachment != null || transfer != null;

  ChatMessage copyWith({
    MessageDeliveryState? deliveryState,
    ChatTransferData? transfer,
    bool? isEncrypted,
    int? timestampEpochMs,
    String? failureReason,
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
      isEncrypted: isEncrypted ?? this.isEncrypted,
      timestampEpochMs: timestampEpochMs ?? this.timestampEpochMs,
      failureReason:
          clearFailureReason ? null : (failureReason ?? this.failureReason),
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
