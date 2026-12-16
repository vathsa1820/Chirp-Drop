import 'dart:io' show File;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../models/chat_models.dart';
import '../services/transfer/acoustic_receive_controller.dart';
import '../theme/chirpdrop_theme.dart';

/// Real acoustic file-reception card integrated into ChirpDrop 2.0's dark
/// indigo glass aesthetic, driven directly by [AcousticReceiveController].
class AcousticReceiveCard extends StatelessWidget {
  const AcousticReceiveCard({
    super.key,
    required this.controller,
    this.compact = false,
  });

  final AcousticReceiveController controller;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final phase = controller.phase;
        final pct = (controller.progress * 100).round().clamp(0, 100);
        final visual = _PhaseVisual.from(phase);
        final title = controller.incomingFileName ?? 'Acoustic File Receiver';
        final subtitle = _buildSubtitle();
        final badCount =
            controller.corruptedPacketsCount + controller.framesFailed;
        final diag = controller.diagnostics;

        return Container(
          padding: EdgeInsets.all(compact ? 14 : 18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(22),
            color: ChirpColors.indigoCardBase,
            border: Border.all(
              color: visual.borderColor,
              width: 1.15,
            ),
            gradient: RadialGradient(
              center: const Alignment(0.0, 0.2),
              radius: 1.15,
              colors: [
                visual.glowColor.withValues(alpha: 0.48),
                ChirpColors.indigoCardBase,
              ],
            ),
            boxShadow: [
              BoxShadow(
                color: visual.glowColor.withValues(alpha: 0.22),
                blurRadius: 24,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 46,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [Color(0xFF2B285A), Color(0xFF15162B)],
                      ),
                      border: Border.all(
                        color: ChirpColors.indigoPillBorder.withValues(
                          alpha: 0.5,
                        ),
                      ),
                    ),
                    child: Icon(
                      visual.headerIcon,
                      size: 21,
                      color: visual.accentColor,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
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
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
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
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: visual.badgeFill,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: visual.badgeBorder),
                    ),
                    child: Text(
                      visual.badgeLabel,
                      style: TextStyle(
                        color: visual.accentColor,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
                decoration: BoxDecoration(
                  color: ChirpColors.indigoPillFill.withValues(alpha: 0.48),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: visual.pillBorder),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Icon(
                          visual.statusIcon,
                          size: 15,
                          color: visual.accentColor,
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            controller.statusMessage,
                            maxLines: 2,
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
                        final fillRatio = phase == AcousticReceivePhase.completed
                            ? 1.0
                            : controller.progress.clamp(0.0, 1.0);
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
                              width: constraints.maxWidth * fillRatio,
                              decoration: BoxDecoration(
                                color: visual.barColor,
                                borderRadius: BorderRadius.circular(999),
                                boxShadow: [
                                  BoxShadow(
                                    color: visual.barColor.withValues(
                                      alpha: 0.55,
                                    ),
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
                            (phase == AcousticReceivePhase.interrupted ||
                                    phase == AcousticReceivePhase.resuming) &&
                                controller.remainingChunksCount != null
                                ? 'Remaining chunks: ${controller.remainingChunksCount} • Chunks: ${controller.receivedChunks}/${controller.expectedChunks ?? "?"}'
                                : 'Chunks: ${controller.receivedChunks}/${controller.expectedChunks ?? "?"}',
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
                            'Decoded: ${controller.framesDecoded} • Dup: ${controller.duplicatePacketsCount} • Bad: $badCount',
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
                    const SizedBox(height: 6),
                    _RxDiagnosticsPanel(
                      controller: controller,
                      diagnostics: diag,
                      compact: compact,
                    ),
                  ],
                ),
              ),
              if (phase == AcousticReceivePhase.completed &&
                  controller.savedFilePath != null) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: ChirpColors.onlineGreen.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: ChirpColors.onlineGreen.withValues(alpha: 0.36),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Text(
                            'Completed',
                            style: TextStyle(
                              color: ChirpColors.onlineGreen,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const Spacer(),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: ChirpColors.onlineGreen.withValues(
                                alpha: 0.16,
                              ),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              inferChatFileType(
                                controller.incomingFileName ??
                                    controller.savedFilePath!,
                              ).name.toUpperCase(),
                              style: const TextStyle(
                                color: ChirpColors.onlineGreen,
                                fontSize: 9.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (inferChatFileType(
                                controller.incomingFileName ??
                                    controller.savedFilePath!,
                              ) ==
                              ChatFileType.image &&
                          File(controller.savedFilePath!).existsSync() &&
                          File(controller.savedFilePath!).lengthSync() > 0) ...[
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: Image.file(
                            File(controller.savedFilePath!),
                            width: double.infinity,
                            height: 140,
                            cacheWidth: (controller.incomingFileName ??
                                        controller.savedFilePath!)
                                    .toLowerCase()
                                    .endsWith('.gif')
                                ? null
                                : 720,
                            fit: BoxFit.cover,
                            errorBuilder: (c, e, s) => Container(
                              height: 64,
                              width: double.infinity,
                              decoration: BoxDecoration(
                                color: ChirpColors.cardSurface,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: const Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.broken_image_outlined,
                                    size: 18,
                                    color: ChirpColors.textSecondary,
                                  ),
                                  SizedBox(width: 8),
                                  Text(
                                    'Preview unavailable (file saved safely)',
                                    style: TextStyle(
                                      color: ChirpColors.textSecondary,
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Saved: ${controller.savedFilePath}',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: ChirpColors.textPrimary,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          InkWell(
                            key: const ValueKey('copy_saved_file_path_button'),
                            onTap: () {
                              Clipboard.setData(
                                ClipboardData(text: controller.savedFilePath!),
                              );
                            },
                            borderRadius: BorderRadius.circular(6),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 3,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.copy_rounded,
                                    size: 13,
                                    color: ChirpColors.onlineGreen,
                                  ),
                                  SizedBox(width: 3),
                                  Text(
                                    'Copy Path',
                                    style: TextStyle(
                                      color: ChirpColors.onlineGreen,
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (controller.verifiedSha256Hex != null) ...[
                        const SizedBox(height: 3),
                        Text(
                          'SHA-256: ${controller.verifiedSha256Hex}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: ChirpColors.onlineGreen,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ] else if ((phase == AcousticReceivePhase.error ||
                      phase == AcousticReceivePhase.recoveryFailed) &&
                  controller.lastErrorMessage != null) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFE05263).withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: const Color(0xFFE05263).withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    controller.lastErrorMessage!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFFF8F9B),
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      controller.isListening
                          ? (controller.inputDeviceName ??
                                '48 kHz Acoustic Stream Active')
                          : '48 kHz OFDM • Blind Variable-Length',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: ChirpColors.textMuted,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  if (controller.canDiscardPartialTransfer) ...[
                    TextButton(
                      key: const ValueKey('discard_partial_transfer_button'),
                      onPressed: controller.discardPartialTransfer,
                      style: TextButton.styleFrom(
                        foregroundColor: const Color(0xFFFFB284),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: const StadiumBorder(),
                      ),
                      child: const Text(
                        'Discard',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  if (!controller.isListening)
                    TextButton.icon(
                      onPressed: controller.startListening,
                      style: TextButton.styleFrom(
                        backgroundColor: ChirpColors.pillLight,
                        foregroundColor: ChirpColors.pillDarkText,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        shape: const StadiumBorder(),
                      ),
                      icon: const Icon(Icons.mic_rounded, size: 16),
                      label: const Text(
                        'Start Listening',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    )
                  else
                    TextButton.icon(
                      onPressed: phase == AcousticReceivePhase.starting
                          ? null
                          : controller.stopListening,
                      style: TextButton.styleFrom(
                        backgroundColor: const Color(
                          0xFFE05263,
                        ).withValues(alpha: 0.18),
                        foregroundColor: const Color(0xFFFF8F9B),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        shape: const StadiumBorder(),
                        side: BorderSide(
                          color: const Color(
                            0xFFE05263,
                          ).withValues(alpha: 0.55),
                        ),
                      ),
                      icon: const Icon(Icons.stop_circle_outlined, size: 16),
                      label: Text(
                        phase == AcousticReceivePhase.starting
                            ? 'Starting...'
                            : 'Stop Listening',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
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

  String _buildSubtitle() {
    final total = controller.totalBytes;
    if (total != null) {
      return '${controller.receivedBytes} / $total B';
    }
    if (controller.receivedBytes > 0) {
      return '${controller.receivedBytes} B buffered (${controller.receivedChunks} chunks)';
    }
    return '48 kHz mono Float32 • SHA-256 verified';
  }
}

class _RxDiagnosticsPanel extends StatelessWidget {
  const _RxDiagnosticsPanel({
    required this.controller,
    required this.diagnostics,
    required this.compact,
  });

  final AcousticReceiveController controller;
  final AcousticReceiveDiagnostics diagnostics;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final minConf = diagnostics.minChirpConfidence?.toStringAsFixed(2) ?? '-';
    final avgConf = diagnostics.avgChirpConfidence?.toStringAsFixed(2) ?? '-';
    final cfo = diagnostics.lastCfoHz != null
        ? '${diagnostics.lastCfoHz!.toStringAsFixed(2)}Hz'
        : '-';
    final snr = diagnostics.lastEstimatedSnrDb != null
        ? '${diagnostics.lastEstimatedSnrDb!.toStringAsFixed(1)}dB'
        : '-';
    final inband = diagnostics.lastLtfInbandRatio?.toStringAsFixed(2) ?? '-';
    final stage = diagnostics.lastFailureStage?.name ?? 'none';

    return Container(
      key: const ValueKey('rx_diagnostics_summary'),
      width: double.infinity,
      padding: EdgeInsets.symmetric(horizontal: 9, vertical: compact ? 6 : 7),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: ChirpColors.indigoPillBorder.withValues(alpha: 0.3),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'RMS ${diagnostics.inputRms.toStringAsFixed(4)} • Pk ${diagnostics.inputPeak.toStringAsFixed(3)} • Chirps ${diagnostics.detectedChirpCount}/${diagnostics.rejectedChirpCount} (min $minConf avg $avgConf)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 10.5,
                  ),
                ),
              ),
              InkWell(
                key: const ValueKey('copy_rx_diagnostics_button'),
                onTap: () {
                  Clipboard.setData(
                    ClipboardData(text: controller.formatDiagnosticsReport()),
                  );
                },
                borderRadius: BorderRadius.circular(6),
                child: const Padding(
                  padding: EdgeInsets.all(3),
                  child: Icon(
                    Icons.copy_rounded,
                    size: 13,
                    color: ChirpColors.textMuted,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            'META ${diagnostics.decodedMetaCount} • CHUNK ${diagnostics.decodedChunkCount} (${controller.negotiatedChunkSize != null ? "${controller.negotiatedChunkSize}B" : "-"}) • '
            '${controller.confirmedGoodputBytesPerSecond.toStringAsFixed(1)} B/s • CRC fails ${diagnostics.crcFailureCount} • Stage $stage (CFO $cfo SNR $snr IB $inband)',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: ChirpColors.textMuted,
              fontSize: 10,
            ),
          ),
        ],
      ),
    );
  }
}

class _PhaseVisual {
  const _PhaseVisual({
    required this.headerIcon,
    required this.statusIcon,
    required this.badgeLabel,
    required this.accentColor,
    required this.barColor,
    required this.borderColor,
    required this.pillBorder,
    required this.badgeFill,
    required this.badgeBorder,
    required this.glowColor,
  });

  final IconData headerIcon;
  final IconData statusIcon;
  final String badgeLabel;
  final Color accentColor;
  final Color barColor;
  final Color borderColor;
  final Color pillBorder;
  final Color badgeFill;
  final Color badgeBorder;
  final Color glowColor;

  factory _PhaseVisual.from(AcousticReceivePhase phase) {
    return switch (phase) {
      AcousticReceivePhase.idle => _PhaseVisual(
        headerIcon: Icons.graphic_eq_rounded,
        statusIcon: Icons.hearing_outlined,
        badgeLabel: 'Idle',
        accentColor: ChirpColors.textSecondary,
        barColor: ChirpColors.headerPeriwinkle,
        borderColor: ChirpColors.cardBorder,
        pillBorder: ChirpColors.indigoPillBorder.withValues(alpha: 0.45),
        badgeFill: ChirpColors.cardElevated,
        badgeBorder: ChirpColors.cardBorder,
        glowColor: ChirpColors.indigoGlowCore,
      ),
      AcousticReceivePhase.starting ||
      AcousticReceivePhase.listening => _PhaseVisual(
        headerIcon: Icons.mic_rounded,
        statusIcon: Icons.waves_rounded,
        badgeLabel: phase == AcousticReceivePhase.starting
            ? 'Starting'
            : 'Listening',
        accentColor: ChirpColors.headerMint,
        barColor: ChirpColors.headerMint,
        borderColor: ChirpColors.headerMint.withValues(alpha: 0.55),
        pillBorder: ChirpColors.headerMint.withValues(alpha: 0.45),
        badgeFill: ChirpColors.headerMint.withValues(alpha: 0.16),
        badgeBorder: ChirpColors.headerMint.withValues(alpha: 0.45),
        glowColor: ChirpColors.indigoGlowCore,
      ),
      AcousticReceivePhase.receiving ||
      AcousticReceivePhase.verifying => _PhaseVisual(
        headerIcon: Icons.downloading_rounded,
        statusIcon: Icons.sync_rounded,
        badgeLabel: phase == AcousticReceivePhase.verifying
            ? 'Verifying'
            : 'Receiving',
        accentColor: ChirpColors.violetAccent,
        barColor: Colors.white,
        borderColor: ChirpColors.indigoPillBorder.withValues(alpha: 0.72),
        pillBorder: ChirpColors.indigoPillBorder.withValues(alpha: 0.68),
        badgeFill: ChirpColors.indigoPillFill.withValues(alpha: 0.8),
        badgeBorder: ChirpColors.indigoPillBorder.withValues(alpha: 0.7),
        glowColor: ChirpColors.indigoGlowCore,
      ),
      AcousticReceivePhase.recovering => _PhaseVisual(
        headerIcon: Icons.manage_search_rounded,
        statusIcon: Icons.restore_rounded,
        badgeLabel: 'Recovering',
        accentColor: ChirpColors.headerMint,
        barColor: ChirpColors.headerMint,
        borderColor: ChirpColors.headerMint.withValues(alpha: 0.55),
        pillBorder: ChirpColors.headerMint.withValues(alpha: 0.45),
        badgeFill: ChirpColors.headerMint.withValues(alpha: 0.16),
        badgeBorder: ChirpColors.headerMint.withValues(alpha: 0.45),
        glowColor: ChirpColors.indigoGlowCore,
      ),
      AcousticReceivePhase.resuming => _PhaseVisual(
        headerIcon: Icons.play_for_work_rounded,
        statusIcon: Icons.sync_rounded,
        badgeLabel: 'Resuming',
        accentColor: ChirpColors.headerMint,
        barColor: ChirpColors.headerMint,
        borderColor: ChirpColors.headerMint.withValues(alpha: 0.7),
        pillBorder: ChirpColors.headerMint.withValues(alpha: 0.55),
        badgeFill: ChirpColors.headerMint.withValues(alpha: 0.18),
        badgeBorder: ChirpColors.headerMint.withValues(alpha: 0.55),
        glowColor: ChirpColors.indigoGlowCore,
      ),
      AcousticReceivePhase.interrupted => _PhaseVisual(
        headerIcon: Icons.pause_circle_outline_rounded,
        statusIcon: Icons.history_rounded,
        badgeLabel: 'Interrupted',
        accentColor: const Color(0xFFF5B041),
        barColor: const Color(0xFFF5B041),
        borderColor: const Color(0xFFF5B041).withValues(alpha: 0.55),
        pillBorder: const Color(0xFFF5B041).withValues(alpha: 0.45),
        badgeFill: const Color(0xFFF5B041).withValues(alpha: 0.14),
        badgeBorder: const Color(0xFFF5B041).withValues(alpha: 0.45),
        glowColor: const Color(0xFF423217),
      ),
      AcousticReceivePhase.completed => _PhaseVisual(
        headerIcon: Icons.verified_rounded,
        statusIcon: Icons.check_circle_outline_rounded,
        badgeLabel: 'Verified',
        accentColor: ChirpColors.onlineGreen,
        barColor: ChirpColors.onlineGreen,
        borderColor: ChirpColors.onlineGreen.withValues(alpha: 0.5),
        pillBorder: ChirpColors.onlineGreen.withValues(alpha: 0.42),
        badgeFill: ChirpColors.onlineGreen.withValues(alpha: 0.14),
        badgeBorder: ChirpColors.onlineGreen.withValues(alpha: 0.42),
        glowColor: const Color(0xFF164A32),
      ),
      AcousticReceivePhase.recoveryFailed || AcousticReceivePhase.error =>
        _PhaseVisual(
          headerIcon: Icons.error_outline_rounded,
          statusIcon: Icons.warning_amber_rounded,
          badgeLabel: phase == AcousticReceivePhase.recoveryFailed
              ? 'Recovery failed'
              : 'Failed',
          accentColor: const Color(0xFFFF8F9B),
          barColor: const Color(0xFFE05263),
          borderColor: const Color(0xFFE05263).withValues(alpha: 0.5),
          pillBorder: const Color(0xFFE05263).withValues(alpha: 0.4),
          badgeFill: const Color(0xFFE05263).withValues(alpha: 0.15),
          badgeBorder: const Color(0xFFE05263).withValues(alpha: 0.42),
          glowColor: const Color(0xFF4F1D28),
        ),
    };
  }
}
