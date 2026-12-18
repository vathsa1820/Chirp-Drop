import 'dart:async';
import 'dart:io' show File;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../models/chat_models.dart';
import '../models/home_models.dart';
import '../services/attachment_picker.dart';
import '../services/audio_device_selection.dart';
import '../services/chat/chat_history_store.dart';
import '../services/discovery/acoustic_discovery_service.dart';
import '../services/ggwave/acoustic_text_controller.dart';
import '../services/profile/profile.dart';
import '../services/security/automatic_pairing_service.dart';
import '../services/security/offline_pairing_service.dart';
import '../services/transfer/acoustic_receive_controller.dart';
import '../services/transfer/acoustic_send_controller.dart';
import '../theme/chirpdrop_theme.dart';
import '../widgets/acoustic_transfer_workspace.dart';
import '../widgets/audio_device_dialog.dart';
import '../widgets/chat/offline_pairing_dialog.dart';
import '../widgets/chat/trust_confirmation_dialog.dart';
import '../widgets/contacts_devices_workspace.dart';
import '../widgets/conversation_tile.dart';
import '../widgets/desktop_home_overview_panel.dart';
import '../widgets/gradient_home_header.dart';
import '../widgets/home_navigation.dart';
import '../widgets/profile_workspace.dart';
import '../widgets/security_settings_workspace.dart';
import '../widgets/subtle_dark_grid_painter.dart';
import 'chat_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    this.pairingManager,
    this.historyStore,
    this.discoveryService,
    this.deviceSelection,
    this.sendController,
    this.receiveController,
    this.initialLocalProfile,
    this.userProfileStore,
    this.contactBookStore,
    this.attachmentPicker,
  });

  final OfflinePairingManager? pairingManager;
  final ChatHistoryStore? historyStore;
  final AcousticDiscoveryService? discoveryService;
  final AudioDeviceSelection? deviceSelection;
  final AcousticSendController? sendController;
  final AcousticReceiveController? receiveController;
  final LocalProfile? initialLocalProfile;
  final UserProfileStore? userProfileStore;
  final ContactBookStore? contactBookStore;
  final Future<PickedAttachment?> Function(AttachmentPickSource source)?
  attachmentPicker;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final TextEditingController _searchController = TextEditingController();

  HomeNavDestination _selectedNav = HomeNavDestination.chats;
  String _searchQuery = '';
  String? _selectedConversationId;
  bool _isAnyChatTextListening = false;
  bool _isInitializingState = false;

  late LocalProfile _localProfile;
  late OfflinePairingManager _pairingManager;
  late ChatHistoryStore _historyStore;
  late UserProfileStore _profileStore;
  late ContactBookStore _contactBookStore;
  late AudioDeviceSelection _deviceSelection;
  late AcousticSendController _sendController;
  late AcousticReceiveController _receiveController;
  late AcousticDiscoveryService _discoveryService;
  late AutomaticPairingCoordinator _automaticPairing;
  AutomaticPairingPhase _lastPairingPhase = AutomaticPairingPhase.idle;
  bool _showingTrustDialog = false;
  String? _lastHandledConnectedSessionKey;
  bool _autoReconnectProbeInFlight = false;
  bool _isUpdatingProfile = false;
  String? _profileErrorMessage;

  bool _ownsProfileStore = false;
  bool _ownsContactBookStore = false;
  bool _ownsDeviceSelection = false;
  bool _ownsSendController = false;
  bool _ownsReceiveController = false;
  bool _ownsDiscoveryService = false;

  PeerSecuritySession? _activeSecuritySession;
  int? _transferSelectedPeerId;
  String? _mobileOpenConversationId;
  int _lastSeenCompletedFileCount = 0;

  @override
  void initState() {
    super.initState();
    _localProfile =
        widget.initialLocalProfile ?? LocalProfile.offlineAcoustic();

    _pairingManager =
        widget.pairingManager ?? OfflinePairingManager();

    _historyStore = widget.historyStore ?? ChatHistoryStore();
    _profileStore = widget.userProfileStore ?? UserProfileStore();
    _ownsProfileStore = widget.userProfileStore == null;
    _contactBookStore = widget.contactBookStore ?? ContactBookStore();
    _ownsContactBookStore = widget.contactBookStore == null;
    if (widget.initialLocalProfile == null && _profileStore.isInitialized) {
      _localProfile = _buildLocalProfileFromStore();
    }

    _deviceSelection =
        widget.deviceSelection ?? AudioDeviceSelection();
    _ownsDeviceSelection = widget.deviceSelection == null;

    _sendController =
        widget.sendController ??
        AcousticSendController(
          inputDeviceId: _deviceSelection.inputDeviceId,
          outputDeviceId: _deviceSelection.outputDeviceId,
        );
    _ownsSendController = widget.sendController == null;

    _receiveController =
        widget.receiveController ??
        AcousticReceiveController(
          isExternalRxBusy:
              () =>
                  _discoveryService.isScanning ||
                  _automaticPairing.isListening ||
                  _isAnyChatTextListening,
          inputDeviceId: _deviceSelection.inputDeviceId,
          outputDeviceId: _deviceSelection.outputDeviceId,
        );
    _ownsReceiveController = widget.receiveController == null;

    _discoveryService =
        widget.discoveryService ??
        AcousticDiscoveryService(
          localDeviceName: _localProfile.deviceName,
          trustedPeersProvider: () => _pairingManager.trustedPeers,
          isExternalMicBusy:
              () =>
                  _receiveController.isListening ||
                  _automaticPairing.isListening ||
                  _isAnyChatTextListening,
          isExternalTxBusy: () => _sendController.isBusy,
          inputDeviceId: _deviceSelection.inputDeviceId,
          outputDeviceId: _deviceSelection.outputDeviceId,
        );
    _ownsDiscoveryService = widget.discoveryService == null;

    _automaticPairing = AutomaticPairingCoordinator(
      pairingManager: _pairingManager,
      localEphemeralIdProvider: () => _discoveryService.currentEphemeralBeaconId,
      isExternalMicBusy:
          () =>
              _discoveryService.isScanning ||
              _receiveController.isListening ||
              _isAnyChatTextListening,
      isExternalTxBusy: () => _sendController.isBusy,
      inputDeviceId: _deviceSelection.inputDeviceId,
      outputDeviceId: _deviceSelection.outputDeviceId,
    );
    _discoveryService.onHandshakeMessage =
        (msg) => unawaited(_automaticPairing.ingestAcousticMessage(msg));
    _automaticPairing.addListener(_onAutomaticPairingChanged);

    _deviceSelection.addListener(_onAudioDeviceSelectionChanged);
    _sendController.addListener(_onControllerChanged);
    _lastSeenCompletedFileCount = _receiveController.completedFiles.length;
    _receiveController.addListener(_onControllerChanged);
    _discoveryService.addListener(_onControllerChanged);
    _historyStore.addListener(_onControllerChanged);
    _profileStore.addListener(_onProfileStoreChanged);

    if (_pairingManager.isInitialized && _historyStore.isInitialized) {
      _isInitializingState = false;
    }
    unawaited(_bootstrapOfflineState());
  }

  LocalProfile _buildLocalProfileFromStore() {
    final rec = _profileStore.profile;
    return LocalProfile.offlineAcoustic(
      displayName: rec.displayName,
      chirpDropId: rec.chirpDropId,
      about: rec.about,
      photoPath: rec.photoPath,
      deviceName: _pairingManager.localDeviceName,
    );
  }

  void _onProfileStoreChanged() {
    if (widget.initialLocalProfile == null) {
      _localProfile = _buildLocalProfileFromStore();
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _bootstrapOfflineState() async {
    try {
      await _pairingManager.initialize();
      await _profileStore.initialize();
      await _contactBookStore.initialize();
      if (widget.initialLocalProfile == null) {
        _localProfile = _buildLocalProfileFromStore();
      }
      await _historyStore.initialize();
      await _historyStore.reconcileTrustedPeers(
        _pairingManager.trustedPeers,
        connectedPairIds: _automaticPairing.connectedPairIds,
      );
      await _syncInitialTransferPeerSession();
      _discoveryService.refreshTrustState();
    } catch (_) {
      // Safe fallback; UI still operates without crashing.
    } finally {
      if (mounted) {
        setState(() {
          _isInitializingState = false;
        });
      }
    }
  }

  void _onAudioDeviceSelectionChanged() {
    _sendController.inputDeviceId = _deviceSelection.inputDeviceId;
    _sendController.outputDeviceId = _deviceSelection.outputDeviceId;
    _receiveController.inputDeviceId = _deviceSelection.inputDeviceId;
    _receiveController.outputDeviceId = _deviceSelection.outputDeviceId;
    _discoveryService.inputDeviceId = _deviceSelection.inputDeviceId;
    _discoveryService.outputDeviceId = _deviceSelection.outputDeviceId;
    _automaticPairing.inputDeviceId = _deviceSelection.inputDeviceId;
    _automaticPairing.outputDeviceId = _deviceSelection.outputDeviceId;
  }

  void _onAutomaticPairingChanged() {
    final currentPhase = _automaticPairing.phase;
    final transitioned = currentPhase != _lastPairingPhase;
    _lastPairingPhase = currentPhase;

    final pending = _automaticPairing.pendingConfirmation;
    if (currentPhase == AutomaticPairingPhase.awaitingTrustConfirmation &&
        pending != null &&
        !_showingTrustDialog &&
        mounted) {
      _showingTrustDialog = true;
      unawaited(_presentTrustConfirmationPrompt(pending));
    } else if (currentPhase == AutomaticPairingPhase.connected &&
        _automaticPairing.activeSession != null &&
        mounted) {
      unawaited(
        _handleAutomaticConnectionSucceeded(
          _automaticPairing.activeSession!,
        ),
      );
    } else if (transitioned &&
        (currentPhase == AutomaticPairingPhase.timedOut ||
            currentPhase == AutomaticPairingPhase.failed) &&
        _automaticPairing.lastErrorMessage != null &&
        mounted) {
      _showToast(_automaticPairing.lastErrorMessage!);
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _handleAutomaticConnectionSucceeded(
    PeerSecuritySession session, {
    bool forceOpenChat = false,
  }) async {
    if (!session.record.isVerified) return;
    final sessionKey = '${session.pairId}:${session.record.keyEpoch}';
    if (!forceOpenChat && _lastHandledConnectedSessionKey == sessionKey) {
      return;
    }
    _lastHandledConnectedSessionKey = sessionKey;

    _activeSecuritySession = session;
    _transferSelectedPeerId = session.pairId;
    if (_ownsSendController) {
      _sendController.securitySession = session;
      _sendController.requireEncryption = true;
    }
    if (_ownsReceiveController) {
      _receiveController.securitySession = session;
      _receiveController.requireEncryption = true;
    }

    final conv = await _historyStore.upsertTrustedPeer(
      session.record,
      isOnline: true,
    );
    await _historyStore.reconcileTrustedPeers(
      _pairingManager.trustedPeers,
      connectedPairIds: _automaticPairing.connectedPairIds,
    );
    _discoveryService.refreshTrustState();
    if (!mounted) return;
    _showToast('Connected securely to ${session.record.peerName}');
    if (_mobileOpenConversationId != conv.id) {
      await _openConversation(conv, securitySessionOverride: session);
    } else {
      setState(() {
        _selectedNav = HomeNavDestination.chats;
        _selectedConversationId = conv.id;
      });
    }
  }

  Future<void> _presentTrustConfirmationPrompt(
    PendingTrustConfirmation confirmation,
  ) async {
    try {
      final confirmed = await showTrustConfirmationDialog(
        context,
        confirmation: confirmation,
      );
      if (!mounted) return;
      if (confirmed == true &&
          _automaticPairing.phase ==
              AutomaticPairingPhase.awaitingTrustConfirmation) {
        final session = await _automaticPairing.confirmConnection();
        if (session != null && session.record.isVerified) {
          await _handleAutomaticConnectionSucceeded(session);
        }
      } else if (_automaticPairing.phase ==
          AutomaticPairingPhase.awaitingTrustConfirmation) {
        await _automaticPairing.cancelPairing();
      }
    } finally {
      _showingTrustDialog = false;
    }
  }

  Future<void> _reconnectTrustedPeer(PairedPeerRecord peer) async {
    if (_automaticPairing.isBusy) return;
    if (_receiveController.isListening) {
      _showToast('Stop File Receiver before reconnecting.');
      return;
    }
    if (_isAnyChatTextListening) {
      _showToast('Stop ChirpText listener before reconnecting.');
      return;
    }
    final session = await _automaticPairing.reconnectToTrustedPeer(peer);
    if (session != null && mounted) {
      await _handleAutomaticConnectionSucceeded(session, forceOpenChat: true);
    }
  }

  Future<void> _disconnectTrustedPeer(PairedPeerRecord peer) async {
    _automaticPairing.disconnectPeer(peer.pairId);
    if (_lastHandledConnectedSessionKey != null &&
        _lastHandledConnectedSessionKey!.startsWith('${peer.pairId}:')) {
      _lastHandledConnectedSessionKey = null;
    }
    await _historyStore.setPeerOnlineStatus(peer.pairId, false);
    if (_activeSecuritySession?.pairId == peer.pairId) {
      _activeSecuritySession = null;
      if (_ownsSendController) {
        _sendController.securitySession = null;
        _sendController.requireEncryption = true;
      }
      if (_ownsReceiveController) {
        _receiveController.securitySession = null;
        _receiveController.requireEncryption = true;
      }
    }
    if (mounted) {
      setState(() {});
      _showToast(
        'Disconnected from ${peer.peerName}. Trust and chat history preserved.',
      );
    }
  }

  Future<void> _triggerAutoReconnectFromBeacons() async {
    if (_autoReconnectProbeInFlight ||
        _automaticPairing.isBusy ||
        _receiveController.isListening ||
        _isAnyChatTextListening) {
      return;
    }
    _autoReconnectProbeInFlight = true;
    try {
      final devices = List<DiscoveredDevice>.from(
        _discoveryService.discoveredDevices,
      );
      for (final device in devices) {
        if (!_discoveryService.isScanning || _automaticPairing.isBusy) break;
        final session = await _automaticPairing
            .handleDiscoveredDeviceForAutoReconnect(device);
        if (session != null && mounted) {
          await _handleAutomaticConnectionSucceeded(session);
          break;
        }
      }
    } finally {
      _autoReconnectProbeInFlight = false;
    }
  }

  Future<void> _connectDiscoveredDevice(DiscoveredDevice device) async {
    if (_automaticPairing.isBusy) return;
    if (_receiveController.isListening) {
      _showToast('Stop File Receiver before connecting.');
      return;
    }
    if (_isAnyChatTextListening) {
      _showToast('Stop ChirpText listener before connecting.');
      return;
    }
    await _automaticPairing.connectToDevice(device);
  }

  void _onControllerChanged() {
    _syncReceivedFilesIntoHistory();
    if (!_discoveryService.isScanning &&
        _automaticPairing.isBusy &&
        !_automaticPairing.isListening) {
      unawaited(_automaticPairing.ensureListeningIfExternalStopped());
    }
    if (_discoveryService.isScanning &&
        !_autoReconnectProbeInFlight &&
        !_automaticPairing.isBusy &&
        !_receiveController.isListening &&
        !_isAnyChatTextListening) {
      unawaited(_triggerAutoReconnectFromBeacons());
    }
    if (mounted) {
      setState(() {});
    }
  }

  void _syncReceivedFilesIntoHistory() {
    final completed = _receiveController.completedFiles;
    if (completed.length <= _lastSeenCompletedFileCount) return;
    final startIdx = _lastSeenCompletedFileCount;
    _lastSeenCompletedFileCount = completed.length;
    unawaited(_persistReceivedFilesRange(completed, startIdx));
  }

  Future<void> _persistReceivedFilesRange(
    List<ReceivedFileRecord> completed,
    int startIdx,
  ) async {
    for (int i = startIdx; i < completed.length; i++) {
      final rec = completed[i];
      String targetId;
      final rxSession = _receiveController.securitySession;
      if (_receiveController.isEncrypted &&
          rxSession != null &&
          rxSession.record.isVerified) {
        final conv = await _historyStore.upsertTrustedPeer(rxSession.record);
        targetId = conv.id;
      } else {
        final conv = await _historyStore.ensureLocalBroadcastRoom();
        targetId = conv.id;
      }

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

      final isVisibleInDesktopChat =
          mounted &&
          MediaQuery.of(context).size.width >= 860 &&
          _selectedNav == HomeNavDestination.chats &&
          _selectedConversationId == targetId;
      final isVisibleInMobileChat = _mobileOpenConversationId == targetId;
      final incrementUnread = !(isVisibleInDesktopChat || isVisibleInMobileChat);

      final msg = ChatMessage(
        id: 'rx_file_${rec.completedAtUtc.microsecondsSinceEpoch}_$i',
        isSent: false,
        timeLabel: ChatHistoryStore.formatTimeLabel(rec.completedAtUtc),
        deliveryState: MessageDeliveryState.verified,
        isEncrypted: _receiveController.isEncrypted,
        timestampEpochMs: rec.completedAtUtc.millisecondsSinceEpoch,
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

      await _historyStore.appendMessage(
        targetId,
        msg,
        incrementUnread: incrementUnread,
        timestamp: rec.completedAtUtc,
      );
    }
  }

  @override
  void didUpdateWidget(covariant HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.receiveController != widget.receiveController) {
      _receiveController.removeListener(_onControllerChanged);
      if (_ownsReceiveController) {
        _receiveController.dispose();
      }
      _receiveController =
          widget.receiveController ??
          AcousticReceiveController(
            isExternalRxBusy:
                () => _discoveryService.isScanning || _isAnyChatTextListening,
            inputDeviceId: _deviceSelection.inputDeviceId,
            outputDeviceId: _deviceSelection.outputDeviceId,
          );
      _ownsReceiveController = widget.receiveController == null;
      _lastSeenCompletedFileCount = _receiveController.completedFiles.length;
      _receiveController.addListener(_onControllerChanged);
    }
    if (oldWidget.sendController != widget.sendController) {
      _sendController.removeListener(_onControllerChanged);
      if (_ownsSendController) {
        _sendController.dispose();
      }
      _sendController =
          widget.sendController ??
          AcousticSendController(
            inputDeviceId: _deviceSelection.inputDeviceId,
            outputDeviceId: _deviceSelection.outputDeviceId,
          );
      _ownsSendController = widget.sendController == null;
      _sendController.addListener(_onControllerChanged);
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _deviceSelection.removeListener(_onAudioDeviceSelectionChanged);
    _sendController.removeListener(_onControllerChanged);
    _receiveController.removeListener(_onControllerChanged);
    _discoveryService.removeListener(_onControllerChanged);
    _discoveryService.onHandshakeMessage = null;
    _automaticPairing.removeListener(_onAutomaticPairingChanged);
    _automaticPairing.dispose();
    _historyStore.removeListener(_onControllerChanged);
    _profileStore.removeListener(_onProfileStoreChanged);
    if (_ownsProfileStore) _profileStore.dispose();
    if (_ownsContactBookStore) _contactBookStore.dispose();
    if (_ownsDiscoveryService) _discoveryService.dispose();
    if (_ownsSendController) _sendController.dispose();
    if (_ownsReceiveController) {
      _receiveController.dispose();
    } else if (_receiveController.isListening) {
      unawaited(_receiveController.stopListening());
    }
    if (_ownsDeviceSelection) _deviceSelection.dispose();
    super.dispose();
  }

  List<ConversationPreview> get _filteredConversations {
    final all = _historyStore.conversations.map((chat) {
      if (chat.pairId == null) return chat;
      final peerProf = _profileStore.profileForPeer(chat.pairId!);
      if (peerProf == null) return chat;
      return chat.copyWith(
        senderName: peerProf.displayName,
        initials: initialsFromName(peerProf.displayName),
      );
    }).toList(growable: false);
    final query = _searchQuery.trim().toLowerCase();
    if (query.isEmpty) return all;
    return all
        .where(
          (chat) =>
              chat.senderName.toLowerCase().contains(query) ||
              chat.deviceName.toLowerCase().contains(query) ||
              chat.lastMessage.toLowerCase().contains(query),
        )
        .toList(growable: false);
  }

  List<NearbyPeer> get _quickPeers {
    final byFp = <String, NearbyPeer>{};

    for (final trusted in _pairingManager.trustedPeers) {
      final fp = AcousticBeaconPayload.normalizeFingerprintPrefix(
        trusted.peerFingerprint,
      );
      final conv = _historyStore.findByPairId(trusted.pairId);
      final peerProf = _profileStore.profileForPeer(trusted.pairId);
      final name = peerProf?.displayName ?? trusted.peerName;
      byFp[fp] = NearbyPeer(
        id: fp,
        displayName: name,
        deviceName:
            peerProf != null ? '${trusted.peerPlatform} • ${peerProf.chirpDropId}' : 'Trusted Peer',
        initials: initialsFromName(name),
        kind: DeviceKind.laptop,
        gradientColors: avatarGradientForSeed(trusted.pairId),
        isOnline: _automaticPairing.isPeerConnected(trusted.pairId),
        isTrusted: true,
        pairId: trusted.pairId,
        fingerprintPrefix: fp,
        unreadCount: conv?.unreadCount ?? 0,
      );
    }

    for (final discovered in _discoveryService.discoveredDevices) {
      if (byFp.containsKey(discovered.fingerprintPrefix)) continue;
      byFp[discovered.fingerprintPrefix] = NearbyPeer(
        id: discovered.fingerprintPrefix,
        displayName: discovered.displayName,
        deviceName: discovered.platformLabel,
        initials: initialsFromName(discovered.displayName),
        kind:
            discovered.platformLabel == 'Android' ||
                    discovered.platformLabel == 'iOS'
                ? DeviceKind.phone
                : DeviceKind.laptop,
        gradientColors: avatarGradientForSeed(discovered.fingerprintPrefix),
        isOnline: false,
        isTrusted: discovered.isTrusted,
        pairId: discovered.pairId,
        fingerprintPrefix: discovered.fingerprintPrefix,
      );
    }

    final list = byFp.values.toList(growable: false);
    final query = _searchQuery.trim().toLowerCase();
    if (query.isEmpty) return list;
    return list
        .where(
          (p) =>
              p.displayName.toLowerCase().contains(query) ||
              p.deviceName.toLowerCase().contains(query),
        )
        .toList(growable: false);
  }

  int get _totalUnreadCount {
    var total = 0;
    for (final chat in _historyStore.conversations) {
      total += chat.unreadCount;
    }
    return total;
  }

  ConversationPreview? get _selectedConversation {
    if (_selectedConversationId == null) return null;
    return _historyStore.conversationById(_selectedConversationId!);
  }

  Future<void> _syncInitialTransferPeerSession() async {
    final trusted = _pairingManager.trustedPeers;
    if (trusted.isEmpty) return;
    final preferredId = _transferSelectedPeerId ?? trusted.first.pairId;
    final match = _pairingManager.findPeer(preferredId);
    if (match != null && match.isVerified) {
      await _selectTransferPeer(match.pairId);
    }
  }

  Future<void> _selectTransferPeer(int? pairId) async {
    if (pairId == null) {
      _transferSelectedPeerId = null;
      _activeSecuritySession = null;
      if (_ownsSendController) {
        _sendController.securitySession = null;
        _sendController.requireEncryption = false;
      }
      if (_ownsReceiveController) {
        _receiveController.securitySession = null;
        _receiveController.requireEncryption = false;
      }
      if (mounted) setState(() {});
      return;
    }

    try {
      final session = await _pairingManager.openVerifiedSession(pairId);
      _transferSelectedPeerId = pairId;
      _activeSecuritySession = session;
      if (_ownsSendController) {
        _sendController.securitySession = session;
        _sendController.requireEncryption = true;
      }
      if (_ownsReceiveController) {
        _receiveController.securitySession = session;
        _receiveController.requireEncryption = true;
      }
    } catch (e) {
      if (_ownsSendController) {
        _sendController.securitySession = null;
        _sendController.requireEncryption = true;
      }
      if (_ownsReceiveController) {
        _receiveController.securitySession = null;
        _receiveController.requireEncryption = true;
      }
      _showToast('Verification required: $e');
    }
    if (mounted) setState(() {});
  }

  Future<void> _toggleDiscoveryScanning() async {
    if (_discoveryService.isScanning) {
      await _discoveryService.stopScanning();
      if (_automaticPairing.isBusy) {
        await _automaticPairing.ensureListeningIfExternalStopped();
      }
      return;
    }
    if (_receiveController.isListening) {
      _showToast('Stop File Receiver before scanning for beacons.');
      return;
    }
    if (_isAnyChatTextListening) {
      _showToast('Stop ChirpText listener before scanning for beacons.');
      return;
    }
    // Passive scanning by default: never broadcast local presence automatically.
    _automaticPairing.clearAutoAttemptedBeacons();
    await _discoveryService.startScanning(broadcastSelfBeacon: false);
    if (!mounted) return;
    if (_discoveryService.status == DiscoveryStatus.unavailable &&
        _discoveryService.unavailableReason != null) {
      _showToast(_discoveryService.unavailableReason!);
    }
  }

  Future<void> _openPairingDialog() async {
    await _pairingManager.initialize();
    if (!mounted) return;
    final selectedSession = await showOfflinePairingDialog(
      context,
      manager: _pairingManager,
      activeSession: _activeSecuritySession,
    );
    await _historyStore.reconcileTrustedPeers(_pairingManager.trustedPeers);
    _discoveryService.refreshTrustState();

    if (!mounted) return;
    if (selectedSession != null && selectedSession.record.isVerified) {
      _activeSecuritySession = selectedSession;
      _transferSelectedPeerId = selectedSession.pairId;
      if (_ownsSendController) {
        _sendController.securitySession = selectedSession;
        _sendController.requireEncryption = true;
      }
      if (_ownsReceiveController) {
        _receiveController.securitySession = selectedSession;
        _receiveController.requireEncryption = true;
      }
      final conv = await _historyStore.upsertTrustedPeer(
        selectedSession.record,
      );
      if (!mounted) return;
      await _openConversation(conv);
    } else {
      if (_activeSecuritySession != null &&
          _pairingManager.findPeer(_activeSecuritySession!.pairId) == null) {
        _activeSecuritySession = null;
      }
      if (_transferSelectedPeerId != null &&
          _pairingManager.findPeer(_transferSelectedPeerId!) == null) {
        _transferSelectedPeerId = null;
        _activeSecuritySession = null;
        if (_ownsSendController) {
          _sendController.securitySession = null;
          _sendController.requireEncryption = true;
        }
        if (_ownsReceiveController) {
          _receiveController.securitySession = null;
          _receiveController.requireEncryption = true;
        }
      }
      setState(() {});
    }
  }

  Future<void> _openConversationFromTrustedPeer(PairedPeerRecord peer) async {
    if (!peer.isVerified) {
      await _openPairingDialog();
      return;
    }
    try {
      final session =
          _automaticPairing.connectedSessionFor(peer.pairId) ??
          await _pairingManager.openVerifiedSession(peer.pairId);
      _activeSecuritySession = session;
      final conv = await _historyStore.upsertTrustedPeer(
        peer,
        isOnline: _automaticPairing.isPeerConnected(peer.pairId),
      );
      if (!mounted) return;
      await _openConversation(conv, securitySessionOverride: session);
    } catch (e) {
      _showToast('Verification required: $e');
    }
  }

  Future<void> _openQuickPeer(NearbyPeer peer) async {
    if (peer.pairId != null) {
      final record = _pairingManager.findPeer(peer.pairId!);
      if (record != null && record.isVerified) {
        await _openConversationFromTrustedPeer(record);
        return;
      }
    }
    await _openPairingDialog();
  }

  Future<void> _unpairTrustedPeer(PairedPeerRecord peer) async {
    _automaticPairing.clearRevokedPeer(peer.pairId);
    if (_lastHandledConnectedSessionKey != null &&
        _lastHandledConnectedSessionKey!.startsWith('${peer.pairId}:')) {
      _lastHandledConnectedSessionKey = null;
    }
    await _pairingManager.unpairPeer(peer.pairId);
    await _historyStore.removePeerConversation(peer.pairId);
    unawaited(_profileStore.removePeerProfile(peer.pairId));
    if (_activeSecuritySession?.record.pairId == peer.pairId) {
      _activeSecuritySession = null;
    }
    if (_transferSelectedPeerId == peer.pairId) {
      _transferSelectedPeerId = null;
      if (_ownsSendController) {
        _sendController.securitySession = null;
        _sendController.requireEncryption = true;
      }
      if (_ownsReceiveController) {
        _receiveController.securitySession = null;
        _receiveController.requireEncryption = true;
      }
    }
    _discoveryService.refreshTrustState();
    if (mounted) {
      setState(() {});
      _showToast('Unpaired ${peer.peerName} and wiped keys.');
    }
  }

  Future<void> _confirmDeleteContact(PairedPeerRecord peer) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder:
          (dialogContext) => AlertDialog(
            backgroundColor: ChirpColors.cardSurface,
            title: Text(
              'Delete ${peer.peerName}?',
              style: const TextStyle(
                color: ChirpColors.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            content: const Text(
              'This permanently revokes trusted pairing keys and deletes all local chat history for this contact.',
              style: TextStyle(color: ChirpColors.textSecondary, fontSize: 13),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Cancel'),
              ),
              ElevatedButton(
                key: ValueKey('confirm_delete_contact_${peer.pairId}'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF4C2229),
                  foregroundColor: const Color(0xFFF3B7BC),
                ),
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('Delete Contact'),
              ),
            ],
          ),
    );
    if (confirmed != true || !mounted) return;

    _automaticPairing.clearRevokedPeer(peer.pairId);
    if (_lastHandledConnectedSessionKey != null &&
        _lastHandledConnectedSessionKey!.startsWith('${peer.pairId}:')) {
      _lastHandledConnectedSessionKey = null;
    }
    await _pairingManager.unpairPeer(peer.pairId);
    await _historyStore.removePeerConversation(peer.pairId, deleteHistory: true);
    unawaited(_profileStore.removePeerProfile(peer.pairId));
    final peerConvId = ChatHistoryStore.peerConversationId(peer.pairId);
    if (_selectedConversationId == peerConvId) {
      _selectedConversationId = null;
      _isAnyChatTextListening = false;
    }
    if (_activeSecuritySession?.record.pairId == peer.pairId) {
      _activeSecuritySession = null;
    }
    if (_transferSelectedPeerId == peer.pairId) {
      _transferSelectedPeerId = null;
      if (_ownsSendController) {
        _sendController.securitySession = null;
        _sendController.requireEncryption = true;
      }
      if (_ownsReceiveController) {
        _receiveController.securitySession = null;
        _receiveController.requireEncryption = true;
      }
    }
    _discoveryService.refreshTrustState();
    if (mounted) {
      setState(() {});
      _showToast('Deleted contact ${peer.peerName} and wiped keys.');
    }
  }

  Future<void> _confirmDeleteConversation(
    ConversationPreview chat, {
    NavigatorState? mobileNavigator,
  }) async {
    final isPaired = chat.pairId != null;
    final confirmed = await showDialog<bool>(
      context: context,
      builder:
          (dialogContext) => AlertDialog(
            backgroundColor: ChirpColors.cardSurface,
            title: Text(
              'Delete conversation with ${chat.senderName}?',
              style: const TextStyle(
                color: ChirpColors.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            content: Text(
              isPaired
                  ? 'Removes local message history for this chat. Pairing keys in Contacts remain intact unless you unpair or delete the contact.'
                  : 'Removes all local messages from this Broadcast Room on this device.',
              style: const TextStyle(
                color: ChirpColors.textSecondary,
                fontSize: 13,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Cancel'),
              ),
              ElevatedButton(
                key: ValueKey('confirm_delete_conversation_${chat.id}'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF4C2229),
                  foregroundColor: const Color(0xFFF3B7BC),
                ),
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('Delete'),
              ),
            ],
          ),
    );
    if (confirmed != true || !mounted) return;

    if (mobileNavigator != null && mobileNavigator.canPop()) {
      mobileNavigator.pop();
    }
    if (_selectedConversationId == chat.id) {
      _selectedConversationId = null;
      _isAnyChatTextListening = false;
    }
    if (_mobileOpenConversationId == chat.id) {
      _mobileOpenConversationId = null;
    }
    await _historyStore.deleteConversation(chat.id);
    if (mounted) {
      setState(() {});
      _showToast('Deleted conversation ${chat.senderName}.');
    }
  }

  Future<void> _openBroadcastRoom() async {
    final conv = await _historyStore.ensureLocalBroadcastRoom();
    if (!mounted) return;
    await _openConversation(conv);
  }

  Future<void> _openConversation(
    ConversationPreview conversation, {
    PeerSecuritySession? securitySessionOverride,
  }) async {
    await _historyStore.markConversationRead(conversation.id);
    PeerSecuritySession? resolvedSession = securitySessionOverride;
    if (resolvedSession == null &&
        conversation.pairId != null &&
        conversation.isTrustedPeer) {
      try {
        final peer = _pairingManager.findPeer(conversation.pairId!);
        if (peer != null && peer.isVerified) {
          resolvedSession = await _pairingManager.openVerifiedSession(
            peer.pairId,
          );
        }
      } catch (_) {}
    }

    if (!mounted) return;
    final isDesktop = MediaQuery.of(context).size.width >= 860;
    setState(() {
      _selectedNav = HomeNavDestination.chats;
      _selectedConversationId = conversation.id;
      _activeSecuritySession = resolvedSession;
    });

    if (isDesktop) return;

    _mobileOpenConversationId = conversation.id;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder:
            (routeContext) => ChatScreen(
              conversation: conversation,
              onBack: () => Navigator.of(routeContext).pop(),
              onDeleteConversation:
                  () => unawaited(
                    _confirmDeleteConversation(
                      conversation,
                      mobileNavigator: Navigator.of(routeContext),
                    ),
                  ),
              deviceSelection: _deviceSelection,
              receiveController: _receiveController,
              pairingManager: _pairingManager,
              historyStore: _historyStore,
              userProfileStore: _profileStore,
              contactBookStore: _contactBookStore,
              isPeerConnected:
                  conversation.isOnline ||
                  (conversation.pairId != null &&
                      _automaticPairing.isPeerConnected(conversation.pairId!)),
              securitySession: resolvedSession,
              attachmentPicker: widget.attachmentPicker,
              isExternalRxBusy:
                  () =>
                      _receiveController.isListening ||
                      _discoveryService.isScanning,
              onTextListeningChanged: (isListening) {
                if (mounted) {
                  setState(() => _isAnyChatTextListening = isListening);
                }
              },
              onConversationUpdated: () {
                if (mounted) setState(() {});
              },
              onSecuritySessionChanged: (session) {
                if (mounted) {
                  setState(() => _activeSecuritySession = session);
                }
              },
            ),
      ),
    );
    if (mounted) {
      _mobileOpenConversationId = null;
      await _historyStore.markConversationRead(conversation.id);
      if (mounted) {
        setState(() {});
      }
    } else {
      _mobileOpenConversationId = null;
    }
  }

  void _showToast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          backgroundColor: ChirpColors.cardElevated,
          content: Text(
            message,
            style: const TextStyle(color: ChirpColors.textPrimary),
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: ChirpColors.canvas,
      body: Stack(
        children: [
          const Positioned.fill(
            child: CustomPaint(painter: SubtleDarkGridPainter()),
          ),
          LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth >= 860) {
                return _buildDesktopShell(constraints.maxWidth);
              }
              return _buildMobileShell();
            },
          ),
        ],
      ),
    );
  }

  Widget _buildDesktopShell(double width) {
    final isExpanded = width >= 1180;
    final listWidth = isExpanded ? 395.0 : 350.0;
    final selectedConversation = _selectedConversation;
    final hasActiveTransfer =
        _sendController.isBusy || _receiveController.isListening;

    return SafeArea(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DesktopNavRail(
            selected: _selectedNav,
            profile: _localProfile,
            unreadChatsCount: _totalUnreadCount,
            hasActiveTransfer: hasActiveTransfer,
            onSelect: (dest) => setState(() => _selectedNav = dest),
          ),
          if (_selectedNav == HomeNavDestination.chats) ...[
            SizedBox(
              width: listWidth,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 12, 10, 6),
                    child: GradientHomeHeader(
                      profile: _localProfile,
                      quickPeers: _quickPeers,
                      searchController: _searchController,
                      searchQuery: _searchQuery,
                      discoveryStatus: _discoveryService.status,
                      isBroadcastingBeacon: _discoveryService.isBroadcasting,
                      onSearchChanged: (v) => setState(() => _searchQuery = v),
                      onClearSearch: () {
                        _searchController.clear();
                        setState(() => _searchQuery = '');
                      },
                      onToggleScanning: _toggleDiscoveryScanning,
                      onPeerTap: _openQuickPeer,
                      onPairPressed: _openPairingDialog,
                      onNavigate: (dest) => setState(() => _selectedNav = dest),
                      isCompact: !isExpanded,
                    ),
                  ),
                  _ChatsHeaderRow(
                    conversationCount: _filteredConversations.length,
                    onOpenBroadcastRoom: _openBroadcastRoom,
                  ),
                  Expanded(
                    child: _buildChatsList(bottomPadding: 20),
                  ),
                ],
              ),
            ),
            Expanded(
              child:
                  selectedConversation != null
                      ? Container(
                        margin: const EdgeInsets.fromLTRB(6, 12, 16, 12),
                        clipBehavior: Clip.antiAlias,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(30),
                          border: Border.all(color: ChirpColors.cardBorder),
                        ),
                        child: ChatScreen(
                          key: ValueKey('desktop_chat_${selectedConversation.id}'),
                          conversation: selectedConversation,
                          isEmbeddedDesktop: true,
                          onBack:
                              () => setState(
                                () {
                                  _selectedConversationId = null;
                                  _isAnyChatTextListening = false;
                                },
                              ),
                          onDeleteConversation:
                              () => unawaited(
                                _confirmDeleteConversation(selectedConversation),
                              ),
                          deviceSelection: _deviceSelection,
                          receiveController: _receiveController,
                          pairingManager: _pairingManager,
                          historyStore: _historyStore,
                          userProfileStore: _profileStore,
                          contactBookStore: _contactBookStore,
                          isPeerConnected:
                              selectedConversation.isOnline ||
                              (selectedConversation.pairId != null &&
                                  _automaticPairing.isPeerConnected(
                                    selectedConversation.pairId!,
                                  )),
                          securitySession: _activeSecuritySession,
                          attachmentPicker: widget.attachmentPicker,
                          isExternalRxBusy:
                              () =>
                                  _receiveController.isListening ||
                                  _discoveryService.isScanning,
                          onTextListeningChanged: (listening) {
                            if (mounted) {
                              setState(
                                () => _isAnyChatTextListening = listening,
                              );
                            }
                          },
                          onConversationUpdated: () {
                            if (mounted) setState(() {});
                          },
                          onSecuritySessionChanged: (session) {
                            if (mounted) {
                              setState(() => _activeSecuritySession = session);
                            }
                          },
                        ),
                      )
                      : DesktopHomeOverviewPanel(
                        profile: _localProfile,
                        trustedCount: _pairingManager.trustedPeers.length,
                        discoveredCount:
                            _discoveryService.discoveredDevices.length,
                        discoveryStatus: _discoveryService.status,
                        isTransferActive: hasActiveTransfer,
                        onToggleScanning: _toggleDiscoveryScanning,
                        onOpenPairDialog: _openPairingDialog,
                        onOpenTransfers:
                            () => setState(
                              () => _selectedNav = HomeNavDestination.transfers,
                            ),
                        onOpenBroadcastRoom: _openBroadcastRoom,
                      ),
            ),
          ] else
            Expanded(
              child: Container(
                margin: const EdgeInsets.fromLTRB(8, 12, 16, 12),
                decoration: BoxDecoration(
                  color: ChirpColors.cardSurface.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(30),
                  border: Border.all(color: ChirpColors.cardBorder),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _WorkspaceBanner(
                      destination: _selectedNav,
                      onOpenAudioSettings:
                          () => showAudioDeviceDialog(
                            context,
                            selection: _deviceSelection,
                            lockInputSelection:
                                _receiveController.isListening ||
                                _discoveryService.isScanning,
                            lockOutputSelection: _sendController.isBusy,
                          ),
                    ),
                    Expanded(child: _buildSelectedWorkspaceBody()),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMobileShell() {
    final hasActiveTransfer =
        _sendController.isBusy || _receiveController.isListening;

    return Stack(
      children: [
        SafeArea(
          bottom: false,
          child: switch (_selectedNav) {
            HomeNavDestination.chats => CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
                    child: GradientHomeHeader(
                      profile: _localProfile,
                      quickPeers: _quickPeers,
                      searchController: _searchController,
                      searchQuery: _searchQuery,
                      discoveryStatus: _discoveryService.status,
                      isBroadcastingBeacon: _discoveryService.isBroadcasting,
                      onSearchChanged: (v) => setState(() => _searchQuery = v),
                      onClearSearch: () {
                        _searchController.clear();
                        setState(() => _searchQuery = '');
                      },
                      onToggleScanning: _toggleDiscoveryScanning,
                      onPeerTap: _openQuickPeer,
                      onPairPressed: _openPairingDialog,
                      onNavigate: (dest) => setState(() => _selectedNav = dest),
                      isCompact: true,
                    ),
                  ),
                ),
                SliverToBoxAdapter(
                  child: _ChatsHeaderRow(
                    conversationCount: _filteredConversations.length,
                    onOpenBroadcastRoom: _openBroadcastRoom,
                  ),
                ),
                ..._buildMobileChatSlivers(),
                const SliverToBoxAdapter(child: SizedBox(height: 110)),
              ],
            ),
            HomeNavDestination.nearby ||
            HomeNavDestination.transfers ||
            HomeNavDestination.settings ||
            HomeNavDestination.profile => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _WorkspaceBanner(
                  destination: _selectedNav,
                  onOpenAudioSettings:
                      () => showAudioDeviceDialog(
                        context,
                        selection: _deviceSelection,
                        lockInputSelection:
                            _receiveController.isListening ||
                            _discoveryService.isScanning,
                        lockOutputSelection: _sendController.isBusy,
                      ),
                ),
                Expanded(child: _buildSelectedWorkspaceBody()),
              ],
            ),
          },
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: MediaQuery.of(context).padding.bottom + 14,
          child: Center(
            child: FloatingPillBottomNav(
              selected: _selectedNav,
              unreadChatsCount: _totalUnreadCount,
              hasActiveTransfer: hasActiveTransfer,
              onSelect: (dest) => setState(() => _selectedNav = dest),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSelectedWorkspaceBody() {
    return switch (_selectedNav) {
      HomeNavDestination.nearby => ContactsDevicesWorkspace(
        discoveryService: _discoveryService,
        trustedPeers: _pairingManager.trustedPeers,
        pendingPeers: _pairingManager.pendingUnverifiedPeers,
        searchQuery: _searchQuery,
        onToggleScanning: _toggleDiscoveryScanning,
        onBroadcastPing: () async {
          await _discoveryService.broadcastBeaconOnce();
        },
        onOpenPairDialog: _openPairingDialog,
        onConnectDevice: _connectDiscoveredDevice,
        pairingCoordinator: _automaticPairing,
        connectedPairIds: _automaticPairing.connectedPairIds,
        peerProfiles: _profileStore.peerProfiles,
        contactBookStore: _contactBookStore,
        onOpenPeerChat: _openConversationFromTrustedPeer,
        onReconnectPeer: _reconnectTrustedPeer,
        onDisconnectPeer: _disconnectTrustedPeer,
        onUnpairPeer: _unpairTrustedPeer,
        onDeleteContact: _confirmDeleteContact,
      ),
      HomeNavDestination.transfers => AcousticTransferWorkspace(
        sendController: _sendController,
        receiveController: _receiveController,
        deviceSelection: _deviceSelection,
        trustedPeers: _pairingManager.trustedPeers,
        selectedPeerId: _transferSelectedPeerId,
        onSelectPeerId: (pairId) {
          unawaited(_selectTransferPeer(pairId));
        },
        onOpenPairDialog: _openPairingDialog,
      ),
      HomeNavDestination.settings => SecuritySettingsWorkspace(
        pairingManager: _pairingManager,
        deviceSelection: _deviceSelection,
        onOpenPairingDialog: _openPairingDialog,
        isAudioInputBusy:
            _receiveController.isListening ||
            _discoveryService.isScanning ||
            _automaticPairing.isListening,
        isAudioOutputBusy: _sendController.isBusy,
      ),
      HomeNavDestination.profile => ProfileWorkspace(
        profile: _localProfile,
        trustedPeerCount: _pairingManager.trustedPeers.length,
        connectedPeerCount: _automaticPairing.connectedPairIds.length,
        securityStatusSummary:
            _pairingManager.trustedPeers.isEmpty
                ? 'Offline X25519 + AEAD Ready'
                : 'Verified E2E (${_pairingManager.trustedPeers.length} trusted)',
        onSaveDetails: _saveProfileDetails,
        onPickPhoto: _pickProfilePhoto,
        onRemovePhoto: _removeProfilePhoto,
        activePeerName: _activeConnectedPeerName(),
        onShareProfileWithActivePeer:
            _activeConnectedPeerSession() != null
                ? _shareProfileWithActivePeer
                : null,
        isBusy: _isUpdatingProfile,
        errorMessage: _profileErrorMessage,
      ),
      HomeNavDestination.chats => const SizedBox.shrink(),
    };
  }

  PeerSecuritySession? _activeConnectedPeerSession() {
    final active = _activeSecuritySession;
    if (active != null &&
        active.record.isVerified &&
        _automaticPairing.isPeerConnected(active.pairId)) {
      return active;
    }
    for (final pid in _automaticPairing.connectedPairIds) {
      final s = _automaticPairing.connectedSessionFor(pid);
      if (s != null && s.record.isVerified) return s;
    }
    return null;
  }

  String? _activeConnectedPeerName() {
    final session = _activeConnectedPeerSession();
    if (session == null) return null;
    return _profileStore.profileForPeer(session.pairId)?.displayName ??
        session.record.peerName;
  }

  Future<void> _saveProfileDetails(String displayName, String about) async {
    setState(() {
      _isUpdatingProfile = true;
      _profileErrorMessage = null;
    });
    try {
      await _profileStore.updateDetails(displayName: displayName, about: about);
      if (widget.initialLocalProfile == null) {
        _localProfile = _buildLocalProfileFromStore();
      }
      if (mounted) {
        _showToast('Saved profile locally.');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _profileErrorMessage = e.toString());
      }
      rethrow;
    } finally {
      if (mounted) {
        setState(() => _isUpdatingProfile = false);
      }
    }
  }

  Future<void> _pickProfilePhoto() async {
    if (_isUpdatingProfile) return;
    setState(() {
      _isUpdatingProfile = true;
      _profileErrorMessage = null;
    });
    PickedAttachment? picked;
    try {
      final picker =
          widget.attachmentPicker ??
          (src) => AttachmentPickerService.pickAttachment(source: src);
      picked = await picker(AttachmentPickSource.gallery);
      if (picked == null) return;
      await _profileStore.setProfilePhotoFromPath(picked.path);
      if (widget.initialLocalProfile == null) {
        _localProfile = _buildLocalProfileFromStore();
      }
      if (mounted) {
        _showToast('Updated profile photo.');
      }
    } catch (e) {
      if (mounted) {
        final msg = e is FormatException ? e.message : '$e';
        setState(() => _profileErrorMessage = msg);
        _showToast(msg);
      }
    } finally {
      if (mounted) {
        setState(() => _isUpdatingProfile = false);
      }
      unawaited(AttachmentPickerService.cleanupPickedAttachment(picked));
    }
  }

  Future<void> _removeProfilePhoto() async {
    if (_isUpdatingProfile) return;
    setState(() {
      _isUpdatingProfile = true;
      _profileErrorMessage = null;
    });
    try {
      await _profileStore.removeProfilePhoto();
      if (widget.initialLocalProfile == null) {
        _localProfile = _buildLocalProfileFromStore();
      }
      if (mounted) {
        _showToast('Restored default avatar.');
      }
    } finally {
      if (mounted) {
        setState(() => _isUpdatingProfile = false);
      }
    }
  }

  Future<void> _shareProfileWithActivePeer() async {
    final session = _activeConnectedPeerSession();
    if (session == null || !session.record.isVerified) return;
    if (_sendController.isBusy || _isAnyChatTextListening) {
      _showToast('Finish active audio activity before sharing profile.');
      return;
    }
    await _profileStore.initialize();
    final controller = AcousticTextController(
      securitySession: session,
      requireEncryption: true,
      inputDeviceId: _deviceSelection.inputDeviceId,
      outputDeviceId: _deviceSelection.outputDeviceId,
    );
    try {
      final result = await controller.sendProfileUpdate(_profileStore.profile);
      if (!mounted) return;
      if (result.succeeded) {
        _showToast('Shared encrypted profile to ${_activeConnectedPeerName()}.');
      } else if (result.errorMessage != null) {
        _showToast(result.errorMessage!);
      }
    } finally {
      controller.dispose();
    }
  }

  Widget _buildChatsList({required double bottomPadding}) {
    final items = _filteredConversations;
    if (_isInitializingState && items.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (items.isEmpty) {
      return ListView(
        padding: EdgeInsets.fromLTRB(12, 6, 12, bottomPadding),
        children: [
          _buildEmptyChatsCard(),
        ],
      );
    }
    return ListView.separated(
      padding: EdgeInsets.fromLTRB(10, 4, 10, bottomPadding),
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, index) {
        final chat = items[index];
        return ConversationTile(
          conversation: chat,
          isSelected: _selectedConversationId == chat.id,
          onTap: () => _openConversation(chat),
          onDelete: () => unawaited(_confirmDeleteConversation(chat)),
        );
      },
    );
  }

  List<Widget> _buildMobileChatSlivers() {
    final items = _filteredConversations;
    if (_isInitializingState && items.isEmpty) {
      return const [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.all(32),
            child: Center(child: CircularProgressIndicator()),
          ),
        ),
      ];
    }
    if (items.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: _buildEmptyChatsCard(),
          ),
        ),
      ];
    }
    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(12, 2, 12, 0),
        sliver: SliverList.separated(
          itemCount: items.length,
          separatorBuilder: (_, _) => const SizedBox(height: 6),
          itemBuilder: (context, index) {
            final chat = items[index];
            return ConversationTile(
              conversation: chat,
              isSelected: _selectedConversationId == chat.id,
              onTap: () => _openConversation(chat),
              onDelete: () => unawaited(_confirmDeleteConversation(chat)),
            );
          },
        ),
      ),
    ];
  }

  Widget _buildEmptyChatsCard() {
    if (_searchQuery.trim().isNotEmpty) {
      return EmptySectionState(
        icon: Icons.search_off_rounded,
        title: 'No matching chats',
        subtitle: 'No local conversations match "$_searchQuery".',
        actionLabel: 'Clear Search',
        onAction: () {
          _searchController.clear();
          setState(() => _searchQuery = '');
        },
      );
    }

    return EmptySectionState(
      icon: Icons.forum_outlined,
      title: 'No conversations yet',
      subtitle:
          'Pair a nearby device with offline SAS verification or open an unencrypted Broadcast Room to start messaging with ChirpText.',
      actionLabel: 'Pair Device',
      onAction: _openPairingDialog,
      secondaryActionLabel: 'Open Broadcast Room',
      onSecondaryAction: _openBroadcastRoom,
    );
  }
}

class _ChatsHeaderRow extends StatelessWidget {
  const _ChatsHeaderRow({
    required this.conversationCount,
    required this.onOpenBroadcastRoom,
  });

  final int conversationCount;
  final VoidCallback onOpenBroadcastRoom;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 10, 14, 8),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                const Flexible(
                  child: Text(
                    'Recent Chats',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: ChirpColors.textPrimary,
                      fontSize: 19,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.3,
                    ),
                  ),
                ),
                if (conversationCount > 0) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: ChirpColors.cardElevated,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: ChirpColors.cardBorder),
                    ),
                    child: Text(
                      '$conversationCount',
                      style: const TextStyle(
                        color: ChirpColors.textSecondary,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          TextButton.icon(
            key: const ValueKey('open_broadcast_room_button'),
            onPressed: onOpenBroadcastRoom,
            style: TextButton.styleFrom(
              foregroundColor: ChirpColors.headerMint,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
            ),
            icon: const Icon(Icons.graphic_eq_rounded, size: 15),
            label: const Text(
              'Room',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

class _WorkspaceBanner extends StatelessWidget {
  const _WorkspaceBanner({
    required this.destination,
    required this.onOpenAudioSettings,
  });

  final HomeNavDestination destination;
  final VoidCallback onOpenAudioSettings;

  @override
  Widget build(BuildContext context) {
    final (title, subtitle) = switch (destination) {
      HomeNavDestination.nearby => (
        'Contacts & Devices',
        'Acoustic beacon discovery & remembered trusted devices',
      ),
      HomeNavDestination.transfers => (
        'Acoustic File Transfer',
        'OFDM sender, live receiver, progress & channel diagnostics',
      ),
      HomeNavDestination.settings => (
        'Pairing & Security',
        'Offline X25519 verification, audio devices & privacy disclosures',
      ),
      HomeNavDestination.profile => (
        'Profile',
        'Local user identity, ChirpDrop ID & device security summary',
      ),
      HomeNavDestination.chats => ('Chats', ''),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 16, 14, 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 21,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.35,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 12.5,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Audio Hardware Settings',
            onPressed: onOpenAudioSettings,
            icon: const Icon(
              Icons.tune_rounded,
              color: ChirpColors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
