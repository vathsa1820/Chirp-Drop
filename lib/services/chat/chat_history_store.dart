import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../models/chat_models.dart';
import '../../models/home_models.dart';
import '../attachment_picker.dart';
import '../profile/user_profile_service.dart';
import '../security/offline_pairing_service.dart';
import 'reaction_codec.dart';

/// Persists non-secret local messaging conversations and message timelines
/// (display names, timestamps, ChirpText transcripts, and verified file metadata)
/// across application restarts without storing private keys or raw file bytes.
class ChatHistoryStore extends ChangeNotifier {
  ChatHistoryStore({
    Directory? storageDirectory,
    this.inMemoryOnly = false,
  }) : storageDirectory = storageDirectory ?? defaultStorageDirectory();

  final Directory storageDirectory;
  final bool inMemoryOnly;

  static const String _fileName = 'chat_history_v1.json';
  static const int _schemaVersion = 1;
  static const String localBroadcastConversationId = 'local_acoustic_channel';

  final Map<String, ConversationPreview> _conversations =
      <String, ConversationPreview>{};
  final Map<String, List<ChatMessage>> _messagesByConversation =
      <String, List<ChatMessage>>{};
  final Set<int> _dismissedPeerPairIds = <int>{};
  Future<void> _persistChain = Future<void>.value();
  bool _initialized = false;

  bool get isInitialized => _initialized;

  /// Waits for any queued disk persistence operations to finish cleanly.
  Future<void> flushPersistence() => _persistChain;

  static String peerConversationId(int pairId) => 'peer_$pairId';

  static Directory defaultStorageDirectory() {
    if (Platform.isAndroid) {
      final base = PlatformStoragePaths.cachedAndroidResumeDir;
      if (base != null && base.trim().isNotEmpty) {
        return Directory('$base${Platform.pathSeparator}chat');
      }
    }
    if (Platform.isIOS || Platform.isMacOS) {
      final base = PlatformStoragePaths.cachedAppleAppSupportDir;
      if (base != null && base.trim().isNotEmpty) {
        return Directory('$base${Platform.pathSeparator}chat');
      }
    }
    if (Platform.isWindows) {
      final appData =
          Platform.environment['LOCALAPPDATA'] ?? Platform.environment['APPDATA'];
      if (appData != null && appData.isNotEmpty) {
        return Directory('$appData${Platform.pathSeparator}ChirpDrop${Platform.pathSeparator}chat');
      }
    }
    final home = Platform.environment['HOME'];
    if (home != null && home.isNotEmpty) {
      return Directory('$home${Platform.pathSeparator}.chirpdrop${Platform.pathSeparator}chat');
    }
    return Directory('${Directory.systemTemp.path}${Platform.pathSeparator}chirpdrop_chat');
  }

  File get _historyFile =>
      File('${storageDirectory.path}${Platform.pathSeparator}$_fileName');

  List<ConversationPreview> get conversations {
    final list = _conversations.values.toList(growable: false)
      ..sort((a, b) {
        final tsCmp = b.lastActivityEpochMs.compareTo(a.lastActivityEpochMs);
        if (tsCmp != 0) return tsCmp;
        return a.id.compareTo(b.id);
      });
    return List<ConversationPreview>.unmodifiable(list);
  }

  ConversationPreview? conversationById(String id) => _conversations[id];

  ConversationPreview? findByPairId(int pairId) =>
      _conversations[peerConversationId(pairId)];

  List<ChatMessage> messagesFor(String conversationId) {
    final list = _messagesByConversation[conversationId];
    if (list == null) return const <ChatMessage>[];
    return List<ChatMessage>.unmodifiable(list);
  }

  /// Loads persisted conversations and message timelines from disk.
  Future<void> initialize() async {
    if (_initialized) return;
    _conversations.clear();
    _messagesByConversation.clear();
    _dismissedPeerPairIds.clear();

    if (inMemoryOnly) {
      _initialized = true;
      notifyListeners();
      return;
    }

    var repairedInterruptedSends = false;
    final file = _historyFile;
    if (await file.exists()) {
      try {
        final raw = await file.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic> &&
            decoded['version'] == _schemaVersion) {
          final rawDismissed = decoded['dismissedPeerPairIds'];
          if (rawDismissed is List) {
            for (final id in rawDismissed) {
              if (id is int) {
                _dismissedPeerPairIds.add(id);
              }
            }
          }
          final rawConvs = decoded['conversations'];
          if (rawConvs is List) {
            for (final entry in rawConvs) {
              if (entry is! Map) continue;
              final parsed = _conversationFromJson(
                Map<String, dynamic>.from(entry),
              );
              if (parsed != null) {
                _conversations[parsed.id] = parsed;
              }
            }
          }
          final rawMsgs = decoded['messages'];
          if (rawMsgs is Map) {
            for (final e in rawMsgs.entries) {
              final convId = e.key.toString();
              if (!_conversations.containsKey(convId) || e.value is! List) {
                continue;
              }
              final parsedMsgs = <ChatMessage>[];
              for (final item in e.value as List) {
                if (item is! Map) continue;
                var msg = _messageFromJson(Map<String, dynamic>.from(item));
                if (msg != null) {
                  if (msg.deliveryState == MessageDeliveryState.sending) {
                    msg = msg.copyWith(
                      deliveryState: MessageDeliveryState.failed,
                      failureReason: 'Interrupted before transmission finished',
                    );
                    repairedInterruptedSends = true;
                  }
                  parsedMsgs.add(msg);
                }
              }
              _sortMessagesChronologically(parsedMsgs);
              _messagesByConversation[convId] = parsedMsgs;
            }
          }
        }
      } catch (_) {
        // Ignore malformed local history files safely rather than crashing startup.
      }
    }
    _initialized = true;
    if (repairedInterruptedSends) {
      await _persist();
    }
    notifyListeners();
  }

  /// Reconciles persisted remembered trusted peers against existing chats:
  /// - Ensures every verified peer in [trustedPeers] has one deduplicated chat.
  /// - Clears `isTrustedPeer` on previously trusted conversations whose trust
  ///   was revoked or removed after an unpair.
  /// Never promotes unverified peers.
  Future<List<ConversationPreview>> reconcileTrustedPeers(
    Iterable<PairedPeerRecord> trustedPeers, {
    Set<int> connectedPairIds = const <int>{},
  }) async {
    await initialize();
    final verifiedByPairId = <int, PairedPeerRecord>{};
    for (final peer in trustedPeers) {
      if (peer.isVerified) {
        verifiedByPairId[peer.pairId] = peer;
      }
    }

    var changed = false;

    for (final existingId in _conversations.keys.toList(growable: false)) {
      final conv = _conversations[existingId]!;
      final pairId = conv.pairId;
      if (pairId == null) continue;
      final peer = verifiedByPairId[pairId];
      if (peer == null) {
        if (conv.isTrustedPeer || conv.isOnline) {
          _conversations[existingId] = conv.copyWith(
            isTrustedPeer: false,
            isOnline: false,
          );
          changed = true;
        }
      }
    }

    for (final peer in verifiedByPairId.values) {
      if (_dismissedPeerPairIds.contains(peer.pairId)) continue;
      final id = peerConversationId(peer.pairId);
      final isOnline = connectedPairIds.contains(peer.pairId);
      final existing = _conversations[id];
      if (existing == null) {
        final ts = peer.pairedAtUtc.toLocal();
        _conversations[id] = ConversationPreview(
          id: id,
          senderName: peer.peerName,
          deviceName: '${peer.peerPlatform} • Trusted peer',
          initials: initialsFromName(peer.peerName),
          timeLabel: formatTimeLabel(ts),
          lastMessage: 'Verified offline pairing • Encrypted chat ready',
          isOutgoing: false,
          unreadCount: 0,
          isOnline: isOnline,
          deviceKind: DeviceKind.laptop,
          gradientColors: avatarGradientForSeed(peer.pairId),
          pairId: peer.pairId,
          peerFingerprint: peer.peerFingerprint,
          isTrustedPeer: true,
          lastActivityEpochMs: peer.pairedAtUtc.millisecondsSinceEpoch,
        );
        _messagesByConversation.putIfAbsent(id, () => <ChatMessage>[]);
        changed = true;
      } else if (!existing.isTrustedPeer ||
          existing.senderName != peer.peerName ||
          existing.peerFingerprint != peer.peerFingerprint ||
          existing.isOnline != isOnline) {
        _conversations[id] = existing.copyWith(
          senderName: peer.peerName,
          initials: initialsFromName(peer.peerName),
          peerFingerprint: peer.peerFingerprint,
          isTrustedPeer: true,
          isOnline: isOnline,
        );
        changed = true;
      }
    }

    if (changed) {
      notifyListeners();
      await _persist();
    }
    return conversations;
  }

  /// Creates or refreshes the single deduplicated conversation for [peer],
  /// preserving existing chat history and updating online connection state.
  Future<ConversationPreview> upsertTrustedPeer(
    PairedPeerRecord peer, {
    bool isOnline = false,
  }) async {
    if (!peer.isVerified) {
      throw ArgumentError(
        'Refusing to create trusted peer conversation before SAS verification.',
      );
    }
    await initialize();
    _dismissedPeerPairIds.remove(peer.pairId);
    final id = peerConversationId(peer.pairId);
    final existing = _conversations[id];
    final localTime = (peer.lastConnectedAtUtc ?? peer.pairedAtUtc).toLocal();
    final updated =
        existing == null
            ? ConversationPreview(
              id: id,
              senderName: peer.peerName,
              deviceName: '${peer.peerPlatform} • Trusted peer',
              initials: initialsFromName(peer.peerName),
              timeLabel: formatTimeLabel(localTime),
              lastMessage: 'Verified offline pairing • Encrypted chat ready',
              isOutgoing: false,
              unreadCount: 0,
              isOnline: isOnline,
              deviceKind: DeviceKind.laptop,
              gradientColors: avatarGradientForSeed(peer.pairId),
              pairId: peer.pairId,
              peerFingerprint: peer.peerFingerprint,
              isTrustedPeer: true,
              lastActivityEpochMs: peer.pairedAtUtc.millisecondsSinceEpoch,
            )
            : existing.copyWith(
              senderName: peer.peerName,
              deviceName: '${peer.peerPlatform} • Trusted peer',
              initials: initialsFromName(peer.peerName),
              peerFingerprint: peer.peerFingerprint,
              isTrustedPeer: true,
              isOnline: isOnline,
            );
    _conversations[id] = updated;
    _messagesByConversation.putIfAbsent(id, () => <ChatMessage>[]);
    notifyListeners();
    await _persist();
    return updated;
  }

  /// Updates connection online/offline indicator without disturbing chat history.
  Future<void> setPeerOnlineStatus(int pairId, bool isOnline) async {
    await initialize();
    final id = peerConversationId(pairId);
    final existing = _conversations[id];
    if (existing == null || existing.isOnline == isOnline) return;
    _conversations[id] = existing.copyWith(isOnline: isOnline);
    notifyListeners();
    await _persist();
  }

  /// Ensures an unencrypted local ChirpText broadcast conversation exists when
  /// the user explicitly chooses to message without pairing first.
  Future<ConversationPreview> ensureLocalBroadcastRoom({
    String title = 'Acoustic Room',
    String deviceLabel = 'Open ChirpText & File Room',
  }) async {
    await initialize();
    final existing = _conversations[localBroadcastConversationId];
    if (existing != null) return existing;
    final now = DateTime.now();
    final created = ConversationPreview(
      id: localBroadcastConversationId,
      senderName: title,
      deviceName: deviceLabel,
      initials: 'AR',
      timeLabel: formatTimeLabel(now),
      lastMessage: 'Tap Listen to hear nearby ChirpText messages',
      isOutgoing: false,
      unreadCount: 0,
      isOnline: false,
      deviceKind: DeviceKind.laptop,
      gradientColors: const [Color(0xFF70B9B3), Color(0xFF426A85)],
      isTrustedPeer: false,
      lastActivityEpochMs: now.millisecondsSinceEpoch,
    );
    _conversations[localBroadcastConversationId] = created;
    _messagesByConversation.putIfAbsent(
      localBroadcastConversationId,
      () => <ChatMessage>[],
    );
    notifyListeners();
    await _persist();
    return created;
  }

  static void _sortMessagesChronologically(List<ChatMessage> list) {
    if (list.length <= 1) return;
    final indexed = <(int order, ChatMessage msg)>[
      for (int i = 0; i < list.length; i++) (i, list[i]),
    ];
    indexed.sort((a, b) {
      final ta = a.$2.timestampEpochMs;
      final tb = b.$2.timestampEpochMs;
      if (ta != null && tb != null && ta != tb) {
        return ta.compareTo(tb);
      }
      return a.$1.compareTo(b.$1);
    });
    for (int i = 0; i < indexed.length; i++) {
      list[i] = indexed[i].$2;
    }
  }

  static String _previewTextForMessage(ChatMessage message) {
    if (message.contactCard != null) {
      final verb = switch (message.deliveryState) {
        MessageDeliveryState.failed => 'Failed to share contact',
        _ => message.isSent ? 'Shared contact' : 'Received contact',
      };
      return '$verb: ${message.contactCard!.displayName}';
    }
    if (message.attachment != null) {
      final verb = switch (message.deliveryState) {
        MessageDeliveryState.failed => 'Failed to send',
        _ => message.isSent ? 'Sent' : 'Received',
      };
      return '$verb ${message.attachment!.fileName}';
    }
    if (message.deliveryState == MessageDeliveryState.failed &&
        message.text != null) {
      return 'Failed: ${message.text}';
    }
    return message.text ?? 'Acoustic message';
  }

  /// Appends a message to [conversationId] and updates its conversation preview.
  Future<void> appendMessage(
    String conversationId,
    ChatMessage message, {
    bool incrementUnread = false,
    DateTime? timestamp,
  }) async {
    await initialize();
    final existing = _conversations[conversationId];
    if (existing == null) return;

    final list = _messagesByConversation.putIfAbsent(
      conversationId,
      () => <ChatMessage>[],
    );
    if (list.any((m) => m.id == message.id)) {
      return;
    }

    final when =
        timestamp ??
        (message.timestampEpochMs != null
            ? DateTime.fromMillisecondsSinceEpoch(message.timestampEpochMs!)
            : DateTime.now());
    final epochMs = message.timestampEpochMs ?? when.millisecondsSinceEpoch;
    final storedMessage =
        message.timestampEpochMs != null
            ? message
            : message.copyWith(timestampEpochMs: epochMs);

    list.add(storedMessage);
    _sortMessagesChronologically(list);

    final isLatestActivity = epochMs >= existing.lastActivityEpochMs;
    final previewAttachType = switch (storedMessage.attachment?.fileType) {
      ChatFileType.image => PreviewAttachmentType.photo,
      ChatFileType.pdf => PreviewAttachmentType.pdf,
      ChatFileType.zip => PreviewAttachmentType.zip,
      ChatFileType.video || ChatFileType.document => PreviewAttachmentType.document,
      null => PreviewAttachmentType.none,
    };

    _conversations[conversationId] = existing.copyWith(
      lastMessage:
          isLatestActivity
              ? _previewTextForMessage(storedMessage)
              : existing.lastMessage,
      isOutgoing: isLatestActivity ? storedMessage.isSent : existing.isOutgoing,
      timeLabel: isLatestActivity ? formatTimeLabel(when) : existing.timeLabel,
      unreadCount: incrementUnread ? existing.unreadCount + 1 : 0,
      attachmentType:
          isLatestActivity ? previewAttachType : existing.attachmentType,
      lastActivityEpochMs:
          isLatestActivity ? epochMs : existing.lastActivityEpochMs,
    );
    notifyListeners();
    await _persist();
  }

  /// Updates an existing message's delivery status (e.g., `sending` -> `sent` or `failed`),
  /// optionally recording its cross-device [protocolMessageKey].
  Future<void> updateMessageDelivery(
    String conversationId,
    String messageId,
    MessageDeliveryState deliveryState, {
    String? failureReason,
    String? protocolMessageKey,
  }) async {
    await initialize();
    final list = _messagesByConversation[conversationId];
    if (list == null) return;
    final idx = list.indexWhere((m) => m.id == messageId);
    if (idx < 0) return;
    final updated = list[idx].copyWith(
      deliveryState: deliveryState,
      failureReason: failureReason,
      protocolMessageKey: protocolMessageKey,
      clearFailureReason:
          deliveryState != MessageDeliveryState.failed && failureReason == null,
    );
    list[idx] = updated;
    if (idx == list.length - 1) {
      final conv = _conversations[conversationId];
      if (conv != null) {
        _conversations[conversationId] = conv.copyWith(
          lastMessage: _previewTextForMessage(updated),
        );
      }
    }
    notifyListeners();
    await _persist();
  }

  /// Updates one participant's (`'local'` or `'peer'`) reaction on an existing
  /// message without modifying message timestamps, unread counts, or previews.
  Future<void> updateMessageReaction(
    String conversationId,
    String messageId, {
    required String participant,
    String? emoji,
  }) async {
    if (participant != ChatMessage.reactionActorLocal &&
        participant != ChatMessage.reactionActorPeer) {
      throw ArgumentError.value(
        participant,
        'participant',
        'Must be "${ChatMessage.reactionActorLocal}" or "${ChatMessage.reactionActorPeer}".',
      );
    }
    if (emoji != null && !MessageReactionCodec.isSupportedEmoji(emoji)) {
      throw ArgumentError.value(emoji, 'emoji', 'Unsupported reaction emoji.');
    }
    await initialize();
    final list = _messagesByConversation[conversationId];
    if (list == null) return;
    final idx = list.indexWhere((m) => m.id == messageId);
    if (idx < 0) return;
    final updated = list[idx].withReaction(
      participant: participant,
      emoji: emoji,
    );
    list[idx] = updated;
    notifyListeners();
    await _persist();
  }

  Future<void> markConversationRead(String conversationId) async {
    await initialize();
    final existing = _conversations[conversationId];
    if (existing == null || existing.unreadCount == 0) return;
    _conversations[conversationId] = existing.copyWith(unreadCount: 0);
    notifyListeners();
    await _persist();
  }

  /// Removes a peer's trusted conversation on explicit unpair/revocation.
  Future<void> removePeerConversation(
    int pairId, {
    bool deleteHistory = false,
  }) async {
    await initialize();
    final id = peerConversationId(pairId);
    final removedDismiss = _dismissedPeerPairIds.remove(pairId);
    if (!_conversations.containsKey(id) && !removedDismiss) return;
    if (deleteHistory) {
      _conversations.remove(id);
      _messagesByConversation.remove(id);
    } else if (_conversations.containsKey(id)) {
      _conversations[id] = _conversations[id]!.copyWith(
        isTrustedPeer: false,
        isOnline: false,
        lastMessage: 'Device unpaired • Trust revoked',
      );
    }
    notifyListeners();
    await _persist();
  }

  Future<void> deleteConversation(String conversationId) async {
    await initialize();
    final existing = _conversations[conversationId];
    final removedConv = _conversations.remove(conversationId);
    final removedMsgs = _messagesByConversation.remove(conversationId);
    if (existing?.pairId != null) {
      _dismissedPeerPairIds.add(existing!.pairId!);
    }
    if (removedConv != null || removedMsgs != null) {
      notifyListeners();
      await _persist();
    }
  }

  Future<void> _persist() {
    if (inMemoryOnly) return Future<void>.value();
    final snapshot = jsonEncode(<String, Object?>{
      'version': _schemaVersion,
      'dismissedPeerPairIds': _dismissedPeerPairIds.toList()..sort(),
      'conversations': _conversations.values.map(_conversationToJson).toList(),
      'messages': _messagesByConversation.map(
        (key, value) => MapEntry(key, value.map(_messageToJson).toList()),
      ),
    });
    final next = _persistChain.then((_) async {
      await storageDirectory.create(recursive: true);
      final tmp = File(
        '${storageDirectory.path}${Platform.pathSeparator}$_fileName.tmp',
      );
      await tmp.writeAsString(snapshot, flush: true);
      final target = _historyFile;
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
    });
    _persistChain = next.catchError((_) {});
    return next;
  }

  static String formatTimeLabel(DateTime time, {DateTime? now}) {
    final local = time.toLocal();
    final ref = (now ?? DateTime.now()).toLocal();
    final diff = ref.difference(local);
    if (diff.inSeconds.abs() < 60 &&
        local.year == ref.year &&
        local.month == ref.month &&
        local.day == ref.day) {
      return 'Just now';
    }
    if (local.year == ref.year &&
        local.month == ref.month &&
        local.day == ref.day) {
      final hour12 =
          local.hour == 0 ? 12 : (local.hour > 12 ? local.hour - 12 : local.hour);
      final minute = local.minute.toString().padLeft(2, '0');
      final meridiem = local.hour >= 12 ? 'pm' : 'am';
      return '$hour12:$minute $meridiem';
    }
    final yesterday = ref.subtract(const Duration(days: 1));
    if (local.year == yesterday.year &&
        local.month == yesterday.month &&
        local.day == yesterday.day) {
      return 'Yesterday';
    }
    const months = <String>[
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    return '${months[local.month - 1]} ${local.day}';
  }

  Map<String, Object?> _conversationToJson(ConversationPreview c) => <String, Object?>{
    'id': c.id,
    'senderName': c.senderName,
    'deviceName': c.deviceName,
    'initials': c.initials,
    'timeLabel': c.timeLabel,
    'lastMessage': c.lastMessage,
    'isOutgoing': c.isOutgoing,
    'unreadCount': c.unreadCount,
    'deviceKind': c.deviceKind.name,
    'attachmentType': c.attachmentType.name,
    'pairId': c.pairId,
    'peerFingerprint': c.peerFingerprint,
    'isTrustedPeer': c.isTrustedPeer,
    'lastActivityEpochMs': c.lastActivityEpochMs,
  };

  ConversationPreview? _conversationFromJson(Map<String, dynamic> map) {
    final id = map['id']?.toString();
    final senderName = map['senderName']?.toString();
    if (id == null || id.isEmpty || senderName == null || senderName.isEmpty) {
      return null;
    }
    final pairIdRaw = map['pairId'];
    final pairId = pairIdRaw is int ? pairIdRaw : null;
    return ConversationPreview(
      id: id,
      senderName: senderName,
      deviceName: map['deviceName']?.toString() ?? 'ChirpDrop Device',
      initials: map['initials']?.toString() ?? initialsFromName(senderName),
      timeLabel: map['timeLabel']?.toString() ?? '',
      lastMessage: map['lastMessage']?.toString() ?? '',
      isOutgoing: map['isOutgoing'] == true,
      unreadCount: (map['unreadCount'] as num?)?.toInt() ?? 0,
      isOnline: false,
      deviceKind: DeviceKind.values.firstWhere(
        (d) => d.name == map['deviceKind'],
        orElse: () => DeviceKind.laptop,
      ),
      gradientColors: avatarGradientForSeed(pairId ?? id),
      attachmentType: PreviewAttachmentType.values.firstWhere(
        (a) => a.name == map['attachmentType'],
        orElse: () => PreviewAttachmentType.none,
      ),
      pairId: pairId,
      peerFingerprint: map['peerFingerprint']?.toString(),
      isTrustedPeer: map['isTrustedPeer'] == true,
      lastActivityEpochMs: (map['lastActivityEpochMs'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, Object?> _messageToJson(ChatMessage m) => <String, Object?>{
    'id': m.id,
    'isSent': m.isSent,
    'timeLabel': m.timeLabel,
    'deliveryState': m.deliveryState.name,
    'dateGroupLabel': m.dateGroupLabel,
    'text': m.text,
    'isEncrypted': m.isEncrypted,
    if (m.timestampEpochMs != null) 'timestampEpochMs': m.timestampEpochMs,
    if (m.failureReason != null) 'failureReason': m.failureReason,
    if (m.protocolMessageKey != null)
      'protocolMessageKey': m.protocolMessageKey,
    if (m.reactions.isNotEmpty) 'reactions': m.reactions,
    if (m.attachment != null)
      'attachment': <String, Object?>{
        'fileName': m.attachment!.fileName,
        'sizeLabel': m.attachment!.sizeLabel,
        'fileType': m.attachment!.fileType.name,
        'fileBytes': m.attachment!.fileBytes,
        'localFilePath': m.attachment!.localFilePath,
        'sha256Hex': m.attachment!.sha256Hex,
      },
    if (m.contactCard != null)
      'contactCard': <String, Object?>{
        'chirpDropId': m.contactCard!.chirpDropId,
        'displayName': m.contactCard!.displayName,
        'about': m.contactCard!.about,
      },
  };

  ChatMessage? _messageFromJson(Map<String, dynamic> map) {
    final id = map['id']?.toString();
    if (id == null || id.isEmpty) return null;
    ChatAttachment? attachment;
    final rawAttach = map['attachment'];
    if (rawAttach is Map) {
      final a = Map<String, dynamic>.from(rawAttach);
      final fileName = a['fileName']?.toString();
      if (fileName != null && fileName.isNotEmpty) {
        attachment = ChatAttachment(
          fileName: fileName,
          sizeLabel: a['sizeLabel']?.toString() ?? '',
          fileType: ChatFileType.values.firstWhere(
            (t) => t.name == a['fileType'],
            orElse: () => inferChatFileType(fileName),
          ),
          fileBytes: (a['fileBytes'] as num?)?.toInt() ?? 0,
          localFilePath: a['localFilePath']?.toString(),
          sha256Hex: a['sha256Hex']?.toString(),
        );
      }
    }
    ChatContactCardData? contactCard;
    final rawCard = map['contactCard'];
    if (rawCard is Map) {
      final cardMap = Map<String, dynamic>.from(rawCard);
      final rawId = cardMap['chirpDropId']?.toString();
      final rawName = cardMap['displayName']?.toString();
      final normalizedId =
          rawId == null ? null : ProfileShareCodec.normalizeChirpDropId(rawId);
      final cleanName =
          rawName == null
              ? null
              : UserProfileValidator.sanitizeDisplayNameOrNull(rawName);
      if (normalizedId != null && cleanName != null) {
        contactCard = ChatContactCardData(
          chirpDropId: normalizedId,
          displayName: cleanName,
          about: UserProfileValidator.sanitizeAbout(
            cardMap['about']?.toString() ?? '',
          ),
        );
      }
    }
    final reactions = <String, String>{};
    final rawReactions = map['reactions'];
    if (rawReactions is Map) {
      for (final entry in rawReactions.entries) {
        final actor = entry.key.toString();
        final emoji = entry.value?.toString();
        if ((actor == ChatMessage.reactionActorLocal ||
                actor == ChatMessage.reactionActorPeer) &&
            emoji != null &&
            MessageReactionCodec.isSupportedEmoji(emoji)) {
          reactions[actor] = emoji;
        }
      }
    }
    return ChatMessage(
      id: id,
      isSent: map['isSent'] == true,
      timeLabel: map['timeLabel']?.toString() ?? '',
      deliveryState: MessageDeliveryState.values.firstWhere(
        (d) => d.name == map['deliveryState'],
        orElse: () => MessageDeliveryState.sent,
      ),
      dateGroupLabel: map['dateGroupLabel']?.toString(),
      text: map['text']?.toString(),
      attachment: attachment,
      contactCard: contactCard,
      isEncrypted: map['isEncrypted'] == true,
      timestampEpochMs: (map['timestampEpochMs'] as num?)?.toInt(),
      failureReason: map['failureReason']?.toString(),
      protocolMessageKey: _nonEmptyStringOrNull(map['protocolMessageKey']),
      reactions:
          reactions.isEmpty
              ? const <String, String>{}
              : Map<String, String>.unmodifiable(reactions),
    );
  }

  static String? _nonEmptyStringOrNull(Object? raw) {
    final s = raw?.toString().trim();
    return (s == null || s.isEmpty) ? null : s;
  }
}

// Re-export Color reference cleanly via Material UI import inside HomeModels.
