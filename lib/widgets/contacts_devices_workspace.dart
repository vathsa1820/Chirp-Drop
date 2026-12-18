import 'package:material_ui/material_ui.dart';

import '../models/home_models.dart';
import '../services/discovery/acoustic_discovery_service.dart';
import '../services/profile/profile.dart';
import '../services/security/automatic_pairing_service.dart';
import '../services/security/offline_pairing_service.dart';
import '../theme/chirpdrop_theme.dart';
import 'peer_avatar.dart';

/// Dedicated Contacts & Devices view displaying real acoustic discovery
/// (with honest unavailable/idle/scanning states) and persisted trusted peers.
class ContactsDevicesWorkspace extends StatelessWidget {
  const ContactsDevicesWorkspace({
    super.key,
    required this.discoveryService,
    required this.trustedPeers,
    required this.pendingPeers,
    required this.searchQuery,
    required this.onToggleScanning,
    required this.onBroadcastPing,
    required this.onOpenPairDialog,
    required this.onOpenPeerChat,
    required this.onUnpairPeer,
    this.onConnectDevice,
    this.pairingCoordinator,
    this.onDeleteContact,
    this.connectedPairIds = const <int>{},
    this.peerProfiles = const <int, PeerUserProfile>{},
    this.contactBookStore,
    this.onDeleteSavedContact,
    this.onReconnectPeer,
    this.onDisconnectPeer,
  });

  final Set<int> connectedPairIds;
  final Map<int, PeerUserProfile> peerProfiles;
  final ContactBookStore? contactBookStore;
  final ValueChanged<SavedContactRecord>? onDeleteSavedContact;
  final void Function(PairedPeerRecord peer)? onReconnectPeer;
  final void Function(PairedPeerRecord peer)? onDisconnectPeer;

  final AcousticDiscoveryService discoveryService;
  final List<PairedPeerRecord> trustedPeers;
  final List<PairedPeerRecord> pendingPeers;
  final String searchQuery;
  final VoidCallback onToggleScanning;
  final VoidCallback onBroadcastPing;
  final VoidCallback onOpenPairDialog;
  final ValueChanged<PairedPeerRecord> onOpenPeerChat;
  final ValueChanged<PairedPeerRecord> onUnpairPeer;
  final ValueChanged<DiscoveredDevice>? onConnectDevice;
  final AutomaticPairingCoordinator? pairingCoordinator;
  final ValueChanged<PairedPeerRecord>? onDeleteContact;

  @override
  Widget build(BuildContext context) {
    final query = searchQuery.trim().toLowerCase();
    final filteredTrusted =
        query.isEmpty
            ? trustedPeers
            : trustedPeers
                .where((p) {
                  final prof = peerProfiles[p.pairId];
                  return p.peerName.toLowerCase().contains(query) ||
                      p.peerFingerprint.toLowerCase().contains(query) ||
                      (prof != null &&
                          (prof.displayName.toLowerCase().contains(query) ||
                              prof.chirpDropId.toLowerCase().contains(query)));
                })
                .toList(growable: false);

    final filteredDiscovered =
        query.isEmpty
            ? discoveryService.discoveredDevices
            : discoveryService.discoveredDevices
                .where(
                  (d) =>
                      d.displayName.toLowerCase().contains(query) ||
                      d.fingerprintPrefix.toLowerCase().contains(query),
                )
                .toList(growable: false);

    return AnimatedBuilder(
      animation: Listenable.merge([
        discoveryService,
        ?pairingCoordinator,
        ?contactBookStore,
      ]),
      builder: (context, _) {
        final status = discoveryService.status;
        final isScanning = status == DiscoveryStatus.scanning;
        final isUnavailable = status == DiscoveryStatus.unavailable;

        final Color statusColor = switch (status) {
          DiscoveryStatus.scanning => ChirpColors.onlineGreen,
          DiscoveryStatus.unavailable => const Color(0xFFE06C75),
          DiscoveryStatus.idle => ChirpColors.headerMint,
        };

        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 110),
          children: [
            _SectionCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: statusColor.withValues(alpha: 0.14),
                          border: Border.all(
                            color: statusColor.withValues(alpha: 0.45),
                          ),
                        ),
                        child: Icon(
                          isUnavailable
                              ? Icons.mic_off_rounded
                              : Icons.radar_rounded,
                          size: 19,
                          color: statusColor,
                        ),
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Acoustic Discovery',
                              style: TextStyle(
                                color: ChirpColors.textPrimary,
                                fontSize: 15.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              discoveryService.statusMessage,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color:
                                    isUnavailable
                                        ? const Color(0xFFF3B7BC)
                                        : ChirpColors.textSecondary,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ElevatedButton.icon(
                        key: const ValueKey('contacts_scan_toggle_button'),
                        onPressed: onToggleScanning,
                        style: ElevatedButton.styleFrom(
                          backgroundColor:
                              isScanning
                                  ? const Color(0xFF282026)
                                  : ChirpColors.pillLight,
                          foregroundColor:
                              isScanning
                                  ? const Color(0xFFF3B7BC)
                                  : ChirpColors.pillDarkText,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 9,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                        icon: Icon(
                          isScanning ? Icons.stop_rounded : Icons.radar_rounded,
                          size: 16,
                        ),
                        label: Text(
                          isScanning ? 'Stop Scan' : 'Scan Nearby',
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('contacts_broadcast_ping_button'),
                        onPressed:
                            discoveryService.isBroadcasting
                                ? null
                                : onBroadcastPing,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: ChirpColors.textPrimary,
                          side: const BorderSide(color: ChirpColors.cardBorder),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 13,
                            vertical: 9,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                        icon: const Icon(Icons.campaign_rounded, size: 16),
                        label: Text(
                          discoveryService.isBroadcasting
                              ? 'Broadcasting...'
                              : 'Announce Presence',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('contacts_pair_code_button'),
                        onPressed: onOpenPairDialog,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: ChirpColors.textPrimary,
                          side: const BorderSide(color: ChirpColors.cardBorder),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 13,
                            vertical: 9,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                        icon: const Icon(Icons.qr_code_2_rounded, size: 16),
                        label: const Text(
                          'Pair Device',
                          style: TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ],
                  ),
                  if (pairingCoordinator != null &&
                      pairingCoordinator!.isBusy) ...[
                    const SizedBox(height: 12),
                    Container(
                      key: const ValueKey('automatic_pairing_status_banner'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: ChirpColors.cardElevated,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: ChirpColors.headerMint.withValues(alpha: 0.45),
                        ),
                      ),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: ChirpColors.headerMint,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              pairingCoordinator!.statusMessage,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: ChirpColors.textPrimary,
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: () => pairingCoordinator!.cancelPairing(),
                            child: const Text(
                              'Cancel',
                              style: TextStyle(color: Color(0xFFFF8F9B)),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ] else if (pairingCoordinator != null &&
                      (pairingCoordinator!.phase ==
                              AutomaticPairingPhase.failed ||
                          pairingCoordinator!.phase ==
                              AutomaticPairingPhase.timedOut) &&
                      pairingCoordinator!.lastErrorMessage != null) ...[
                    const SizedBox(height: 12),
                    Container(
                      key: const ValueKey('contacts_connection_error_banner'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFF341C22),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: const Color(0xFF9C4150).withValues(alpha: 0.7),
                        ),
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.info_outline_rounded,
                            size: 16,
                            color: Color(0xFFF3B7BC),
                          ),
                          const SizedBox(width: 9),
                          Expanded(
                            child: Text(
                              pairingCoordinator!.lastErrorMessage!,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Color(0xFFF3B7BC),
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            _SectionHeading(
              title: 'Nearby Devices',
              trailing: '${filteredDiscovered.length} detected',
            ),
            const SizedBox(height: 8),
            if (filteredDiscovered.isEmpty)
              _EmptyHintBox(
                icon:
                    isUnavailable
                        ? Icons.mic_off_rounded
                        : Icons.spatial_audio_off_rounded,
                message:
                    isUnavailable
                        ? (discoveryService.unavailableReason ??
                            'Microphone unavailable for discovery.')
                        : (isScanning
                            ? 'Listening for offline ChirpDrop beacons over audio...'
                            : 'No nearby devices detected yet. Nearby devices must be broadcasting a ChirpDrop beacon or scanning nearby.'),
              )
            else
              for (final device in filteredDiscovered)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _DiscoveredDeviceTile(
                    device: device,
                    trustedPeers: trustedPeers,
                    onPair: onOpenPairDialog,
                    onConnect: onConnectDevice != null
                        ? () => onConnectDevice!(device)
                        : null,
                    connectBusy: pairingCoordinator?.isBusy ?? false,
                    onOpenChat: onOpenPeerChat,
                  ),
                ),
            const SizedBox(height: 18),
            _SectionHeading(
              title: 'Trusted Devices',
              trailing: '${filteredTrusted.length} verified',
            ),
            const SizedBox(height: 8),
            if (filteredTrusted.isEmpty)
              const _EmptyHintBox(
                icon: Icons.verified_user_outlined,
                message:
                    'No remembered trusted devices yet. Complete offline verification once to keep a device trusted across app restarts.',
              )
            else
              for (final peer in filteredTrusted)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _TrustedPeerTile(
                    peer: peer,
                    peerProfile: peerProfiles[peer.pairId],
                    isConnected: connectedPairIds.contains(peer.pairId),
                    onOpenChat: () => onOpenPeerChat(peer),
                    onManageKeys: onOpenPairDialog,
                    onUnpair: () => onUnpairPeer(peer),
                    onReconnect:
                        onReconnectPeer != null
                            ? () => onReconnectPeer!(peer)
                            : null,
                    onDisconnect:
                        onDisconnectPeer != null
                            ? () => onDisconnectPeer!(peer)
                            : null,
                    onDeleteContact:
                        onDeleteContact != null
                            ? () => onDeleteContact!(peer)
                            : null,
                  ),
                ),
            if (pendingPeers.isNotEmpty) ...[
              const SizedBox(height: 18),
              _SectionHeading(
                title: 'Verification Pending',
                trailing: '${pendingPeers.length}',
              ),
              const SizedBox(height: 8),
              for (final peer in pendingPeers)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _PendingPeerTile(
                    peer: peer,
                    onConfirmSas: onOpenPairDialog,
                    onUnpair: () => onUnpairPeer(peer),
                  ),
                ),
            ],
            const SizedBox(height: 18),
            _SavedContactsSection(
              contactBookStore: contactBookStore,
              externalSearchQuery: searchQuery,
              onDeleteSavedContact: onDeleteSavedContact,
            ),
          ],
        );
      },
    );
  }
}

class _SavedContactsSection extends StatefulWidget {
  const _SavedContactsSection({
    required this.contactBookStore,
    required this.externalSearchQuery,
    this.onDeleteSavedContact,
  });

  final ContactBookStore? contactBookStore;
  final String externalSearchQuery;
  final ValueChanged<SavedContactRecord>? onDeleteSavedContact;

  @override
  State<_SavedContactsSection> createState() => _SavedContactsSectionState();
}

class _SavedContactsSectionState extends State<_SavedContactsSection> {
  final TextEditingController _searchController = TextEditingController();

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.contactBookStore;
    final localQuery = _searchController.text;
    final effectiveQuery =
        localQuery.trim().isNotEmpty ? localQuery : widget.externalSearchQuery;
    final filteredContacts =
        store == null
            ? const <SavedContactRecord>[]
            : store.search(effectiveQuery);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SectionHeading(
          title: 'Saved Contacts',
          trailing: '${filteredContacts.length} saved',
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('saved_contacts_search_field'),
          controller: _searchController,
          onChanged: (_) => setState(() {}),
          style: const TextStyle(
            color: ChirpColors.textPrimary,
            fontSize: 13,
          ),
          decoration: InputDecoration(
            hintText: 'Search saved contacts by name, ID, or bio...',
            hintStyle: const TextStyle(
              color: ChirpColors.textMuted,
              fontSize: 12.5,
            ),
            prefixIcon: const Icon(
              Icons.search_rounded,
              size: 18,
              color: ChirpColors.textMuted,
            ),
            suffixIcon:
                localQuery.isNotEmpty
                    ? IconButton(
                      key: const ValueKey('saved_contacts_search_clear'),
                      icon: const Icon(
                        Icons.close_rounded,
                        size: 17,
                        color: ChirpColors.textMuted,
                      ),
                      onPressed: () {
                        _searchController.clear();
                        setState(() {});
                      },
                    )
                    : null,
            filled: true,
            fillColor: ChirpColors.cardSurface,
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 10,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: const BorderSide(color: ChirpColors.cardBorder),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: const BorderSide(color: ChirpColors.cardBorder),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(
                color: ChirpColors.headerMint.withValues(alpha: 0.6),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        if (filteredContacts.isEmpty)
          _EmptyHintBox(
            icon: Icons.contacts_outlined,
            message:
                effectiveQuery.trim().isNotEmpty
                    ? 'No saved contacts match "${effectiveQuery.trim()}".'
                    : 'No saved contacts yet. Save a contact card from a verified chat — saved contacts stay separate from paired devices.',
          )
        else
          for (final contact in filteredContacts)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _SavedContactTile(
                contact: contact,
                onDelete: () {
                  if (widget.onDeleteSavedContact != null) {
                    widget.onDeleteSavedContact!(contact);
                  } else if (store != null) {
                    store.deleteContact(contact.chirpDropId);
                  }
                },
              ),
            ),
      ],
    );
  }
}

class _SavedContactTile extends StatelessWidget {
  const _SavedContactTile({
    required this.contact,
    required this.onDelete,
  });

  final SavedContactRecord contact;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final about = contact.about.trim();

    return Container(
      key: ValueKey('saved_contact_card_${contact.chirpDropId}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          PeerAvatar(
            initials: initialsFromName(contact.displayName),
            gradientColors: avatarGradientForSeed(contact.chirpDropId),
            size: 46,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        contact.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: ChirpColors.textPrimary,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF5B041).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: const Color(0xFFF5B041).withValues(alpha: 0.4),
                        ),
                      ),
                      child: const Text(
                        'Not paired',
                        style: TextStyle(
                          color: Color(0xFFFCE4B8),
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  '${contact.chirpDropId} • Saved contact info only',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
                if (about.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    about,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: ChirpColors.textMuted,
                      fontSize: 12,
                    ),
                  ),
                ],
              ],
            ),
          ),
          IconButton(
            key: ValueKey('delete_saved_contact_${contact.chirpDropId}'),
            tooltip: 'Delete saved contact',
            onPressed: onDelete,
            icon: const Icon(
              Icons.delete_outline_rounded,
              size: 19,
              color: Color(0xFFF3B7BC),
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.title, required this.trailing});

  final String title;
  final String trailing;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: const TextStyle(
              color: ChirpColors.textPrimary,
              fontSize: 16,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.2,
            ),
          ),
        ),
        Text(
          trailing,
          style: const TextStyle(
            color: ChirpColors.textSecondary,
            fontSize: 12,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
      child: child,
    );
  }
}

class _EmptyHintBox extends StatelessWidget {
  const _EmptyHintBox({required this.icon, required this.message});

  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
      child: Row(
        children: [
          Icon(icon, size: 20, color: ChirpColors.textSecondary),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                color: ChirpColors.textSecondary,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DiscoveredDeviceTile extends StatelessWidget {
  const _DiscoveredDeviceTile({
    required this.device,
    required this.trustedPeers,
    required this.onPair,
    this.onConnect,
    this.connectBusy = false,
    required this.onOpenChat,
  });

  final DiscoveredDevice device;
  final List<PairedPeerRecord> trustedPeers;
  final VoidCallback onPair;
  final VoidCallback? onConnect;
  final bool connectBusy;
  final ValueChanged<PairedPeerRecord> onOpenChat;

  @override
  Widget build(BuildContext context) {
    PairedPeerRecord? matched;
    if (device.pairId != null) {
      for (final p in trustedPeers) {
        if (p.pairId == device.pairId && p.isVerified) {
          matched = p;
          break;
        }
      }
    }

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
      child: Row(
        children: [
          PeerAvatar(
            initials: initialsFromName(device.displayName),
            gradientColors: avatarGradientForSeed(device.fingerprintPrefix),
            size: 46,
            showOnlineDot: device.isTrusted,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  device.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '${device.platformLabel} • Ephemeral ${device.fingerprintPrefix} • '
                  'Unverified beacon',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          matched != null
              ? ElevatedButton(
                onPressed: () => onOpenChat(matched!),
                style: ElevatedButton.styleFrom(
                  backgroundColor: ChirpColors.pillLight,
                  foregroundColor: ChirpColors.pillDarkText,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                child: const Text('Chat'),
              )
              : (onConnect != null
                  ? ElevatedButton(
                    key: ValueKey('connect_discovered_${device.deviceId}'),
                    onPressed: connectBusy ? null : onConnect,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: ChirpColors.pillLight,
                      foregroundColor: ChirpColors.pillDarkText,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    child: const Text(
                      'Connect',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  )
                  : OutlinedButton(
                    onPressed: onPair,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ChirpColors.textPrimary,
                      side: const BorderSide(color: ChirpColors.cardBorder),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    child: const Text('Pair'),
                  )),
        ],
      ),
    );
  }
}

class _TrustedPeerTile extends StatelessWidget {
  const _TrustedPeerTile({
    required this.peer,
    required this.isConnected,
    required this.onOpenChat,
    required this.onManageKeys,
    required this.onUnpair,
    this.peerProfile,
    this.onReconnect,
    this.onDisconnect,
    this.onDeleteContact,
  });

  final PairedPeerRecord peer;
  final PeerUserProfile? peerProfile;
  final bool isConnected;
  final VoidCallback onOpenChat;
  final VoidCallback onManageKeys;
  final VoidCallback onUnpair;
  final VoidCallback? onReconnect;
  final VoidCallback? onDisconnect;
  final VoidCallback? onDeleteContact;

  static String _formatLastConnected(DateTime? utc) {
    if (utc == null) {
      return 'Trusted offline peer';
    }
    final local = utc.toLocal();
    final diff = DateTime.now().difference(local);
    if (diff.inSeconds < 60) {
      return 'Last connected just now';
    }
    if (diff.inMinutes < 60) {
      return 'Last connected ${diff.inMinutes}m ago';
    }
    if (diff.inHours < 24) {
      return 'Last connected ${diff.inHours}h ago';
    }
    final month = local.month.toString().padLeft(2, '0');
    final day = local.day.toString().padLeft(2, '0');
    return 'Last connected ${local.year}-$month-$day';
  }

  @override
  Widget build(BuildContext context) {
    final displayName =
        (peerProfile != null && peerProfile!.displayName.trim().isNotEmpty)
            ? peerProfile!.displayName.trim()
            : peer.peerName;
    final statusColor =
        isConnected ? ChirpColors.onlineGreen : ChirpColors.textMuted;
    final statusLabel = isConnected ? 'Connected' : 'Offline';
    final platformText =
        peer.peerPlatform.trim().isEmpty ? 'Device' : peer.peerPlatform.trim();
    final idPart =
        peerProfile != null ? ' • ${peerProfile!.chirpDropId}' : '';
    final subtitleText =
        isConnected
            ? '$platformText$idPart • Connected securely'
            : '$platformText$idPart • ${_formatLastConnected(peer.lastConnectedAtUtc)}';

    return Container(
      key: ValueKey('trusted_peer_card_${peer.pairId}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color:
              isConnected
                  ? ChirpColors.onlineGreen.withValues(alpha: 0.45)
                  : ChirpColors.cardBorder,
        ),
      ),
      child: Row(
        children: [
          PeerAvatar(
            initials: initialsFromName(displayName),
            gradientColors: avatarGradientForSeed(peer.pairId),
            size: 46,
            showOnlineDot: isConnected,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: ChirpColors.textPrimary,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: statusColor.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: statusColor.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Text(
                        statusLabel,
                        style: TextStyle(
                          color: statusColor,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  subtitleText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (!isConnected && onReconnect != null) ...[
            ElevatedButton(
              key: ValueKey('reconnect_trusted_peer_${peer.pairId}'),
              onPressed: onReconnect,
              style: ElevatedButton.styleFrom(
                backgroundColor: ChirpColors.violetAccent,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
              child: const Text(
                'Reconnect',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(width: 6),
          ],
          ElevatedButton(
            onPressed: onOpenChat,
            style: ElevatedButton.styleFrom(
              backgroundColor: ChirpColors.pillLight,
              foregroundColor: ChirpColors.pillDarkText,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(999),
              ),
            ),
            child: const Text(
              'Chat',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
            ),
          ),
          PopupMenuButton<String>(
            key: ValueKey('trusted_peer_menu_${peer.pairId}'),
            color: ChirpColors.cardElevated,
            icon: const Icon(
              Icons.more_vert_rounded,
              color: ChirpColors.textSecondary,
            ),
            onSelected: (value) {
              if (value == 'keys') {
                onManageKeys();
              } else if (value == 'disconnect' && onDisconnect != null) {
                onDisconnect!();
              } else if (value == 'unpair') {
                onUnpair();
              } else if (value == 'delete' && onDeleteContact != null) {
                onDeleteContact!();
              }
            },
            itemBuilder:
                (context) => [
                  if (isConnected && onDisconnect != null)
                    PopupMenuItem<String>(
                      key: ValueKey('disconnect_trusted_peer_${peer.pairId}'),
                      value: 'disconnect',
                      child: const Text(
                        'Disconnect',
                        style: TextStyle(color: ChirpColors.textPrimary),
                      ),
                    ),
                  const PopupMenuItem<String>(
                    value: 'keys',
                    child: Text(
                      'Inspect SAS & Keys',
                      style: TextStyle(color: ChirpColors.textPrimary),
                    ),
                  ),
                  const PopupMenuItem<String>(
                    value: 'unpair',
                    child: Text(
                      'Unpair & Revoke Trust',
                      style: TextStyle(color: Color(0xFFFCE4B8)),
                    ),
                  ),
                  if (onDeleteContact != null)
                    PopupMenuItem<String>(
                      key: ValueKey('delete_contact_${peer.pairId}'),
                      value: 'delete',
                      child: const Text(
                        'Delete Contact & Chat',
                        style: TextStyle(color: Color(0xFFF3B7BC)),
                      ),
                    ),
                ],
          ),
        ],
      ),
    );
  }
}

class _PendingPeerTile extends StatelessWidget {
  const _PendingPeerTile({
    required this.peer,
    required this.onConfirmSas,
    required this.onUnpair,
  });

  final PairedPeerRecord peer;
  final VoidCallback onConfirmSas;
  final VoidCallback onUnpair;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: ValueKey('pending_peer_card_${peer.pairId}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: const Color(0xFFF5B041).withValues(alpha: 0.45),
        ),
      ),
      child: Row(
        children: [
          PeerAvatar(
            initials: initialsFromName(peer.peerName),
            gradientColors: avatarGradientForSeed(peer.pairId),
            size: 44,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  peer.peerName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'SAS code ${peer.sasCode} awaiting explicit confirmation',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFFCE4B8),
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: onConfirmSas,
            child: const Text('Verify SAS'),
          ),
          IconButton(
            tooltip: 'Discard unverified pairing',
            onPressed: onUnpair,
            icon: const Icon(
              Icons.close_rounded,
              size: 18,
              color: Color(0xFFF3B7BC),
            ),
          ),
        ],
      ),
    );
  }
}
