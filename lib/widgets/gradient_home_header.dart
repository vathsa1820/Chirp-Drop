import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../models/home_models.dart';
import '../services/discovery/acoustic_discovery_service.dart';
import '../theme/chirpdrop_theme.dart';
import 'peer_avatar.dart';

class GradientHomeHeader extends StatelessWidget {
  const GradientHomeHeader({
    super.key,
    required this.profile,
    required this.quickPeers,
    required this.searchController,
    required this.searchQuery,
    required this.discoveryStatus,
    required this.isBroadcastingBeacon,
    required this.onSearchChanged,
    required this.onClearSearch,
    required this.onToggleScanning,
    required this.onPeerTap,
    required this.onPairPressed,
    this.onNavigate,
    this.isCompact = false,
  });

  final LocalProfile profile;
  final List<NearbyPeer> quickPeers;
  final TextEditingController searchController;
  final String searchQuery;
  final DiscoveryStatus discoveryStatus;
  final bool isBroadcastingBeacon;
  final ValueChanged<String> onSearchChanged;
  final VoidCallback onClearSearch;
  final VoidCallback onToggleScanning;
  final ValueChanged<NearbyPeer> onPeerTap;
  final VoidCallback onPairPressed;
  final ValueChanged<HomeNavDestination>? onNavigate;
  final bool isCompact;

  @override
  Widget build(BuildContext context) {
    final radius = isCompact ? 26.0 : 30.0;
    final horizontalPad = isCompact ? 16.0 : 20.0;
    final statusSubtitle = switch (discoveryStatus) {
      DiscoveryStatus.scanning =>
        isBroadcastingBeacon
            ? 'Broadcasting & scanning nearby sound...'
            : 'Listening for acoustic beacons...',
      DiscoveryStatus.unavailable => 'Discovery mic unavailable',
      DiscoveryStatus.idle => profile.statusLabel,
    };

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: const LinearGradient(
          begin: Alignment(-0.85, -1.0),
          end: Alignment(0.95, 1.0),
          colors: [
            ChirpColors.headerMint,
            Color(0xFF7D95AA),
            ChirpColors.headerPeriwinkle,
          ],
          stops: [0.0, 0.45, 1.0],
        ),
        boxShadow: [
          BoxShadow(
            color: ChirpColors.headerPeriwinkle.withValues(alpha: 0.16),
            blurRadius: 28,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Stack(
          children: [
            Positioned(
              right: -36,
              top: -40,
              child: Container(
                width: 170,
                height: 170,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      Colors.white.withValues(alpha: 0.16),
                      Colors.white.withValues(alpha: 0.0),
                    ],
                  ),
                ),
              ),
            ),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.white.withValues(alpha: 0.06),
                      Colors.black.withValues(alpha: 0.14),
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                horizontalPad,
                16,
                horizontalPad,
                16,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      PopupMenuButton<HomeNavDestination>(
                        key: const ValueKey('home_profile_menu_button'),
                        tooltip: 'Profile & Navigation Menu',
                        color: ChirpColors.cardElevated,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(18),
                          side: const BorderSide(color: ChirpColors.cardBorder),
                        ),
                        onSelected: (dest) => onNavigate?.call(dest),
                        itemBuilder:
                            (context) => [
                              PopupMenuItem<HomeNavDestination>(
                                enabled: false,
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: 210,
                                  ),
                                  child: Row(
                                    children: [
                                      PeerAvatar(
                                        initials: profile.initials,
                                        gradientColors: profile.gradientColors,
                                        imagePath: profile.photoPath,
                                        size: 40,
                                        borderRadius: 13,
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              profile.displayName,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: ChirpColors.textPrimary,
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              profile.chirpDropId,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: ChirpColors.headerMint,
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const PopupMenuDivider(),
                              const PopupMenuItem<HomeNavDestination>(
                                key: ValueKey('menu_open_profile'),
                                value: HomeNavDestination.profile,
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.person_outline_rounded,
                                      size: 17,
                                      color: ChirpColors.textSecondary,
                                    ),
                                    SizedBox(width: 10),
                                    Text(
                                      'Profile',
                                      style: TextStyle(
                                        color: ChirpColors.textPrimary,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const PopupMenuItem<HomeNavDestination>(
                                value: HomeNavDestination.nearby,
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.devices_outlined,
                                      size: 17,
                                      color: ChirpColors.textSecondary,
                                    ),
                                    SizedBox(width: 10),
                                    Flexible(
                                      child: Text(
                                        'Contacts & Devices',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: ChirpColors.textPrimary,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const PopupMenuItem<HomeNavDestination>(
                                value: HomeNavDestination.transfers,
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.swap_vert_rounded,
                                      size: 17,
                                      color: ChirpColors.textSecondary,
                                    ),
                                    SizedBox(width: 10),
                                    Flexible(
                                      child: Text(
                                        'Acoustic File Transfer',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: ChirpColors.textPrimary,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const PopupMenuItem<HomeNavDestination>(
                                value: HomeNavDestination.settings,
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.verified_user_outlined,
                                      size: 17,
                                      color: ChirpColors.textSecondary,
                                    ),
                                    SizedBox(width: 10),
                                    Flexible(
                                      child: Text(
                                        'Pairing & Security',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: ChirpColors.textPrimary,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                        child: Container(
                          padding: const EdgeInsets.only(right: 4),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            color: Colors.black.withValues(alpha: 0.14),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              PeerAvatar(
                                initials: profile.initials,
                                gradientColors: profile.gradientColors,
                                imagePath: profile.photoPath,
                                size: 36,
                                ringColor: Colors.white.withValues(alpha: 0.35),
                                ringWidth: 1.5,
                              ),
                              const Icon(
                                Icons.keyboard_arrow_down_rounded,
                                color: Colors.white,
                                size: 17,
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              profile.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.2,
                              ),
                            ),
                            Text(
                              '${profile.deviceName} • $statusSubtitle',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.85),
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      _PairActionPill(
                        key: const ValueKey('header_pair_device_button'),
                        onTap: onPairPressed,
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  _GlassSearchBar(
                    controller: searchController,
                    searchQuery: searchQuery,
                    onChanged: onSearchChanged,
                    onClear: onClearSearch,
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    height: 82,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: [
                        _DiscoveryScanButton(
                          discoveryStatus: discoveryStatus,
                          onTap: onToggleScanning,
                        ),
                        const SizedBox(width: 14),
                        if (quickPeers.isEmpty)
                          Container(
                            width: isCompact ? 220 : 250,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.16),
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.16),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  discoveryStatus == DiscoveryStatus.scanning
                                      ? 'Listening for beacons...'
                                      : 'No remembered devices yet',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  'Tap Scan for acoustic beacons or + Pair to trust a device.',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.8),
                                    fontSize: 11,
                                    height: 1.25,
                                  ),
                                ),
                              ],
                            ),
                          )
                        else
                          for (final peer in quickPeers) ...[
                            _QuickPeerAvatarItem(
                              peer: peer,
                              onTap: () => onPeerTap(peer),
                            ),
                            const SizedBox(width: 14),
                          ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PairActionPill extends StatelessWidget {
  const _PairActionPill({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.24),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.25),
              width: 1,
            ),
          ),
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.add_rounded, color: Colors.white, size: 15),
              SizedBox(width: 4),
              Text(
                'Pair',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GlassSearchBar extends StatelessWidget {
  const _GlassSearchBar({
    required this.controller,
    required this.searchQuery,
    required this.onChanged,
    required this.onClear,
  });

  final TextEditingController controller;
  final String searchQuery;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.2),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.14),
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.search_rounded,
                size: 19,
                color: Colors.white.withValues(alpha: 0.78),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: TextField(
                  controller: controller,
                  onChanged: onChanged,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w400,
                  ),
                  cursorColor: Colors.white,
                  decoration: InputDecoration(
                    hintText: 'Search chats or devices',
                    hintStyle: TextStyle(
                      color: Colors.white.withValues(alpha: 0.72),
                      fontSize: 14,
                      fontWeight: FontWeight.w400,
                    ),
                    border: InputBorder.none,
                    isDense: true,
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
              ),
              if (searchQuery.isNotEmpty)
                GestureDetector(
                  onTap: onClear,
                  child: Icon(
                    Icons.close_rounded,
                    size: 17,
                    color: Colors.white.withValues(alpha: 0.8),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DiscoveryScanButton extends StatelessWidget {
  const _DiscoveryScanButton({
    required this.discoveryStatus,
    required this.onTap,
  });

  final DiscoveryStatus discoveryStatus;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isScanning = discoveryStatus == DiscoveryStatus.scanning;
    final isUnavailable = discoveryStatus == DiscoveryStatus.unavailable;

    final label = switch (discoveryStatus) {
      DiscoveryStatus.scanning => 'Scanning',
      DiscoveryStatus.unavailable => 'Mic Off',
      DiscoveryStatus.idle => 'Scan',
    };
    final IconData icon = switch (discoveryStatus) {
      DiscoveryStatus.scanning => Icons.radar_rounded,
      DiscoveryStatus.unavailable => Icons.mic_off_rounded,
      DiscoveryStatus.idle => Icons.graphic_eq_rounded,
    };

    return Tooltip(
      message:
          isScanning
              ? 'Tap to stop acoustic beacon scanning'
              : 'Scan for nearby ChirpDrop beacons over audio',
      child: GestureDetector(
        key: const ValueKey('header_discovery_scan_button'),
        onTap: onTap,
        child: SizedBox(
          width: 60,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                width: 54,
                height: 54,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color:
                      isScanning
                          ? Colors.white.withValues(alpha: 0.26)
                          : isUnavailable
                          ? Colors.black.withValues(alpha: 0.28)
                          : Colors.white.withValues(alpha: 0.16),
                  border: Border.all(
                    color:
                        isScanning
                            ? Colors.white
                            : isUnavailable
                            ? const Color(0xFFF3B7BC)
                            : Colors.white.withValues(alpha: 0.65),
                    width: isScanning ? 2.0 : 1.5,
                  ),
                ),
                child: Icon(icon, color: Colors.white, size: 22),
              ),
              const SizedBox(height: 6),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.94),
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuickPeerAvatarItem extends StatelessWidget {
  const _QuickPeerAvatarItem({
    required this.peer,
    required this.onTap,
  });

  final NearbyPeer peer;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: 62,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PeerAvatar(
              initials: peer.initials,
              gradientColors: peer.gradientColors,
              size: 54,
              ringColor:
                  peer.isTrusted
                      ? ChirpColors.onlineGreen.withValues(alpha: 0.85)
                      : Colors.white.withValues(alpha: 0.4),
              ringWidth: 2,
              showOnlineDot: peer.isTrusted,
              badgeCount: peer.unreadCount,
              deviceKind: peer.kind,
            ),
            const SizedBox(height: 6),
            Text(
              peer.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.92),
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
