import 'package:material_ui/material_ui.dart';

import '../models/home_models.dart';
import '../services/discovery/acoustic_discovery_service.dart';
import '../theme/chirpdrop_theme.dart';
import 'peer_avatar.dart';

class EmptySectionState extends StatelessWidget {
  const EmptySectionState({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.actionLabel,
    this.onAction,
    this.secondaryActionLabel,
    this.onSecondaryAction,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String? actionLabel;
  final VoidCallback? onAction;
  final String? secondaryActionLabel;
  final VoidCallback? onSecondaryAction;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 30),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: ChirpColors.cardElevated,
              border: Border.all(color: ChirpColors.cardBorder),
            ),
            child: Icon(
              icon,
              size: 24,
              color: ChirpColors.textSecondary,
            ),
          ),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: ChirpColors.textPrimary,
              fontSize: 16,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: ChirpColors.textSecondary,
              fontSize: 13,
              height: 1.4,
            ),
          ),
          if ((actionLabel != null && onAction != null) ||
              (secondaryActionLabel != null && onSecondaryAction != null)) ...[
            const SizedBox(height: 18),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                if (actionLabel != null && onAction != null)
                  ElevatedButton(
                    onPressed: onAction,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: ChirpColors.pillLight,
                      foregroundColor: ChirpColors.pillDarkText,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 11,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    child: Text(
                      actionLabel!,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                if (secondaryActionLabel != null && onSecondaryAction != null)
                  OutlinedButton(
                    onPressed: onSecondaryAction,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ChirpColors.textPrimary,
                      side: const BorderSide(color: ChirpColors.cardBorder),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 11,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    child: Text(secondaryActionLabel!),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Honest desktop placeholder displayed beside the chat list before a thread
/// is selected. Never displays fake mesh statuses or sample file transfers.
class DesktopHomeOverviewPanel extends StatelessWidget {
  const DesktopHomeOverviewPanel({
    super.key,
    required this.profile,
    required this.trustedCount,
    required this.discoveredCount,
    required this.discoveryStatus,
    required this.isTransferActive,
    required this.onToggleScanning,
    required this.onOpenPairDialog,
    required this.onOpenTransfers,
    required this.onOpenBroadcastRoom,
  });

  final LocalProfile profile;
  final int trustedCount;
  final int discoveredCount;
  final DiscoveryStatus discoveryStatus;
  final bool isTransferActive;
  final VoidCallback onToggleScanning;
  final VoidCallback onOpenPairDialog;
  final VoidCallback onOpenTransfers;
  final VoidCallback onOpenBroadcastRoom;

  @override
  Widget build(BuildContext context) {
    final discoveryLabel = switch (discoveryStatus) {
      DiscoveryStatus.scanning => 'Scanning sound...',
      DiscoveryStatus.unavailable => 'Mic unavailable',
      DiscoveryStatus.idle => '$discoveredCount heard',
    };

    return Container(
      margin: const EdgeInsets.fromLTRB(0, 12, 16, 12),
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface.withValues(alpha: 0.78),
        borderRadius: BorderRadius.circular(30),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 68,
                  height: 68,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: const LinearGradient(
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
                        blurRadius: 24,
                      ),
                    ],
                  ),
                  child: const Icon(
                    Icons.chat_rounded,
                    color: Colors.white,
                    size: 30,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  '${profile.displayName} • ${profile.deviceName}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.3,
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Select a conversation on the left, pair an offline device, or open Acoustic File Transfer.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 13.5,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: _MetricChip(
                        icon: Icons.verified_user_outlined,
                        label: 'Trusted Contacts',
                        value: '$trustedCount',
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _MetricChip(
                        icon: Icons.radar_rounded,
                        label: 'Discovery',
                        value: discoveryLabel,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _MetricChip(
                        icon: Icons.swap_vert_rounded,
                        label: 'File Transfer',
                        value: isTransferActive ? 'Active' : 'Idle',
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: [
                    ElevatedButton.icon(
                      onPressed: onOpenPairDialog,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: ChirpColors.pillLight,
                        foregroundColor: ChirpColors.pillDarkText,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 11,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      icon: const Icon(Icons.qr_code_2_rounded, size: 17),
                      label: const Text(
                        'Pair Device',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    OutlinedButton.icon(
                      onPressed: onOpenBroadcastRoom,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: ChirpColors.textPrimary,
                        side: const BorderSide(color: ChirpColors.cardBorder),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 11,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      icon: const Icon(Icons.graphic_eq_rounded, size: 17),
                      label: const Text('Open Broadcast Chat'),
                    ),
                    OutlinedButton.icon(
                      onPressed: onToggleScanning,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: ChirpColors.textPrimary,
                        side: const BorderSide(color: ChirpColors.cardBorder),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 11,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      icon: Icon(
                        discoveryStatus == DiscoveryStatus.scanning
                            ? Icons.stop_rounded
                            : Icons.radar_rounded,
                        size: 17,
                      ),
                      label: Text(
                        discoveryStatus == DiscoveryStatus.scanning
                            ? 'Stop Scan'
                            : 'Scan Nearby',
                      ),
                    ),
                    OutlinedButton.icon(
                      onPressed: onOpenTransfers,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: ChirpColors.textPrimary,
                        side: const BorderSide(color: ChirpColors.cardBorder),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 11,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      icon: const Icon(Icons.swap_vert_rounded, size: 17),
                      label: const Text('File Transfer'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MetricChip extends StatelessWidget {
  const _MetricChip({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: ChirpColors.cardElevated.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: ChirpColors.headerMint),
          const SizedBox(height: 6),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: ChirpColors.textPrimary,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: ChirpColors.textSecondary,
              fontSize: 11,
            ),
          ),
        ],
      ),
    );
  }
}

class QuickStatusHeader extends StatelessWidget {
  const QuickStatusHeader({
    super.key,
    required this.title,
    required this.subtitle,
  });

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        PeerAvatar(
          initials: initialsFromName(title),
          gradientColors: const [
            ChirpColors.headerMint,
            ChirpColors.headerPeriwinkle,
          ],
          size: 34,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  color: ChirpColors.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                subtitle,
                style: const TextStyle(
                  color: ChirpColors.textSecondary,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
