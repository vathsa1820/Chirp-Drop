import 'package:material_ui/material_ui.dart';

import '../../services/transfer/acoustic_send_controller.dart';
import '../../theme/chirpdrop_theme.dart';

/// Compact live acoustic transmission progress banner shown inside [ChatScreen]
/// while selecting, encoding, or transmitting a real file over OFDM audio.
class AcousticSendCard extends StatelessWidget {
  const AcousticSendCard({
    super.key,
    required this.controller,
  });

  final AcousticSendController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final phase = controller.phase;
        if (phase == AcousticSendPhase.idle) {
          return const SizedBox.shrink();
        }

        final pct = (controller.progress * 100).round().clamp(0, 100);
        final visual = _SendVisual.from(
          phase,
          requireAck: controller.requireAck,
          shaConfirmed: controller.receiverSha256Confirmed,
        );
        final fileTitle = controller.fileName ?? 'Selecting file...';
        final sizeSubtitle = controller.requireAck
            ? 'Confirmed: ${controller.bytesConfirmed} / ${controller.totalBytes} B • TX: ${controller.bytesTransmitted} B'
            : '${controller.bytesSent} / ${controller.totalBytes} B';

        return Container(
          margin: const EdgeInsets.fromLTRB(14, 0, 14, 8),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: ChirpColors.indigoCardBase,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: visual.borderColor, width: 1.1),
            gradient: RadialGradient(
              center: const Alignment(0.0, 0.2),
              radius: 1.15,
              colors: [
                visual.glowColor.withValues(alpha: 0.44),
                ChirpColors.indigoCardBase,
              ],
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(visual.icon, size: 18, color: visual.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          fileTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: ChirpColors.textPrimary,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          sizeSubtitle,
                          style: const TextStyle(
                            color: ChirpColors.textSecondary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: visual.accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: visual.accent.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Text(
                      visual.badgeLabel,
                      style: TextStyle(
                        color: visual.accent,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      controller.statusMessage,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ChirpColors.textPrimary,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '$pct%',
                    style: const TextStyle(
                      color: ChirpColors.textPrimary,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              LayoutBuilder(
                builder: (context, constraints) {
                  return Stack(
                    children: [
                      Container(
                        height: 4,
                        width: constraints.maxWidth,
                        decoration: BoxDecoration(
                          color: ChirpColors.progressTrack,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        height: 4,
                        width: constraints.maxWidth * controller.progress.clamp(0.0, 1.0),
                        decoration: BoxDecoration(
                          color: visual.barColor,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 6),
              if (phase == AcousticSendPhase.error &&
                  controller.errorMessage != null) ...[
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFE05263).withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: const Color(0xFFE05263).withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    controller.errorMessage!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFFF8F9B),
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Chunk: ${controller.selectedChunkSize} B${controller.usesAdaptiveChunkSize ? " (adaptive)" : ""} • '
                      'Goodput: ${controller.confirmedGoodputBytesPerSecond.toStringAsFixed(1)} B/s',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ChirpColors.headerPeriwinkle,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (phase == AcousticSendPhase.error &&
                  controller.errorMessage != null) ...[
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFE05263).withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: const Color(0xFFE05263).withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    controller.errorMessage!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFFF8F9B),
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
              Row(
                children: [
                  Expanded(
                    child: Text(
                      controller.requireAck
                          ? (controller.isResuming
                                ? 'Remaining chunks: ${controller.remainingChunksCount} • Confirmed: ${controller.ackedChunksCount}/${controller.totalChunks} • Retries: ${controller.retransmissionCount}'
                                : 'Chunks: ${controller.ackedChunksCount}/${controller.totalChunks} acked (${controller.sentChunks} tx) • Retries: ${controller.retransmissionCount}')
                          : 'Chunks: ${controller.sentChunks}/${controller.totalChunks} • '
                              'META: ${controller.metaSent ? "sent" : "pending"}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ChirpColors.textSecondary,
                        fontSize: 11,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (controller.isBusy)
                    TextButton.icon(
                      onPressed: controller.cancel,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        backgroundColor: const Color(0xFFE05263).withValues(
                          alpha: 0.16,
                        ),
                        foregroundColor: const Color(0xFFFF8F9B),
                        shape: const StadiumBorder(),
                      ),
                      icon: const Icon(Icons.close_rounded, size: 14),
                      label: const Text(
                        'Cancel Send',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    )
                  else
                    TextButton(
                      onPressed: controller.reset,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        foregroundColor: ChirpColors.textSecondary,
                      ),
                      child: const Text(
                        'Dismiss',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SendVisual {
  const _SendVisual({
    required this.icon,
    required this.badgeLabel,
    required this.accent,
    required this.barColor,
    required this.borderColor,
    required this.glowColor,
  });

  final IconData icon;
  final String badgeLabel;
  final Color accent;
  final Color barColor;
  final Color borderColor;
  final Color glowColor;

  static _SendVisual from(
    AcousticSendPhase phase, {
    required bool requireAck,
    required bool shaConfirmed,
  }) {
    return switch (phase) {
      AcousticSendPhase.idle ||
      AcousticSendPhase.picking ||
      AcousticSendPhase.preparing => _SendVisual(
        icon: Icons.upload_file_rounded,
        badgeLabel: phase == AcousticSendPhase.picking ? 'Picking' : 'Preparing',
        accent: ChirpColors.headerMint,
        barColor: ChirpColors.headerMint,
        borderColor: ChirpColors.cardBorder,
        glowColor: ChirpColors.indigoGlowCore,
      ),
      AcousticSendPhase.transmitting => _SendVisual(
        icon: Icons.spatial_audio_rounded,
        badgeLabel: 'Transmitting',
        accent: ChirpColors.violetAccent,
        barColor: Colors.white,
        borderColor: ChirpColors.indigoPillBorder.withValues(alpha: 0.72),
        glowColor: ChirpColors.indigoGlowCore,
      ),
      AcousticSendPhase.resuming => _SendVisual(
        icon: Icons.play_circle_outline_rounded,
        badgeLabel: 'Resuming',
        accent: ChirpColors.headerMint,
        barColor: ChirpColors.headerMint,
        borderColor: ChirpColors.headerMint.withValues(alpha: 0.7),
        glowColor: ChirpColors.indigoGlowCore,
      ),
      AcousticSendPhase.waitingForAck => _SendVisual(
        icon: Icons.hearing_rounded,
        badgeLabel: 'Waiting for receiver ACK',
        accent: ChirpColors.headerMint,
        barColor: ChirpColors.headerPeriwinkle,
        borderColor: ChirpColors.headerMint.withValues(alpha: 0.55),
        glowColor: ChirpColors.indigoGlowCore,
      ),
      AcousticSendPhase.retransmitting => _SendVisual(
        icon: Icons.replay_rounded,
        badgeLabel: 'Retransmitting',
        accent: const Color(0xFFF5B041),
        barColor: const Color(0xFFF5B041),
        borderColor: const Color(0xFFF5B041).withValues(alpha: 0.6),
        glowColor: const Color(0xFF423217),
      ),
      AcousticSendPhase.completed => _SendVisual(
        icon: Icons.check_circle_outline_rounded,
        badgeLabel: (!requireAck || shaConfirmed)
            ? (requireAck ? 'Receiver verified' : 'Sent')
            : 'Waiting for receiver ACK',
        accent: ChirpColors.onlineGreen,
        barColor: ChirpColors.onlineGreen,
        borderColor: ChirpColors.onlineGreen.withValues(alpha: 0.48),
        glowColor: const Color(0xFF164A32),
      ),
      AcousticSendPhase.cancelled => _SendVisual(
        icon: Icons.cancel_outlined,
        badgeLabel: 'Cancelled',
        accent: const Color(0xFFF5B041),
        barColor: const Color(0xFFF5B041),
        borderColor: const Color(0xFF4E3D22),
        glowColor: const Color(0xFF423217),
      ),
      AcousticSendPhase.error => _SendVisual(
        icon: Icons.error_outline_rounded,
        badgeLabel: 'Failed',
        accent: const Color(0xFFFF8F9B),
        barColor: const Color(0xFFE05263),
        borderColor: const Color(0xFFE05263).withValues(alpha: 0.5),
        glowColor: const Color(0xFF4F1D28),
      ),
    };
  }
}
