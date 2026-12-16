import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../models/home_models.dart';
import '../theme/chirpdrop_theme.dart';
import 'peer_avatar.dart';

class DesktopNavRail extends StatelessWidget {
  const DesktopNavRail({
    super.key,
    required this.selected,
    required this.onSelect,
    this.profile,
    this.unreadChatsCount = 0,
    this.hasActiveTransfer = false,
  });

  final HomeNavDestination selected;
  final ValueChanged<HomeNavDestination> onSelect;
  final LocalProfile? profile;
  final int unreadChatsCount;
  final bool hasActiveTransfer;

  @override
  Widget build(BuildContext context) {
    final resolvedProfile = profile ?? LocalProfile.offlineAcoustic();

    return Container(
      width: 76,
      margin: const EdgeInsets.fromLTRB(12, 12, 8, 12),
      padding: const EdgeInsets.symmetric(vertical: 18),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(28),
        border: Border.all(
          color: ChirpColors.cardBorder.withValues(alpha: 0.9),
          width: 1,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.45),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Column(
        children: [
          PopupMenuButton<HomeNavDestination>(
            key: const ValueKey('desktop_nav_menu_button'),
            tooltip: 'Navigation & Profile Menu',
            color: ChirpColors.cardElevated,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: const BorderSide(color: ChirpColors.cardBorder),
            ),
            onSelected: onSelect,
            itemBuilder:
                (context) => [
                  PopupMenuItem<HomeNavDestination>(
                    enabled: false,
                    child: _NavProfileMenuHeader(profile: resolvedProfile),
                  ),
                  const PopupMenuDivider(),
                  const PopupMenuItem<HomeNavDestination>(
                    key: ValueKey('menu_open_profile'),
                    value: HomeNavDestination.profile,
                    child: _NavMenuEntryRow(
                      icon: Icons.person_outline_rounded,
                      label: 'Profile',
                    ),
                  ),
                  const PopupMenuItem<HomeNavDestination>(
                    value: HomeNavDestination.chats,
                    child: _NavMenuEntryRow(
                      icon: Icons.chat_bubble_outline_rounded,
                      label: 'Chats',
                    ),
                  ),
                  const PopupMenuItem<HomeNavDestination>(
                    value: HomeNavDestination.nearby,
                    child: _NavMenuEntryRow(
                      icon: Icons.devices_outlined,
                      label: 'Contacts & Devices',
                    ),
                  ),
                  const PopupMenuItem<HomeNavDestination>(
                    value: HomeNavDestination.transfers,
                    child: _NavMenuEntryRow(
                      icon: Icons.swap_vert_rounded,
                      label: 'Acoustic File Transfer',
                    ),
                  ),
                  const PopupMenuItem<HomeNavDestination>(
                    value: HomeNavDestination.settings,
                    child: _NavMenuEntryRow(
                      icon: Icons.verified_user_outlined,
                      label: 'Pairing & Security',
                    ),
                  ),
                ],
            child: _NavAvatarMenuTrigger(profile: resolvedProfile),
          ),
          const SizedBox(height: 18),
          _RailDestinationButton(
            key: const ValueKey('nav_rail_chats'),
            icon: Icons.chat_bubble_rounded,
            inactiveIcon: Icons.chat_bubble_outline_rounded,
            tooltip: 'Chats',
            label: 'Chats',
            badgeCount: unreadChatsCount,
            isSelected: selected == HomeNavDestination.chats,
            onTap: () => onSelect(HomeNavDestination.chats),
          ),
          const SizedBox(height: 10),
          _RailDestinationButton(
            key: const ValueKey('nav_rail_contacts'),
            icon: Icons.devices_rounded,
            inactiveIcon: Icons.devices_outlined,
            tooltip: 'Contacts & Devices',
            label: 'Contacts',
            isSelected: selected == HomeNavDestination.nearby,
            onTap: () => onSelect(HomeNavDestination.nearby),
          ),
          const SizedBox(height: 10),
          _RailDestinationButton(
            key: const ValueKey('nav_rail_transfers'),
            icon: Icons.swap_vert_circle_rounded,
            inactiveIcon: Icons.swap_vert_circle_outlined,
            tooltip: 'Acoustic File Transfer',
            label: 'Transfers',
            showPulseDot: hasActiveTransfer,
            isSelected: selected == HomeNavDestination.transfers,
            onTap: () => onSelect(HomeNavDestination.transfers),
          ),
          const Spacer(),
          _RailDestinationButton(
            key: const ValueKey('nav_rail_profile'),
            icon: Icons.person_rounded,
            inactiveIcon: Icons.person_outline_rounded,
            tooltip: 'User Profile',
            label: 'Profile',
            isSelected: selected == HomeNavDestination.profile,
            onTap: () => onSelect(HomeNavDestination.profile),
          ),
          const SizedBox(height: 10),
          _RailDestinationButton(
            key: const ValueKey('nav_rail_security'),
            icon: Icons.verified_user_rounded,
            inactiveIcon: Icons.verified_user_outlined,
            tooltip: 'Pairing & Security',
            label: 'Security',
            isSelected: selected == HomeNavDestination.settings,
            onTap: () => onSelect(HomeNavDestination.settings),
          ),
        ],
      ),
    );
  }
}

class _NavAvatarMenuTrigger extends StatelessWidget {
  const _NavAvatarMenuTrigger({required this.profile});

  final LocalProfile profile;

  @override
  Widget build(BuildContext context) {
    final hasPhoto =
        profile.photoPath != null && profile.photoPath!.trim().isNotEmpty;
    return Tooltip(
      message: '${profile.displayName} • Menu',
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          hasPhoto
              ? _NavPhotoSquareAvatar(profile: profile)
              : Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(15),
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      ChirpColors.headerMint,
                      ChirpColors.headerPeriwinkle,
                    ],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: ChirpColors.headerPeriwinkle.withValues(
                        alpha: 0.25,
                      ),
                      blurRadius: 12,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.menu_rounded,
                  color: Colors.white,
                  size: 21,
                ),
              ),
        ],
      ),
    );
  }
}

class _NavPhotoSquareAvatar extends StatelessWidget {
  const _NavPhotoSquareAvatar({required this.profile});

  final LocalProfile profile;

  @override
  Widget build(BuildContext context) {
    return PeerAvatar(
      initials: profile.initials,
      gradientColors: profile.gradientColors,
      imagePath: profile.photoPath,
      size: 44,
      borderRadius: 15,
      ringColor: ChirpColors.headerMint.withValues(alpha: 0.5),
      ringWidth: 1.5,
    );
  }
}

class _NavProfileMenuHeader extends StatelessWidget {
  const _NavProfileMenuHeader({required this.profile});

  final LocalProfile profile;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 210),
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
              crossAxisAlignment: CrossAxisAlignment.start,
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
    );
  }
}

class _NavMenuEntryRow extends StatelessWidget {
  const _NavMenuEntryRow({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 17, color: ChirpColors.textSecondary),
        const SizedBox(width: 10),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: ChirpColors.textPrimary,
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
    );
  }
}

class _RailDestinationButton extends StatelessWidget {
  const _RailDestinationButton({
    super.key,
    required this.icon,
    required this.inactiveIcon,
    required this.tooltip,
    required this.label,
    required this.isSelected,
    required this.onTap,
    this.badgeCount = 0,
    this.showPulseDot = false,
  });

  final IconData icon;
  final IconData inactiveIcon;
  final String tooltip;
  final String label;
  final bool isSelected;
  final VoidCallback onTap;
  final int badgeCount;
  final bool showPulseDot;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: 58,
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
              color:
                  isSelected
                      ? ChirpColors.pillLight
                      : ChirpColors.cardElevated.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color:
                    isSelected
                        ? ChirpColors.pillLight
                        : ChirpColors.cardBorder.withValues(alpha: 0.7),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Icon(
                      isSelected ? icon : inactiveIcon,
                      size: 20,
                      color:
                          isSelected
                              ? ChirpColors.pillDarkText
                              : ChirpColors.textSecondary,
                    ),
                    if (badgeCount > 0)
                      Positioned(
                        right: -9,
                        top: -6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4.5,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFF4F66A3),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            badgeCount > 99 ? '99+' : '$badgeCount',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 9,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      )
                    else if (showPulseDot)
                      Positioned(
                        right: -5,
                        top: -3,
                        child: Container(
                          width: 8,
                          height: 8,
                          decoration: const BoxDecoration(
                            color: ChirpColors.onlineGreen,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color:
                        isSelected
                            ? ChirpColors.pillDarkText
                            : ChirpColors.textSecondary,
                    fontSize: 10,
                    fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class FloatingPillBottomNav extends StatelessWidget {
  const FloatingPillBottomNav({
    super.key,
    required this.selected,
    required this.onSelect,
    this.unreadChatsCount = 0,
    this.hasActiveTransfer = false,
  });

  final HomeNavDestination selected;
  final ValueChanged<HomeNavDestination> onSelect;
  final int unreadChatsCount;
  final bool hasActiveTransfer;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(32),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          decoration: BoxDecoration(
            color: ChirpColors.dockSurface.withValues(alpha: 0.94),
            borderRadius: BorderRadius.circular(32),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.08),
              width: 1,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.52),
                blurRadius: 22,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _PillDockItem(
                key: const ValueKey('bottom_nav_chats'),
                icon: Icons.chat_bubble_outline_rounded,
                activeIcon: Icons.chat_bubble_rounded,
                label: 'Chats',
                badgeCount: unreadChatsCount,
                isSelected: selected == HomeNavDestination.chats,
                onTap: () => onSelect(HomeNavDestination.chats),
              ),
              const SizedBox(width: 5),
              _PillDockItem(
                key: const ValueKey('bottom_nav_contacts'),
                icon: Icons.devices_outlined,
                activeIcon: Icons.devices_rounded,
                label: 'Contacts',
                isSelected: selected == HomeNavDestination.nearby,
                onTap: () => onSelect(HomeNavDestination.nearby),
              ),
              const SizedBox(width: 5),
              _PillDockItem(
                key: const ValueKey('bottom_nav_transfers'),
                icon: Icons.swap_vert_rounded,
                activeIcon: Icons.swap_vert_rounded,
                label: 'Transfer',
                showPulseDot: hasActiveTransfer,
                isSelected: selected == HomeNavDestination.transfers,
                onTap: () => onSelect(HomeNavDestination.transfers),
              ),
              const SizedBox(width: 5),
              _PillDockItem(
                key: const ValueKey('bottom_nav_security'),
                icon: Icons.verified_user_outlined,
                activeIcon: Icons.verified_user_rounded,
                label: 'Security',
                isSelected: selected == HomeNavDestination.settings,
                onTap: () => onSelect(HomeNavDestination.settings),
              ),
              const SizedBox(width: 5),
              _PillDockItem(
                key: const ValueKey('bottom_nav_profile'),
                icon: Icons.person_outline_rounded,
                activeIcon: Icons.person_rounded,
                label: 'Profile',
                isSelected: selected == HomeNavDestination.profile,
                onTap: () => onSelect(HomeNavDestination.profile),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PillDockItem extends StatelessWidget {
  const _PillDockItem({
    super.key,
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.isSelected,
    required this.onTap,
    this.badgeCount = 0,
    this.showPulseDot = false,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool isSelected;
  final VoidCallback onTap;
  final int badgeCount;
  final bool showPulseDot;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        padding: EdgeInsets.symmetric(
          horizontal: isSelected ? 14 : 11,
          vertical: 10,
        ),
        decoration: BoxDecoration(
          color:
              isSelected ? ChirpColors.pillLight : ChirpColors.cardElevated,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Icon(
                  isSelected ? activeIcon : icon,
                  size: 18,
                  color:
                      isSelected
                          ? ChirpColors.pillDarkText
                          : ChirpColors.textSecondary,
                ),
                if (badgeCount > 0 && !isSelected)
                  Positioned(
                    right: -5,
                    top: -4,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                        color: ChirpColors.headerMint,
                        shape: BoxShape.circle,
                      ),
                    ),
                  )
                else if (showPulseDot && !isSelected)
                  Positioned(
                    right: -5,
                    top: -4,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                        color: ChirpColors.onlineGreen,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            ),
            if (isSelected) ...[
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(
                  color: ChirpColors.pillDarkText,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
