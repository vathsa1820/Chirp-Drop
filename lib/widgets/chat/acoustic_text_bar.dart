import 'package:material_ui/material_ui.dart';

import '../../services/ggwave/acoustic_text_controller.dart';
import '../../theme/chirpdrop_theme.dart';

/// Compact ChirpText acoustic listener bar embedded inside every chat view.
class AcousticTextBar extends StatelessWidget {
  const AcousticTextBar({
    super.key,
    required this.controller,
    required this.onToggleListening,
    this.onOpenAudioSettings,
  });

  final AcousticTextController controller;
  final VoidCallback onToggleListening;
  final VoidCallback? onOpenAudioSettings;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final state = controller.listenState;
        final isListening = controller.isListening;
        final isEncrypted = controller.isEncrypted;
        final Color accent = switch (state) {
          AcousticTextListenState.listening => ChirpColors.onlineGreen,
          AcousticTextListenState.starting => const Color(0xFFF5B041),
          AcousticTextListenState.error => const Color(0xFFE06C75),
          AcousticTextListenState.idle => ChirpColors.headerMint,
        };

        final String subtitle = switch (state) {
          AcousticTextListenState.idle =>
            isEncrypted
                ? 'ChirpText Encrypted • Tap Listen for incoming text'
                : 'ChirpText Ready • <=${controller.maxAllowedTextBytes} B',
          AcousticTextListenState.starting => 'Starting ChirpText mic...',
          AcousticTextListenState.listening =>
            controller.inputDeviceName != null
                ? 'Listening via ${controller.inputDeviceName}'
                : 'Listening for incoming ChirpText...',
          AcousticTextListenState.error =>
            controller.lastErrorMessage ?? 'ChirpText listener unavailable',
        };

        final buttonLabel = switch (state) {
          AcousticTextListenState.idle => 'Listen',
          AcousticTextListenState.starting => 'Starting',
          AcousticTextListenState.listening => 'Stop',
          AcousticTextListenState.error => 'Retry',
        };

        return Container(
          margin: const EdgeInsets.fromLTRB(14, 0, 14, 6),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
          decoration: BoxDecoration(
            color: ChirpColors.cardSurface.withValues(alpha: 0.96),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color:
                  isListening
                      ? accent.withValues(alpha: 0.55)
                      : ChirpColors.cardBorder,
            ),
          ),
          child: Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: accent,
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                isEncrypted ? Icons.lock_rounded : Icons.graphic_eq_rounded,
                size: 16,
                color: accent,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Text(
                          isEncrypted ? 'ChirpText E2E' : 'ChirpText',
                          style: const TextStyle(
                            color: ChirpColors.textPrimary,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (controller.sentCount > 0 ||
                            controller.receivedCount > 0) ...[
                          const SizedBox(width: 6),
                          Text(
                            '• ${controller.sentCount} tx / ${controller.receivedCount} rx',
                            style: const TextStyle(
                              color: ChirpColors.textMuted,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ],
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color:
                            state == AcousticTextListenState.error
                                ? const Color(0xFFF3B7BC)
                                : ChirpColors.textSecondary,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
              if (onOpenAudioSettings != null) ...[
                IconButton(
                  key: const ValueKey('chat_audio_device_settings_button'),
                  tooltip: 'Audio Device Settings',
                  onPressed: onOpenAudioSettings,
                  constraints: const BoxConstraints.tightFor(
                    width: 30,
                    height: 30,
                  ),
                  padding: EdgeInsets.zero,
                  icon: const Icon(
                    Icons.tune_rounded,
                    size: 16,
                    color: ChirpColors.textSecondary,
                  ),
                ),
                const SizedBox(width: 4),
              ],
              OutlinedButton.icon(
                key: const ValueKey('ggwave_listen_toggle_button'),
                onPressed: onToggleListening,
                icon: Icon(
                  isListening ? Icons.stop_rounded : Icons.hearing_rounded,
                  size: 14,
                  color: accent,
                ),
                label: Text(
                  buttonLabel,
                  style: TextStyle(
                    color: accent,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  side: BorderSide(color: accent.withValues(alpha: 0.45)),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
