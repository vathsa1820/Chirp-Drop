import 'dart:async';
import 'dart:io' show File;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../models/chat_models.dart';
import '../models/home_models.dart';
import '../services/attachment_picker.dart';
import '../services/audio_device_selection.dart';
import '../services/chat/chat_history_store.dart';
import '../services/ggwave/acoustic_text_controller.dart';
import '../services/profile/profile.dart';
import '../services/security/offline_pairing_service.dart';
import '../services/transfer/acoustic_receive_controller.dart';
import '../services/transfer/acoustic_send_controller.dart';
import '../theme/chirpdrop_theme.dart';
import '../widgets/audio_device_dialog.dart';
import '../widgets/chat/acoustic_send_card.dart';
import '../widgets/chat/acoustic_text_bar.dart';
import '../widgets/chat/chat_header.dart';
import '../widgets/chat/chat_message_bubble.dart';
import '../widgets/chat/message_composer.dart';
import '../widgets/chat/offline_pairing_dialog.dart';
import '../widgets/subtle_dark_grid_painter.dart';

/// Real acoustic messaging view for a single trusted contact or local room.
/// Integrates ChirpText (GGWave) messaging, real OFDM file attachments, and
/// offline X25519 + SAS encryption without any simulated data.
class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.conversation,
    required this.onBack,
    this.isEmbeddedDesktop = false,
    this.sendController,
    this.textController,
    this.receiveController,
    this.deviceSelection,
    this.attachmentPicker,
    this.pairingManager,
    this.historyStore,
    this.securitySession,
    this.userProfileStore,
    this.contactBookStore,
    this.isPeerConnected = false,
    this.initialMessages,
    this.onSecuritySessionChanged,
    this.onConversationUpdated,
    this.isExternalRxBusy,
    this.onTextListeningChanged,
    this.onFileSendBusyChanged,
    this.onDeleteConversation,
  });

  final ConversationPreview conversation;
  final VoidCallback onBack;
  final bool isEmbeddedDesktop;
  final AcousticSendController? sendController;
  final AcousticTextController? textController;
  final AcousticReceiveController? receiveController;
  final AudioDeviceSelection? deviceSelection;
  final Future<PickedAttachment?> Function(AttachmentPickSource source)?
  attachmentPicker;
  final OfflinePairingManager? pairingManager;
  final ChatHistoryStore? historyStore;
  final PeerSecuritySession? securitySession;
  final UserProfileStore? userProfileStore;
  final ContactBookStore? contactBookStore;
  final bool isPeerConnected;
  final List<ChatMessage>? initialMessages;
  final ValueChanged<PeerSecuritySession?>? onSecuritySessionChanged;
  final VoidCallback? onConversationUpdated;
  final bool Function()? isExternalRxBusy;
  final ValueChanged<bool>? onTextListeningChanged;
  final ValueChanged<bool>? onFileSendBusyChanged;
  final VoidCallback? onDeleteConversation;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _composerController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  late ChatThreadProfile _thread;
  late List<ChatMessage> _messages;
  late PeerConnectionState _connectionState;

  late AcousticSendController _sendController;
  bool _ownsSendController = false;
  late AcousticTextController _textController;
  bool _ownsTextController = false;
  OfflinePairingManager? _ownedPairingManager;
  PeerSecuritySession? _securitySession;
  late ContactBookStore _contactBookStore;
  bool _ownsContactBookStore = false;

  StreamSubscription<AcousticReceivedTextEvent>? _textRxSub;
  StreamSubscription<AcousticReceivedContactCardEvent>? _contactCardRxSub;
  StreamSubscription<AcousticReceivedReactionEvent>? _reactionRxSub;
  bool _wasListeningText = false;
  bool _wasSendingFile = false;
  bool _recordedSendOutcome = false;
  int _lastSeenCompletedFileCount = 0;

  bool _showAttachmentTray = false;
  bool _canSend = false;
  bool _isPickingAttachment = false;
  PickedAttachment? _pendingAttachment;
  Uint8List? _pendingPreviewBytes;

  @override
  void initState() {
    super.initState();
    _initThreadState();
    _initContactBookStore();
    _setupControllers();
    _composerController.addListener(_onComposerTextChanged);
    _restoreTrustedPeerSession();
  }

  void _initContactBookStore() {
    _contactBookStore =
        widget.contactBookStore ?? ContactBookStore(inMemoryOnly: true);
    _ownsContactBookStore = widget.contactBookStore == null;
    _contactBookStore.addListener(_onContactBookChanged);
    if (!_contactBookStore.isInitialized) {
      unawaited(_contactBookStore.initialize());
    }
  }

  void _onContactBookChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  OfflinePairingManager get _effectivePairingManager =>
      widget.pairingManager ?? (_ownedPairingManager ??= OfflinePairingManager());

  bool get _requiresEncryptionForConversation =>
      widget.conversation.pairId != null;

  bool get _isPlaintextBlockedForMissingTrust =>
      _requiresEncryptionForConversation && _securitySession == null;

  Future<void> _restoreTrustedPeerSession() async {
    final existing = widget.securitySession;
    if (existing != null && existing.record.isVerified) {
      _applySecuritySession(existing, notifyParent: false);
      return;
    }
    final pairId = widget.conversation.pairId;
    if (pairId == null || !widget.conversation.isTrustedPeer) {
      return;
    }
    try {
      final manager = _effectivePairingManager;
      await manager.initialize();
      final record = manager.findPeer(pairId);
      if (record == null || !record.isVerified) {
        if (!mounted) return;
        setState(() {
          _connectionState = PeerConnectionState.pendingTrust;
        });
        return;
      }
      final session = await manager.openVerifiedSession(pairId);
      if (!mounted) return;
      _applySecuritySession(session, notifyParent: true);
    } catch (_) {
      // Unverified or missing keys remain unauthenticated safely.
    }
  }

  void _initThreadState() {
    final storedMessages =
        widget.initialMessages ??
        widget.historyStore?.messagesFor(widget.conversation.id) ??
        const <ChatMessage>[];
    _thread = ChatThreadProfile.fromConversation(
      widget.conversation,
      messages: storedMessages,
    );
    _messages = List<ChatMessage>.from(_thread.initialMessages);
    _securitySession = widget.securitySession;
    if (_securitySession != null && _securitySession!.record.isVerified) {
      _connectionState = PeerConnectionState.verified;
    } else {
      _connectionState = _thread.initialConnectionState;
    }
    _recordedSendOutcome = false;
    _showAttachmentTray = false;
  }

  void _onHistoryStoreChanged() {
    if (!mounted || widget.historyStore == null) return;
    final stored = widget.historyStore!.messagesFor(widget.conversation.id);
    if (stored.isEmpty && _messages.isEmpty) return;
    setState(() {
      _messages = List<ChatMessage>.from(stored);
    });
  }

  void _setupControllers() {
    _sendController =
        widget.sendController ??
        AcousticSendController(
          isExternalTxBusy: () => _textController.isSending,
          inputDeviceId: widget.deviceSelection?.inputDeviceId,
          outputDeviceId: widget.deviceSelection?.outputDeviceId,
        );
    _ownsSendController = widget.sendController == null;
    _sendController.addListener(_onSendControllerChanged);

    _textController =
        widget.textController ??
        AcousticTextController(
          isExternalTxBusy: () => _sendController.isBusy,
          isExternalRxBusy: widget.isExternalRxBusy,
          inputDeviceId: widget.deviceSelection?.inputDeviceId,
          outputDeviceId: widget.deviceSelection?.outputDeviceId,
        );
    _ownsTextController = widget.textController == null;
    _textController.addListener(_onTextControllerChanged);
    _textController.securitySession = _securitySession;
    _sendController.securitySession = _securitySession;
    if (_requiresEncryptionForConversation) {
      if (_ownsTextController) {
        _textController.requireEncryption = true;
      }
      if (_ownsSendController) {
        _sendController.requireEncryption = true;
      }
    }
    _wasListeningText = _textController.isListening;
    _wasSendingFile = _sendController.isBusy;
    _textRxSub = _textController.receivedMessages.listen(_onIncomingAcousticText);
    _contactCardRxSub = _textController.receivedContactCards.listen(
      _onIncomingContactCard,
    );
    _reactionRxSub = _textController.receivedReactions.listen(
      _onIncomingReaction,
    );

    _lastSeenCompletedFileCount =
        widget.receiveController?.completedFiles.length ?? 0;
    widget.receiveController?.addListener(_onReceiveControllerChanged);
    widget.historyStore?.addListener(_onHistoryStoreChanged);
    widget.userProfileStore?.addListener(_onProfileStoreChanged);
    widget.deviceSelection?.addListener(_onDeviceSelectionChanged);
  }

  void _onProfileStoreChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.historyStore != widget.historyStore) {
      oldWidget.historyStore?.removeListener(_onHistoryStoreChanged);
      widget.historyStore?.addListener(_onHistoryStoreChanged);
    }
    if (oldWidget.userProfileStore != widget.userProfileStore) {
      oldWidget.userProfileStore?.removeListener(_onProfileStoreChanged);
      widget.userProfileStore?.addListener(_onProfileStoreChanged);
    }
    if (oldWidget.contactBookStore != widget.contactBookStore) {
      _contactBookStore.removeListener(_onContactBookChanged);
      if (_ownsContactBookStore) {
        _contactBookStore.dispose();
      }
      _initContactBookStore();
    }
    if (oldWidget.deviceSelection != widget.deviceSelection) {
      oldWidget.deviceSelection?.removeListener(_onDeviceSelectionChanged);
      widget.deviceSelection?.addListener(_onDeviceSelectionChanged);
    }
    if (oldWidget.receiveController != widget.receiveController) {
      oldWidget.receiveController?.removeListener(_onReceiveControllerChanged);
      _lastSeenCompletedFileCount =
          widget.receiveController?.completedFiles.length ?? 0;
      widget.receiveController?.addListener(_onReceiveControllerChanged);
    }
    if (oldWidget.conversation.id != widget.conversation.id) {
      _discardPendingAttachment();
      _initThreadState();
      _restoreTrustedPeerSession();
      _scrollToBottom();
    } else if (oldWidget.securitySession != widget.securitySession) {
      _applySecuritySession(widget.securitySession, notifyParent: false);
    }
  }

  void _onDeviceSelectionChanged() {
    final sel = widget.deviceSelection;
    if (sel == null) return;
    _sendController.inputDeviceId = sel.inputDeviceId;
    _sendController.outputDeviceId = sel.outputDeviceId;
    _textController.inputDeviceId = sel.inputDeviceId;
    _textController.outputDeviceId = sel.outputDeviceId;
  }

  @override
  void dispose() {
    final wasListening = _wasListeningText;
    final wasSendingFile = _wasSendingFile;
    _composerController.removeListener(_onComposerTextChanged);
    _composerController.dispose();
    _scrollController.dispose();
    _textRxSub?.cancel();
    _contactCardRxSub?.cancel();
    _reactionRxSub?.cancel();
    _sendController.removeListener(_onSendControllerChanged);
    _textController.removeListener(_onTextControllerChanged);
    widget.receiveController?.removeListener(_onReceiveControllerChanged);
    widget.historyStore?.removeListener(_onHistoryStoreChanged);
    widget.userProfileStore?.removeListener(_onProfileStoreChanged);
    _contactBookStore.removeListener(_onContactBookChanged);
    if (_ownsContactBookStore) {
      _contactBookStore.dispose();
    }
    widget.deviceSelection?.removeListener(_onDeviceSelectionChanged);
    _discardPendingAttachment();
    if (_ownsSendController) {
      _sendController.dispose();
    }
    if (_ownsTextController) {
      _textController.dispose();
    }
    if (wasListening || wasSendingFile) {
      Future<void>.microtask(() {
        if (wasListening) widget.onTextListeningChanged?.call(false);
        if (wasSendingFile) widget.onFileSendBusyChanged?.call(false);
      });
    }
    super.dispose();
  }

  void _onComposerTextChanged() {
    final nextCanSend = _composerController.text.trim().isNotEmpty;
    if (nextCanSend != _canSend) {
      setState(() => _canSend = nextCanSend);
    }
  }

  void _onSendControllerChanged() {
    final isBusy = _sendController.isBusy;
    if (isBusy != _wasSendingFile) {
      _wasSendingFile = isBusy;
      widget.onFileSendBusyChanged?.call(isBusy);
    }
    final phase = _sendController.phase;
    final fileName = _sendController.fileName;
    if (phase == AcousticSendPhase.completed &&
        !_recordedSendOutcome &&
        fileName != null) {
      _recordedSendOutcome = true;
      _appendSentRealFileBubble(
        fileName: fileName,
        totalBytes: _sendController.totalBytes,
        sha256Hex: _sendController.sha256Hex,
        localFilePath: _pendingAttachment?.path,
        previewBytes: _pendingPreviewBytes,
        isEncrypted: _sendController.securitySession != null,
        protocolMessageKey: _sendController.protocolMessageKey,
      );
      _pendingAttachment = null;
      _pendingPreviewBytes = null;
    } else if ((phase == AcousticSendPhase.error ||
            phase == AcousticSendPhase.cancelled) &&
        !_recordedSendOutcome &&
        fileName != null) {
      _recordedSendOutcome = true;
      _appendFailedFileBubble(
        fileName: fileName,
        totalBytes: _sendController.totalBytes,
        sha256Hex: _sendController.sha256Hex,
        failureReason:
            _sendController.errorMessage ??
            (phase == AcousticSendPhase.cancelled
                ? 'Acoustic file transfer cancelled'
                : 'Acoustic file transfer failed'),
        isEncrypted: _sendController.securitySession != null,
      );
      _pendingAttachment = null;
      _pendingPreviewBytes = null;
    } else if (isBusy) {
      _recordedSendOutcome = false;
    }
    if (mounted) {
      setState(() {});
    }
  }

  void _onTextControllerChanged() {
    final listening = _textController.isListening;
    if (listening != _wasListeningText) {
      _wasListeningText = listening;
      widget.onTextListeningChanged?.call(listening);
    }
    if (mounted) {
      setState(() {});
    }
  }

  void _applySecuritySession(
    PeerSecuritySession? session, {
    required bool notifyParent,
  }) {
    final verified = session != null && session.record.isVerified;
    _securitySession = verified ? session : null;
    _textController.securitySession = _securitySession;
    _sendController.securitySession = _securitySession;
    if (_requiresEncryptionForConversation) {
      if (_ownsTextController) {
        _textController.requireEncryption = true;
      }
      if (_ownsSendController) {
        _sendController.requireEncryption = true;
      }
    }
    if (mounted) {
      setState(() {
        _connectionState =
            verified
                ? PeerConnectionState.verified
                : (widget.conversation.pairId != null
                    ? PeerConnectionState.pendingTrust
                    : PeerConnectionState.offlineAcoustic);
      });
    }
    if (notifyParent) {
      widget.onSecuritySessionChanged?.call(_securitySession);
    }
  }

  Future<void> _openPairingDialog() async {
    final manager = _effectivePairingManager;
    final selectedSession = await showOfflinePairingDialog(
      context,
      manager: manager,
      activeSession: _securitySession,
    );
    if (!mounted) return;

    if (selectedSession != null && selectedSession.record.isVerified) {
      _applySecuritySession(selectedSession, notifyParent: true);
      if (widget.historyStore != null) {
        await widget.historyStore!.upsertTrustedPeer(selectedSession.record);
        widget.onConversationUpdated?.call();
      }
      _showSnackBar(
        'Verified E2E active with ${selectedSession.record.peerName} '
        '(${selectedSession.record.cipherSuite.displayName}).',
      );
    } else if (_securitySession != null &&
        manager.findPeer(_securitySession!.record.pairId) == null) {
      // Unpaired via the pairing dialog
      final oldPairId = _securitySession!.record.pairId;
      _applySecuritySession(null, notifyParent: true);
      if (widget.historyStore != null) {
        await widget.historyStore!.removePeerConversation(oldPairId);
        widget.onConversationUpdated?.call();
      }
      _showSnackBar('Pairing removed and keys wiped.');
    } else {
      widget.onConversationUpdated?.call();
    }
  }

  void _onIncomingAcousticText(AcousticReceivedTextEvent event) {
    if (!mounted) return;
    if (ProfileShareCodec.isProfileShareFrame(event.text)) {
      // Strictly gate profile updates behind verified encrypted sessions;
      // reject any unauthenticated or malformed frames silently.
      final session = _securitySession;
      if (!_textController.isEncrypted ||
          session == null ||
          !session.record.isVerified) {
        return;
      }
      final parsed = ProfileShareCodec.tryParse(event.text);
      if (parsed == null) {
        return;
      }
      unawaited(_applyVerifiedPeerProfile(session, parsed));
      return;
    }
    final incomingMsg = ChatMessage(
      id: 'rx_text_${event.receivedAt.microsecondsSinceEpoch}',
      isSent: false,
      timeLabel: ChatHistoryStore.formatTimeLabel(event.receivedAt),
      deliveryState: MessageDeliveryState.verified,
      text: event.text,
      isEncrypted: _textController.isEncrypted,
      timestampEpochMs: event.receivedAt.millisecondsSinceEpoch,
      protocolMessageKey: event.protocolMessageKey,
    );
    setState(() {
      if (!_messages.any((m) => m.id == incomingMsg.id)) {
        _messages.add(incomingMsg);
      }
    });
    unawaited(
      _persistMessage(
        incomingMsg,
        incrementUnread: false,
        timestamp: event.receivedAt,
      ),
    );
    _scrollToBottom();
  }

  Future<void> _applyVerifiedPeerProfile(
    PeerSecuritySession session,
    SharedUserProfilePayload parsed,
  ) async {
    final profileStore = widget.userProfileStore;
    if (profileStore == null) return;
    final updated = await profileStore.applyVerifiedPeerProfile(
      pairId: session.pairId,
      payload: parsed,
    );
    if (updated == null || !mounted) return;
    setState(() {});
    widget.onConversationUpdated?.call();
    _showSnackBar('Updated profile for ${updated.displayName}');
  }

  Future<void> _shareLocalProfileWithPeer() async {
    final profileStore = widget.userProfileStore;
    final session = _securitySession;
    if (profileStore == null ||
        session == null ||
        !session.record.isVerified ||
        _textController.isSending) {
      return;
    }
    await profileStore.initialize();
    if (widget.deviceSelection != null) {
      _textController.inputDeviceId = widget.deviceSelection!.inputDeviceId;
      _textController.outputDeviceId = widget.deviceSelection!.outputDeviceId;
    }
    final result = await _textController.sendProfileUpdate(profileStore.profile);
    if (!mounted) return;
    if (result.succeeded) {
      _showSnackBar(
        'Shared encrypted profile to ${session.record.peerName}',
      );
    } else if (result.errorMessage != null) {
      _showSnackBar(result.errorMessage!);
    }
  }

  void _onIncomingContactCard(AcousticReceivedContactCardEvent event) {
    if (!mounted) return;
    final session = _securitySession;
    if (!_textController.isEncrypted ||
        session == null ||
        !session.record.isVerified) {
      return;
    }
    final incomingMsg = ChatMessage(
      id: 'rx_card_${event.receivedAt.microsecondsSinceEpoch}',
      isSent: false,
      timeLabel: ChatHistoryStore.formatTimeLabel(event.receivedAt),
      deliveryState: MessageDeliveryState.verified,
      contactCard: ChatContactCardData.fromPayload(event.contactCard),
      isEncrypted: true,
      timestampEpochMs: event.receivedAt.millisecondsSinceEpoch,
      protocolMessageKey: event.protocolMessageKey,
    );
    setState(() {
      if (!_messages.any((m) => m.id == incomingMsg.id)) {
        _messages.add(incomingMsg);
      }
    });
    unawaited(
      _persistMessage(
        incomingMsg,
        incrementUnread: false,
        timestamp: event.receivedAt,
      ),
    );
    _scrollToBottom();
  }

  void _onIncomingReaction(AcousticReceivedReactionEvent event) {
    if (!mounted) return;
    final session = _securitySession;
    if (!_textController.isEncrypted ||
        session == null ||
        !session.record.isVerified) {
      return;
    }
    final idx = _messages.indexWhere(
      (m) => m.protocolMessageKey == event.targetProtocolMessageKey,
    );
    if (idx < 0) return;

    final target = _messages[idx];
    final updated = target.withReaction(
      participant: ChatMessage.reactionActorPeer,
      emoji: event.emoji,
    );
    setState(() {
      _messages[idx] = updated;
    });
    unawaited(
      widget.historyStore?.updateMessageReaction(
        widget.conversation.id,
        target.id,
        participant: ChatMessage.reactionActorPeer,
        emoji: event.emoji,
      ),
    );
  }

  Future<void> _toggleLocalReaction(ChatMessage msg, String emoji) async {
    final session = _securitySession;
    if (session == null || !session.record.isVerified) {
      _showSnackBar('Pair and verify SAS before sending message reactions.');
      return;
    }
    final key = msg.protocolMessageKey;
    if (key == null || key.isEmpty) {
      return;
    }
    if (_textController.isSending || _sendController.isBusy) {
      _showSnackBar('Wait for the active acoustic transmission to finish.');
      return;
    }

    if (widget.deviceSelection != null) {
      _textController.inputDeviceId = widget.deviceSelection!.inputDeviceId;
      _textController.outputDeviceId = widget.deviceSelection!.outputDeviceId;
    }

    final nextEmoji = msg.localReaction == emoji ? null : emoji;
    final result = await _textController.sendReaction(
      protocolMessageKey: key,
      emoji: nextEmoji,
    );
    if (!mounted) return;

    if (result.succeeded) {
      setState(() {
        final idx = _messages.indexWhere((m) => m.id == msg.id);
        if (idx >= 0) {
          _messages[idx] = _messages[idx].withReaction(
            participant: ChatMessage.reactionActorLocal,
            emoji: nextEmoji,
          );
        }
      });
      await widget.historyStore?.updateMessageReaction(
        widget.conversation.id,
        msg.id,
        participant: ChatMessage.reactionActorLocal,
        emoji: nextEmoji,
      );
    } else if (result.errorMessage != null) {
      _showSnackBar(result.errorMessage!);
    }
  }

  Future<void> _saveOrUpdateContactFromMessage(ChatContactCardData card) async {
    final existedBefore = _contactBookStore.findByChirpDropId(card.chirpDropId);
    final saved = await _contactBookStore.upsertFromPayload(
      card.toPayload(),
      sourcePairId: _securitySession?.pairId,
    );
    if (!mounted) return;
    _showSnackBar(
      existedBefore != null
          ? 'Updated saved contact: ${saved.displayName}'
          : 'Saved contact: ${saved.displayName}',
    );
  }

  Future<void> _shareContactCardWithPeer() async {
    final session = _securitySession;
    if (session == null || !session.record.isVerified) {
      _showSnackBar(
        'Pair and verify SAS before sharing your contact card.',
      );
      return;
    }
    if (_textController.isSending || _sendController.isBusy) {
      _showSnackBar('Wait for the active acoustic transmission to finish.');
      return;
    }
    final profileStore = widget.userProfileStore;
    if (profileStore == null) {
      _showSnackBar('Local profile store is unavailable.');
      return;
    }
    await profileStore.initialize();
    if (!mounted) return;

    if (widget.deviceSelection != null) {
      _textController.inputDeviceId = widget.deviceSelection!.inputDeviceId;
      _textController.outputDeviceId = widget.deviceSelection!.outputDeviceId;
    }

    final payload = ContactCardPayload.fromProfile(profileStore.profile);
    final now = DateTime.now();
    final messageId = 'tx_card_${now.microsecondsSinceEpoch}';
    final pendingMessage = ChatMessage(
      id: messageId,
      isSent: true,
      timeLabel: ChatHistoryStore.formatTimeLabel(now),
      deliveryState: MessageDeliveryState.sending,
      contactCard: ChatContactCardData.fromPayload(payload),
      isEncrypted: true,
      timestampEpochMs: now.millisecondsSinceEpoch,
    );

    setState(() {
      _showAttachmentTray = false;
      _messages.add(pendingMessage);
    });
    await _persistMessage(pendingMessage, timestamp: now);
    _scrollToBottom();

    final result = await _textController.sendContactCard(payload);
    if (!mounted) return;

    if (result.succeeded) {
      setState(() {
        final idx = _messages.indexWhere((m) => m.id == messageId);
        if (idx >= 0) {
          _messages[idx] = _messages[idx].copyWith(
            deliveryState: MessageDeliveryState.sent,
            protocolMessageKey: result.protocolMessageKey,
            clearFailureReason: true,
          );
        }
      });
      await widget.historyStore?.updateMessageDelivery(
        widget.conversation.id,
        messageId,
        MessageDeliveryState.sent,
        protocolMessageKey: result.protocolMessageKey,
      );
      widget.onConversationUpdated?.call();
      _showSnackBar('Shared contact card to ${session.record.peerName}');
    } else {
      final reason =
          result.errorMessage ?? 'Contact card transmission failed.';
      setState(() {
        final idx = _messages.indexWhere((m) => m.id == messageId);
        if (idx >= 0) {
          _messages[idx] = _messages[idx].copyWith(
            deliveryState: MessageDeliveryState.failed,
            failureReason: reason,
          );
        }
      });
      await widget.historyStore?.updateMessageDelivery(
        widget.conversation.id,
        messageId,
        MessageDeliveryState.failed,
        failureReason: reason,
      );
      widget.onConversationUpdated?.call();
      _showSnackBar(reason);
    }
  }

  void _onReceiveControllerChanged() {
    final rx = widget.receiveController;
    if (!mounted || rx == null) return;
    final completed = rx.completedFiles;
    if (completed.length <= _lastSeenCompletedFileCount) return;

    final addedMessages = <ChatMessage>[];
    for (int i = _lastSeenCompletedFileCount; i < completed.length; i++) {
      final rec = completed[i];
      final fileType = inferChatFileType(rec.fileName);
      Uint8List? previewBytes;
      if (fileType == ChatFileType.image && rec.totalBytes <= 8 * 1024 * 1024) {
        try {
          final file = File(rec.savedFilePath);
          if (file.existsSync()) {
            previewBytes = file.readAsBytesSync();
          }
        } catch (_) {}
      }
      final msg = ChatMessage(
        id: 'rx_file_${rec.completedAtUtc.microsecondsSinceEpoch}_$i',
        isSent: false,
        timeLabel: ChatHistoryStore.formatTimeLabel(rec.completedAtUtc),
        deliveryState: MessageDeliveryState.verified,
        isEncrypted: rx.isEncrypted,
        timestampEpochMs: rec.completedAtUtc.millisecondsSinceEpoch,
        protocolMessageKey: rec.protocolMessageKey,
        attachment: ChatAttachment(
          fileName: rec.fileName,
          sizeLabel: formatByteSizeLabel(rec.totalBytes),
          fileType: fileType,
          fileBytes: rec.totalBytes,
          localFilePath: rec.savedFilePath,
          previewBytes: previewBytes,
          sha256Hex: rec.sha256Hex,
          metaLabel: 'SHA-256 verified',
        ),
      );
      if (!_messages.any((m) => m.id == msg.id)) {
        addedMessages.add(msg);
      }
      unawaited(
        _persistMessage(msg, timestamp: rec.completedAtUtc),
      );
    }
    _lastSeenCompletedFileCount = completed.length;
    if (addedMessages.isNotEmpty) {
      setState(() {
        _messages.addAll(addedMessages);
      });
      _scrollToBottom();
    }
  }

  Future<void> _persistMessage(
    ChatMessage message, {
    bool incrementUnread = false,
    DateTime? timestamp,
  }) async {
    final store = widget.historyStore;
    if (store == null) return;
    await store.appendMessage(
      widget.conversation.id,
      message,
      incrementUnread: incrementUnread,
      timestamp: timestamp,
    );
    widget.onConversationUpdated?.call();
  }

  void _appendFailedFileBubble({
    required String fileName,
    required int totalBytes,
    String? sha256Hex,
    required String failureReason,
    bool isEncrypted = false,
  }) {
    if (!mounted) return;
    final now = DateTime.now();
    final fileType = inferChatFileType(fileName);
    final failedMsg = ChatMessage(
      id: 'fail_tx_${now.microsecondsSinceEpoch}',
      isSent: true,
      timeLabel: ChatHistoryStore.formatTimeLabel(now),
      deliveryState: MessageDeliveryState.failed,
      isEncrypted: isEncrypted,
      timestampEpochMs: now.millisecondsSinceEpoch,
      failureReason: failureReason,
      attachment: ChatAttachment(
        fileName: fileName,
        sizeLabel: formatByteSizeLabel(totalBytes),
        fileType: fileType,
        fileBytes: totalBytes,
        sha256Hex: sha256Hex,
      ),
    );
    setState(() {
      _messages.add(failedMsg);
    });
    unawaited(_persistMessage(failedMsg, timestamp: now));
    _scrollToBottom();
  }

  void _appendSentRealFileBubble({
    required String fileName,
    required int totalBytes,
    String? sha256Hex,
    String? localFilePath,
    Uint8List? previewBytes,
    bool isEncrypted = false,
    String? protocolMessageKey,
  }) {
    if (!mounted) return;
    final now = DateTime.now();
    final fileType = inferChatFileType(fileName);
    final sentMsg = ChatMessage(
      id: 'real_tx_${now.microsecondsSinceEpoch}',
      isSent: true,
      timeLabel: ChatHistoryStore.formatTimeLabel(now),
      deliveryState: MessageDeliveryState.verified,
      isEncrypted: isEncrypted,
      timestampEpochMs: now.millisecondsSinceEpoch,
      protocolMessageKey: protocolMessageKey,
      attachment: ChatAttachment(
        fileName: fileName,
        sizeLabel: formatByteSizeLabel(totalBytes),
        fileType: fileType,
        fileBytes: totalBytes,
        localFilePath: localFilePath,
        previewBytes: previewBytes,
        sha256Hex: sha256Hex,
        metaLabel: 'OFDM Audio • ${_sendController.totalChunks} chunk(s)',
      ),
    );
    setState(() {
      _messages.add(sentMsg);
    });
    unawaited(_persistMessage(sentMsg, timestamp: now));
    _scrollToBottom();
  }

  Future<void> _sendTextMessage() async {
    final trimmed = _composerController.text.trim();
    if (trimmed.isEmpty || _textController.isSending) return;
    if (_isPlaintextBlockedForMissingTrust) {
      _showSnackBar(
        'Encryption required for ${widget.conversation.senderName}. Pair & verify SAS before sending.',
      );
      return;
    }

    if (widget.deviceSelection != null) {
      _textController.inputDeviceId =
          widget.deviceSelection!.inputDeviceId;
      _textController.outputDeviceId =
          widget.deviceSelection!.outputDeviceId;
    }

    final now = DateTime.now();
    final messageId = 'msg_${now.microsecondsSinceEpoch}';
    final pendingMessage = ChatMessage(
      id: messageId,
      isSent: true,
      timeLabel: ChatHistoryStore.formatTimeLabel(now),
      deliveryState: MessageDeliveryState.sending,
      text: trimmed,
      isEncrypted: _textController.isEncrypted,
      timestampEpochMs: now.millisecondsSinceEpoch,
    );

    _composerController.clear();
    setState(() {
      _messages.add(pendingMessage);
    });
    await _persistMessage(pendingMessage, timestamp: now);
    _scrollToBottom();

    await _transmitTextForMessage(messageId, trimmed);
  }

  Future<void> _retryTextMessage(ChatMessage failedMsg) async {
    final text = failedMsg.text?.trim();
    if (text == null || text.isEmpty || _textController.isSending) return;
    if (_isPlaintextBlockedForMissingTrust) {
      _showSnackBar(
        'Verify SAS pairing for ${widget.conversation.senderName} before retrying.',
      );
      return;
    }
    setState(() {
      final idx = _messages.indexWhere((m) => m.id == failedMsg.id);
      if (idx >= 0) {
        _messages[idx] = _messages[idx].copyWith(
          deliveryState: MessageDeliveryState.sending,
          clearFailureReason: true,
        );
      }
    });
    await widget.historyStore?.updateMessageDelivery(
      widget.conversation.id,
      failedMsg.id,
      MessageDeliveryState.sending,
    );
    await _transmitTextForMessage(failedMsg.id, text);
  }

  Future<void> _transmitTextForMessage(String messageId, String text) async {
    final result = await _textController.sendText(text);
    if (!mounted) return;

    if (result.succeeded) {
      setState(() {
        final idx = _messages.indexWhere((m) => m.id == messageId);
        if (idx >= 0) {
          _messages[idx] = _messages[idx].copyWith(
            deliveryState: MessageDeliveryState.sent,
            protocolMessageKey: result.protocolMessageKey,
            clearFailureReason: true,
          );
        }
      });
      await widget.historyStore?.updateMessageDelivery(
        widget.conversation.id,
        messageId,
        MessageDeliveryState.sent,
        protocolMessageKey: result.protocolMessageKey,
      );
      widget.onConversationUpdated?.call();
    } else {
      final reason =
          result.errorMessage ?? 'Acoustic ChirpText transmission failed.';
      setState(() {
        final idx = _messages.indexWhere((m) => m.id == messageId);
        if (idx >= 0) {
          _messages[idx] = _messages[idx].copyWith(
            deliveryState: MessageDeliveryState.failed,
            failureReason: reason,
          );
        }
      });
      await widget.historyStore?.updateMessageDelivery(
        widget.conversation.id,
        messageId,
        MessageDeliveryState.failed,
        failureReason: reason,
      );
      widget.onConversationUpdated?.call();
      _showSnackBar(reason);
    }
  }

  Future<void> _toggleTextListening() async {
    if (_textController.isListening) {
      await _textController.stopListening();
      return;
    }
    if (_isPlaintextBlockedForMissingTrust) {
      _showSnackBar(
        'Verify SAS pairing for ${widget.conversation.senderName} before listening.',
      );
      return;
    }
    if (widget.receiveController?.isListening ?? false) {
      _showSnackBar(
        'Stop File Transfer receiver before starting ChirpText Listen.',
      );
      return;
    }
    if (widget.deviceSelection != null) {
      _textController.inputDeviceId =
          widget.deviceSelection!.inputDeviceId;
      _textController.outputDeviceId =
          widget.deviceSelection!.outputDeviceId;
    }
    final started = await _textController.startListening();
    if (!mounted) return;
    if (!started && _textController.lastErrorMessage != null) {
      _showSnackBar(_textController.lastErrorMessage!);
    }
  }

  Future<void> _pickAndSendRealFile() async {
    if (_sendController.isBusy || _isPickingAttachment) return;
    if (_isPlaintextBlockedForMissingTrust) {
      _showSnackBar(
        'Verify SAS pairing for ${widget.conversation.senderName} before sending files.',
      );
      return;
    }
    if (widget.deviceSelection != null) {
      _sendController.inputDeviceId =
          widget.deviceSelection!.inputDeviceId;
      _sendController.outputDeviceId =
          widget.deviceSelection!.outputDeviceId;
    }
    setState(() => _showAttachmentTray = false);
    _recordedSendOutcome = false;
    final ok = await _sendController.pickAndSendFile();
    if (!mounted) return;
    if (!ok &&
        _sendController.phase == AcousticSendPhase.error &&
        _sendController.errorMessage != null) {
      _showSnackBar(_sendController.errorMessage!);
    }
  }

  Future<void> _pickAttachmentPreview(AttachmentPickSource source) async {
    if (_sendController.isBusy || _isPickingAttachment) return;
    setState(() {
      _showAttachmentTray = false;
      _isPickingAttachment = true;
    });
    try {
      final picker =
          widget.attachmentPicker ??
          (src) => AttachmentPickerService.pickAttachment(source: src);
      final picked = await picker(source);
      if (!mounted) return;
      if (picked == null) {
        return;
      }

      Uint8List? imageBytes;
      if (inferChatFileType(picked.fileName) == ChatFileType.image &&
          picked.sizeBytes <= 8 * 1024 * 1024) {
        try {
          imageBytes = await picked.file.readAsBytes();
        } catch (_) {}
      }

      if (!mounted) return;
      _discardPendingAttachment(excludePath: picked.path);
      setState(() {
        _pendingAttachment = picked;
        _pendingPreviewBytes = imageBytes;
      });
    } catch (e) {
      if (!mounted) return;
      _showSnackBar('Could not open attachment: $e');
    } finally {
      if (mounted) {
        setState(() => _isPickingAttachment = false);
      }
    }
  }

  void _discardPendingAttachment({String? excludePath}) {
    final prev = _pendingAttachment;
    _pendingAttachment = null;
    _pendingPreviewBytes = null;
    if (prev != null && prev.isTemporary && prev.path != excludePath) {
      unawaited(AttachmentPickerService.cleanupTemporaryPath(prev.path));
    }
  }

  Future<void> _confirmAndSendPendingAttachment() async {
    final pending = _pendingAttachment;
    if (pending == null || _sendController.isBusy) return;
    if (_isPlaintextBlockedForMissingTrust) {
      _showSnackBar(
        'Verify SAS pairing for ${widget.conversation.senderName} before sending attachments.',
      );
      return;
    }
    if (widget.deviceSelection != null) {
      _sendController.inputDeviceId =
          widget.deviceSelection!.inputDeviceId;
      _sendController.outputDeviceId =
          widget.deviceSelection!.outputDeviceId;
    }

    _recordedSendOutcome = false;
    final ok = await _sendController.sendFile(pending.file);
    if (!mounted) return;
    if (!ok &&
        _sendController.phase == AcousticSendPhase.error &&
        _sendController.errorMessage != null) {
      _showSnackBar(_sendController.errorMessage!);
    }
    if (pending.isTemporary) {
      unawaited(AttachmentPickerService.cleanupTemporaryPath(pending.path));
    }
  }

  Widget? _buildPendingAttachmentPreviewCard() {
    final attachment = _pendingAttachment;
    if (attachment == null) return null;
    final fileType = inferChatFileType(attachment.fileName);
    final isImage = fileType == ChatFileType.image;
    final previewBytes = _pendingPreviewBytes;
    final hasImageBytes =
        isImage && previewBytes != null && previewBytes.isNotEmpty;
    final hasImageFile =
        isImage && !hasImageBytes && File(attachment.path).existsSync();
    final isGif = attachment.fileName.toLowerCase().endsWith('.gif');

    return Container(
      key: const ValueKey('pending_attachment_preview_card'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: ChirpColors.indigoCardBase,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: ChirpColors.indigoPillBorder.withValues(alpha: 0.72),
        ),
      ),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Container(
              width: 56,
              height: 56,
              color: ChirpColors.cardSurface,
              child:
                  hasImageBytes
                      ? Image.memory(
                        previewBytes,
                        width: 56,
                        height: 56,
                        cacheWidth: isGif ? null : 224,
                        fit: BoxFit.cover,
                        errorBuilder:
                            (context, error, stackTrace) =>
                                _previewFallbackIcon(fileType),
                      )
                      : hasImageFile
                      ? Image.file(
                        attachment.file,
                        width: 56,
                        height: 56,
                        cacheWidth: isGif ? null : 224,
                        fit: BoxFit.cover,
                        errorBuilder:
                            (context, error, stackTrace) =>
                                _previewFallbackIcon(fileType),
                      )
                      : _previewFallbackIcon(fileType),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  attachment.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${formatByteSizeLabel(attachment.sizeBytes)} • '
                  '${isImage ? 'Original bytes' : 'Ready to send'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            key: const ValueKey('cancel_pending_attachment_button'),
            tooltip: 'Cancel attachment',
            onPressed: () {
              setState(_discardPendingAttachment);
            },
            icon: const Icon(
              Icons.close_rounded,
              color: ChirpColors.textSecondary,
              size: 18,
            ),
          ),
          ElevatedButton.icon(
            key: const ValueKey('send_pending_attachment_button'),
            onPressed:
                _sendController.isBusy ? null : _confirmAndSendPendingAttachment,
            style: ElevatedButton.styleFrom(
              backgroundColor: ChirpColors.pillLight,
              foregroundColor: ChirpColors.pillDarkText,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            icon: const Icon(Icons.graphic_eq_rounded, size: 16),
            label: const Text(
              'Send',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  Widget _previewFallbackIcon(ChatFileType type) {
    final IconData icon = switch (type) {
      ChatFileType.image => Icons.image_rounded,
      ChatFileType.video => Icons.videocam_rounded,
      ChatFileType.pdf => Icons.picture_as_pdf_rounded,
      ChatFileType.zip => Icons.folder_zip_rounded,
      ChatFileType.document => Icons.insert_drive_file_rounded,
    };
    return Center(
      child: Icon(icon, color: ChirpColors.headerMint, size: 24),
    );
  }

  void _showSnackBar(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          backgroundColor: ChirpColors.cardElevated,
          content: Text(
            text,
            style: const TextStyle(color: ChirpColors.textPrimary),
          ),
        ),
      );
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final peerProfile =
        widget.conversation.pairId != null
            ? widget.userProfileStore?.profileForPeer(
              widget.conversation.pairId!,
            )
            : null;
    final screen = Stack(
      children: [
        const Positioned.fill(
          child: CustomPaint(painter: SubtleDarkGridPainter()),
        ),
        SafeArea(
          bottom: false,
          child: Column(
            children: [
              ChatHeader(
                thread: _thread,
                connectionState: _connectionState,
                isEncrypted: _securitySession != null,
                isPeerConnected:
                    widget.isPeerConnected || widget.conversation.isOnline,
                peerDisplayNameOverride: peerProfile?.displayName,
                peerChirpId: peerProfile?.chirpDropId,
                peerAbout: peerProfile?.about,
                onOpenPairing: _openPairingDialog,
                onShareProfile:
                    (_securitySession != null &&
                            _securitySession!.record.isVerified &&
                            widget.userProfileStore != null)
                        ? _shareLocalProfileWithPeer
                        : null,
                onDeleteConversation: widget.onDeleteConversation,
                onBack: widget.onBack,
                showBackButton: !widget.isEmbeddedDesktop,
              ),
              if (_isPlaintextBlockedForMissingTrust)
                Container(
                  key: const ValueKey('encryption_blocked_banner'),
                  margin: const EdgeInsets.fromLTRB(14, 0, 14, 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF331B20),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: const Color(0xFFE06C75).withValues(alpha: 0.45),
                    ),
                  ),
                  child: const Row(
                    children: [
                      Icon(
                        Icons.lock_outline_rounded,
                        size: 15,
                        color: Color(0xFFF3B7BC),
                      ),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Verification required — plain text blocked until SAS pairing is confirmed.',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Color(0xFFF3B7BC),
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              else if (!_requiresEncryptionForConversation &&
                  _securitySession == null)
                Container(
                  key: const ValueKey('unencrypted_room_warning'),
                  margin: const EdgeInsets.fromLTRB(14, 0, 14, 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF282114),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: const Color(0xFFF5B041).withValues(alpha: 0.4),
                    ),
                  ),
                  child: const Row(
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 14,
                        color: Color(0xFFF5B041),
                      ),
                      SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          'Unencrypted Acoustic Room • Nearby listeners can hear plaintext',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Color(0xFFFCE4B8),
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child:
                    _messages.isEmpty
                        ? _EmptyChatTimeline(
                          peerName: _thread.peerName,
                          isEncrypted: _securitySession != null,
                        )
                        : ListView.builder(
                          controller: _scrollController,
                          padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
                          itemCount: _messages.length,
                          itemBuilder: (context, index) {
                            final msg = _messages[index];
                            final savedContact =
                                msg.contactCard != null
                                    ? _contactBookStore.findByChirpDropId(
                                      msg.contactCard!.chirpDropId,
                                    )
                                    : null;
                            final canReact =
                                _securitySession != null &&
                                _securitySession!.record.isVerified &&
                                msg.protocolMessageKey != null &&
                                msg.protocolMessageKey!.isNotEmpty;
                            return ChatMessageBubble(
                              message: msg,
                              savedContact: savedContact,
                              onSelectReaction:
                                  canReact
                                      ? (emoji) => unawaited(
                                        _toggleLocalReaction(msg, emoji),
                                      )
                                      : null,
                              onSaveContact:
                                  msg.contactCard != null && !msg.isSent
                                      ? () => unawaited(
                                        _saveOrUpdateContactFromMessage(
                                          msg.contactCard!,
                                        ),
                                      )
                                      : null,
                              onRetry:
                                  msg.isSent &&
                                          msg.deliveryState ==
                                              MessageDeliveryState.failed &&
                                          !msg.hasFilePayload &&
                                          msg.contactCard == null
                                      ? () => _retryTextMessage(msg)
                                      : null,
                            );
                          },
                        ),
              ),
              AcousticSendCard(controller: _sendController),
              AcousticTextBar(
                controller: _textController,
                onToggleListening: _toggleTextListening,
                onOpenAudioSettings:
                    widget.deviceSelection == null
                        ? null
                        : () => showAudioDeviceDialog(
                          context,
                          selection: widget.deviceSelection!,
                          lockInputSelection:
                              _textController.isListening ||
                              (widget.receiveController?.isListening ?? false),
                          lockOutputSelection:
                              _sendController.isBusy ||
                              _textController.isSending,
                        ),
              ),
              MessageComposer(
                controller: _composerController,
                canSend: _canSend,
                showAttachmentTray: _showAttachmentTray,
                connectionState: _connectionState,
                onToggleAttachmentTray: () {
                  setState(() => _showAttachmentTray = !_showAttachmentTray);
                },
                onSendText: _sendTextMessage,
                onPickRealFile: _pickAndSendRealFile,
                onPickGalleryImage:
                    () => _pickAttachmentPreview(AttachmentPickSource.gallery),
                onPickDocumentFile:
                    () => _pickAttachmentPreview(AttachmentPickSource.document),
                onShareContactCard:
                    (_securitySession != null &&
                            _securitySession!.record.isVerified)
                        ? () => unawaited(_shareContactCardWithPeer())
                        : null,
                pendingAttachmentPreview: _buildPendingAttachmentPreviewCard(),
                isSendingRealFile:
                    _sendController.isBusy || _isPickingAttachment,
                isSendingAcousticText: _textController.isSending,
              ),
            ],
          ),
        ),
      ],
    );

    if (widget.isEmbeddedDesktop) {
      return DecoratedBox(
        decoration: const BoxDecoration(color: ChirpColors.canvas),
        child: screen,
      );
    }

    return Scaffold(backgroundColor: ChirpColors.canvas, body: screen);
  }
}

class _EmptyChatTimeline extends StatelessWidget {
  const _EmptyChatTimeline({
    required this.peerName,
    required this.isEncrypted,
  });

  final String peerName;
  final bool isEncrypted;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 340),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: ChirpColors.cardElevated,
                  border: Border.all(color: ChirpColors.cardBorder),
                ),
                child: Icon(
                  isEncrypted ? Icons.lock_outline_rounded : Icons.chat_bubble_outline_rounded,
                  color: ChirpColors.headerMint,
                  size: 22,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'No messages with $peerName yet',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: ChirpColors.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                isEncrypted
                    ? 'Tap Listen on ChirpText to hear encrypted acoustic messages, or send text and files below.'
                    : 'Tap Listen on ChirpText below to receive nearby messages, or attach a file to transmit acoustically.',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: ChirpColors.textSecondary,
                  fontSize: 12.5,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
