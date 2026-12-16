import 'package:material_ui/material_ui.dart';

import '../../models/chat_models.dart';
import '../../theme/chirpdrop_theme.dart';

/// Polished dark-indigo transfer progress card blending Image 1's glowing bar
/// aesthetic with Image 2's telemetry (speed, ETA, pause/cancel/completed states).
class FileTransferCard extends StatelessWidget {
  const FileTransferCard({
    super.key,
    required this.transfer,
    required this.onTogglePause,
    required this.onCancel,
    this.onRestart,
  });

  final ChatTransferData transfer;
  final VoidCallback onTogglePause;
  final VoidCallback onCancel;
  final VoidCallback? onRestart;

  @override
  Widget build(BuildContext context) {
    final pct = (transfer.progress * 100).round().clamp(0, 100);
    final visual = _TransferVisual.from(transfer.status);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        color: ChirpColors.indigoCardBase,
        border: Border.all(
          color: visual.cardBorderColor,
          width: 1.1,
        ),
        gradient: RadialGradient(
          center: const Alignment(0.0, 0.2),
          radius: 1.1,
          colors: [
            visual.glowColor.withValues(alpha: 0.45),
            ChirpColors.indigoCardBase,
          ],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 46,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(11),
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color(0xFF2B285A),
                      Color(0xFF15162B),
                    ],
                  ),
                  border: Border.all(
                    color: ChirpColors.indigoPillBorder.withValues(alpha: 0.45),
                  ),
                ),
                child: Icon(
                  visual.fileIcon,
                  size: 20,
                  color: visual.accentColor,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      transfer.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ChirpColors.textPrimary,
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.1,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      transfer.fileSizeLabel,
                      style: const TextStyle(
                        color: ChirpColors.textSecondary,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: visual.badgeFillColor,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: visual.badgeBorderColor),
                ),
                child: Text(
                  visual.statusLabel,
                  style: TextStyle(
                    color: visual.badgeTextColor,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          // Inner glowing progress container
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
            decoration: BoxDecoration(
              color: ChirpColors.indigoPillFill.withValues(alpha: 0.46),
              borderRadius: BorderRadius.circular(13),
              border: Border.all(
                color: visual.pillBorderColor,
                width: 1,
              ),
            ),
            child: Column(
              children: [
                Row(
                  children: [
                    Icon(
                      visual.progressIcon,
                      size: 15,
                      color: visual.accentColor,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        _headlineStatusText(transfer),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: ChirpColors.textPrimary,
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '$pct%',
                      style: const TextStyle(
                        color: ChirpColors.textPrimary,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 9),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final fillRatio =
                        transfer.status == FileTransferCardStatus.completed
                            ? 1.0
                            : transfer.progress.clamp(0.0, 1.0);
                    final fillWidth = constraints.maxWidth * fillRatio;
                    return Stack(
                      children: [
                        Container(
                          height: 4.5,
                          width: constraints.maxWidth,
                          decoration: BoxDecoration(
                            color: ChirpColors.progressTrack,
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                        AnimatedContainer(
                          duration: const Duration(milliseconds: 220),
                          height: 4.5,
                          width: fillWidth,
                          decoration: BoxDecoration(
                            color: visual.barColor,
                            borderRadius: BorderRadius.circular(999),
                            boxShadow: [
                              BoxShadow(
                                color: visual.barColor.withValues(alpha: 0.55),
                                blurRadius: 8,
                              ),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _speedSummaryText(transfer),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: ChirpColors.textSecondary,
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        _etaSummaryText(transfer),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: const TextStyle(
                          color: ChirpColors.textSecondary,
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          _TransferActionBar(
            status: transfer.status,
            onTogglePause: onTogglePause,
            onCancel: onCancel,
            onRestart: onRestart,
          ),
        ],
      ),
    );
  }

  String _headlineStatusText(ChatTransferData data) {
    return switch (data.status) {
      FileTransferCardStatus.transferring =>
        data.isOutgoing ? 'Sending offline' : 'Receiving offline',
      FileTransferCardStatus.paused => 'Transfer paused',
      FileTransferCardStatus.completed => 'Transfer complete',
      FileTransferCardStatus.cancelled => 'Transfer cancelled',
    };
  }

  String _speedSummaryText(ChatTransferData data) {
    return switch (data.status) {
      FileTransferCardStatus.transferring => 'Speed: ${data.speedLabel}',
      FileTransferCardStatus.paused => 'Speed: 0 B/s (Paused)',
      FileTransferCardStatus.completed => 'Avg: ${data.speedLabel}',
      FileTransferCardStatus.cancelled => 'Stopped before completion',
    };
  }

  String _etaSummaryText(ChatTransferData data) {
    return switch (data.status) {
      FileTransferCardStatus.transferring => data.etaLabel,
      FileTransferCardStatus.paused => 'Waiting to resume',
      FileTransferCardStatus.completed => data.etaLabel,
      FileTransferCardStatus.cancelled => 'Cancelled',
    };
  }
}

class _TransferActionBar extends StatelessWidget {
  const _TransferActionBar({
    required this.status,
    required this.onTogglePause,
    required this.onCancel,
    required this.onRestart,
  });

  final FileTransferCardStatus status;
  final VoidCallback onTogglePause;
  final VoidCallback onCancel;
  final VoidCallback? onRestart;

  @override
  Widget build(BuildContext context) {
    if (status == FileTransferCardStatus.completed) {
      return const Row(
        children: [
          Icon(
            Icons.verified_user_outlined,
            size: 14,
            color: ChirpColors.onlineGreen,
          ),
          SizedBox(width: 6),
          Expanded(
            child: Text(
              'Integrity verified • Saved locally',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Color(0xFFBDEFD0),
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      );
    }

    if (status == FileTransferCardStatus.cancelled) {
      return Row(
        children: [
          const Expanded(
            child: Text(
              'Transfer aborted',
              style: TextStyle(
                color: ChirpColors.textMuted,
                fontSize: 11.5,
              ),
            ),
          ),
          if (onRestart != null)
            _ActionPillButton(
              icon: Icons.refresh_rounded,
              label: 'Retry',
              onTap: onRestart!,
              isPrimary: true,
            ),
        ],
      );
    }

    final isPaused = status == FileTransferCardStatus.paused;
    return Row(
      children: [
        Expanded(
          child: _ActionPillButton(
            icon: isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
            label: isPaused ? 'Resume' : 'Pause',
            onTap: onTogglePause,
            isPrimary: true,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _ActionPillButton(
            icon: Icons.close_rounded,
            label: 'Cancel',
            onTap: onCancel,
            isPrimary: false,
          ),
        ),
      ],
    );
  }
}

class _ActionPillButton extends StatelessWidget {
  const _ActionPillButton({
    required this.icon,
    required this.label,
    required this.onTap,
    required this.isPrimary,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool isPrimary;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: isPrimary
              ? ChirpColors.pillLight
              : ChirpColors.cardElevated,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: isPrimary ? ChirpColors.pillLight : ChirpColors.cardBorder,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 15,
              color: isPrimary
                  ? ChirpColors.pillDarkText
                  : ChirpColors.textPrimary,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                color: isPrimary
                    ? ChirpColors.pillDarkText
                    : ChirpColors.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TransferVisual {
  const _TransferVisual({
    required this.statusLabel,
    required this.fileIcon,
    required this.progressIcon,
    required this.accentColor,
    required this.glowColor,
    required this.barColor,
    required this.cardBorderColor,
    required this.pillBorderColor,
    required this.badgeFillColor,
    required this.badgeBorderColor,
    required this.badgeTextColor,
  });

  final String statusLabel;
  final IconData fileIcon;
  final IconData progressIcon;
  final Color accentColor;
  final Color glowColor;
  final Color barColor;
  final Color cardBorderColor;
  final Color pillBorderColor;
  final Color badgeFillColor;
  final Color badgeBorderColor;
  final Color badgeTextColor;

  static _TransferVisual from(FileTransferCardStatus status) {
    return switch (status) {
      FileTransferCardStatus.transferring => _TransferVisual(
          statusLabel: 'Active',
          fileIcon: Icons.description_rounded,
          progressIcon: Icons.cloud_upload_outlined,
          accentColor: ChirpColors.violetAccent,
          glowColor: ChirpColors.indigoGlowCore,
          barColor: Colors.white,
          cardBorderColor: ChirpColors.cardBorder,
          pillBorderColor: ChirpColors.indigoPillBorder.withValues(alpha: 0.8),
          badgeFillColor: ChirpColors.indigoPillFill,
          badgeBorderColor: ChirpColors.indigoPillBorder,
          badgeTextColor: ChirpColors.textPrimary,
        ),
      FileTransferCardStatus.paused => _TransferVisual(
          statusLabel: 'Paused',
          fileIcon: Icons.pause_circle_outline_rounded,
          progressIcon: Icons.pause_rounded,
          accentColor: const Color(0xFFF5B041),
          glowColor: const Color(0xFF423217),
          barColor: const Color(0xFFF5B041),
          cardBorderColor: const Color(0xFF4E3D22),
          pillBorderColor: const Color(0xFF70582D),
          badgeFillColor: const Color(0xFFF5B041).withValues(alpha: 0.14),
          badgeBorderColor: const Color(0xFFF5B041).withValues(alpha: 0.45),
          badgeTextColor: const Color(0xFFFCE4B8),
        ),
      FileTransferCardStatus.completed => _TransferVisual(
          statusLabel: 'Completed',
          fileIcon: Icons.task_alt_rounded,
          progressIcon: Icons.check_circle_outline_rounded,
          accentColor: ChirpColors.onlineGreen,
          glowColor: const Color(0xFF184435),
          barColor: ChirpColors.onlineGreen,
          cardBorderColor: ChirpColors.onlineGreen.withValues(alpha: 0.38),
          pillBorderColor: ChirpColors.onlineGreen.withValues(alpha: 0.48),
          badgeFillColor: ChirpColors.onlineGreen.withValues(alpha: 0.15),
          badgeBorderColor: ChirpColors.onlineGreen.withValues(alpha: 0.45),
          badgeTextColor: const Color(0xFFD6F9E3),
        ),
      FileTransferCardStatus.cancelled => _TransferVisual(
          statusLabel: 'Cancelled',
          fileIcon: Icons.cancel_outlined,
          progressIcon: Icons.close_rounded,
          accentColor: const Color(0xFFE06C75),
          glowColor: const Color(0xFF3E1C22),
          barColor: const Color(0xFFE06C75),
          cardBorderColor: const Color(0xFF4A252C),
          pillBorderColor: const Color(0xFF6B323D),
          badgeFillColor: const Color(0xFFE06C75).withValues(alpha: 0.14),
          badgeBorderColor: const Color(0xFFE06C75).withValues(alpha: 0.42),
          badgeTextColor: const Color(0xFFF3CDD1),
        ),
    };
  }
}
