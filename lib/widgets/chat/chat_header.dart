import 'package:material_ui/material_ui.dart';

import '../../models/chat_models.dart';
import '../../models/home_models.dart' show initialsFromName;
import '../../theme/chirpdrop_theme.dart';
import '../peer_avatar.dart';

/// Clean dark messaging header displaying peer identity, honest security state,
/// and pairing controls without clickable fake connection-state cycles.
class ChatHeader extends StatelessWidget {
  const ChatHeader({
    super.key,
    required this.thread,
    required this.connectionState,
    required this.onBack,
    this.isEncrypted = false,
    this.isPeerConnected = false,
    this.peerDisplayNameOverride,
    this.peerChirpId,
    this.peerAbout,
    this.onOpenPairing,
    this.onShareProfile,
    this.onDeleteConversation,
    this.showBackButton = true,
  });

  final ChatThreadProfile thread;
  final PeerConnectionState connectionState;
  final VoidCallback onBack;
  final bool isEncrypted;
  final bool isPeerConnected;
  final String? peerDisplayNameOverride;
  final String? peerChirpId;
  final String? peerAbout;
  final VoidCallback? onOpenPairing;
  final VoidCallback? onShareProfile;
  final VoidCallback? onDeleteConversation;
  final bool showBackButton;

  @override
  Widget build(BuildContext context) {
    final statusStyle = _StatusBadgeStyle.from(
      connectionState,
      isEncrypted: isEncrypted,
    );
    final effectiveName =
        (peerDisplayNameOverride != null &&
                peerDisplayNameOverride!.trim().isNotEmpty)
            ? peerDisplayNameOverride!.trim()
            : thread.peerName;
    final subtitleParts = <String>[
      thread.deviceLabel,
      if (peerChirpId != null && peerChirpId!.trim().isNotEmpty)
        peerChirpId!.trim(),
    ];
    final effectiveSubtitle = subtitleParts.join(' • ');

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color(0xFF1D2030),
            Color(0xFF12131D),
          ],
        ),
        border: Border.all(
          color: ChirpColors.cardBorder.withValues(alpha: 0.9),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        children: [
          if (showBackButton) ...[
            Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: onBack,
                borderRadius: BorderRadius.circular(12),
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: ChirpColors.cardElevated,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: ChirpColors.cardBorder),
                  ),
                  child: const Icon(
                    Icons.arrow_back_ios_new_rounded,
                    color: ChirpColors.textPrimary,
                    size: 15,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          PeerAvatar(
            initials: initialsFromName(effectiveName),
            gradientColors: thread.gradientColors,
            size: 38,
            showOnlineDot: isPeerConnected,
            dotCutoutColor: const Color(0xFF171824),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  effectiveName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.1,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  effectiveSubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 11,
                  ),
                ),
                if (peerAbout != null && peerAbout!.trim().isNotEmpty)
                  Text(
                    peerAbout!.trim(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: ChirpColors.textMuted,
                      fontSize: 10.5,
                    ),
                  ),
              ],
            ),
          ),
          if (isEncrypted && onShareProfile != null) ...[
            const SizedBox(width: 4),
            Tooltip(
              message: 'Share my profile securely via ChirpText',
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: const ValueKey('chat_share_profile_button'),
                  onTap: onShareProfile,
                  borderRadius: BorderRadius.circular(10),
                  child: const SizedBox(
                    width: 28,
                    height: 28,
                    child: Icon(
                      Icons.badge_outlined,
                      size: 16,
                      color: ChirpColors.headerMint,
                    ),
                  ),
                ),
              ),
            ),
          ],
          if (onOpenPairing != null) ...[
            const SizedBox(width: 4),
            Tooltip(
              message:
                  isEncrypted
                      ? 'Verified Encrypted Pairing'
                      : 'Pair & Verify Device (Offline X25519 + SAS)',
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: const ValueKey('chat_offline_pairing_button'),
                  onTap: onOpenPairing,
                  borderRadius: BorderRadius.circular(999),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color:
                          isEncrypted
                              ? const Color(0xFF132D24)
                              : ChirpColors.cardElevated,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color:
                            isEncrypted
                                ? ChirpColors.onlineGreen.withValues(alpha: 0.45)
                                : ChirpColors.cardBorder,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          isEncrypted
                              ? Icons.verified_user_rounded
                              : Icons.qr_code_2_rounded,
                          size: 13,
                          color:
                              isEncrypted
                                  ? ChirpColors.onlineGreen
                                  : ChirpColors.textSecondary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          isEncrypted ? 'E2E' : 'Pair',
                          style: TextStyle(
                            color:
                                isEncrypted
                                    ? const Color(0xFFCCF5DC)
                                    : ChirpColors.textSecondary,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(width: 4),
          InkWell(
            onTap: onOpenPairing,
            borderRadius: BorderRadius.circular(999),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              decoration: BoxDecoration(
                color: statusStyle.backgroundColor,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: statusStyle.borderColor),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: statusStyle.dotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    statusStyle.label,
                    style: TextStyle(
                      color: statusStyle.textColor,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (onDeleteConversation != null) ...[
            const SizedBox(width: 4),
            Tooltip(
              message: 'Delete Conversation',
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: const ValueKey('chat_delete_conversation_button'),
                  onTap: onDeleteConversation,
                  borderRadius: BorderRadius.circular(10),
                  child: const SizedBox(
                    width: 26,
                    height: 26,
                    child: Icon(
                      Icons.delete_outline_rounded,
                      size: 16.5,
                      color: ChirpColors.textSecondary,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _StatusBadgeStyle {
  const _StatusBadgeStyle({
    required this.label,
    required this.dotColor,
    required this.backgroundColor,
    required this.borderColor,
    required this.textColor,
  });

  final String label;
  final Color dotColor;
  final Color backgroundColor;
  final Color borderColor;
  final Color textColor;

  static _StatusBadgeStyle from(
    PeerConnectionState state, {
    required bool isEncrypted,
  }) {
    if (isEncrypted || state == PeerConnectionState.verified) {
      return _StatusBadgeStyle(
        label: 'Verified',
        dotColor: ChirpColors.onlineGreen,
        backgroundColor: const Color(0xFF132D24),
        borderColor: ChirpColors.onlineGreen.withValues(alpha: 0.45),
        textColor: const Color(0xFFCCF5DC),
      );
    }
    if (state == PeerConnectionState.pendingTrust) {
      return _StatusBadgeStyle(
        label: 'Verify SAS',
        dotColor: const Color(0xFFF5B041),
        backgroundColor: const Color(0xFF2D2516),
        borderColor: const Color(0xFFF5B041).withValues(alpha: 0.48),
        textColor: const Color(0xFFFBE1B4),
      );
    }
    return const _StatusBadgeStyle(
      label: 'ChirpText',
      dotColor: ChirpColors.headerMint,
      backgroundColor: Color(0xFF182229),
      borderColor: ChirpColors.cardBorder,
      textColor: ChirpColors.textSecondary,
    );
  }
}
