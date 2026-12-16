import 'package:material_ui/material_ui.dart';

import '../../models/chat_models.dart';
import '../../theme/chirpdrop_theme.dart';
import 'file_attachment_card.dart';

/// Chat timeline message item rendering optional date separators, distinct
/// sent/received bubble styles, file attachment previews, transfer cards,
/// timestamps, and delivery indicators.
class ChatMessageBubble extends StatelessWidget {
  const ChatMessageBubble({
    super.key,
    required this.message,
    this.transferCard,
    this.onRetry,
  });

  final ChatMessage message;
  final Widget? transferCard;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final isSent = message.isSent;
    final hasBodyText = message.text != null && message.text!.trim().isNotEmpty;

    final bubbleDecoration = isSent
        ? BoxDecoration(
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(20),
              topRight: Radius.circular(20),
              bottomLeft: Radius.circular(20),
              bottomRight: Radius.circular(6),
            ),
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color(0xFF28255C),
                Color(0xFF1D1B44),
              ],
            ),
            border: Border.all(
              color: ChirpColors.indigoPillBorder.withValues(alpha: 0.72),
              width: 1,
            ),
          )
        : BoxDecoration(
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(20),
              topRight: Radius.circular(20),
              bottomLeft: Radius.circular(6),
              bottomRight: Radius.circular(20),
            ),
            color: ChirpColors.cardElevated,
            border: Border.all(
              color: ChirpColors.cardBorder,
              width: 1,
            ),
          );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (message.dateSeparatorLabel != null)
          _DateSeparatorPill(label: message.dateSeparatorLabel!),
        Align(
          alignment: isSent ? Alignment.centerRight : Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              margin: EdgeInsets.fromLTRB(
                isSent ? 48 : 0,
                4,
                isSent ? 0 : 48,
                6,
              ),
              padding: const EdgeInsets.fromLTRB(13, 11, 13, 9),
              decoration: bubbleDecoration,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (message.attachment != null) ...[
                    FileAttachmentCard(
                      attachment: message.attachment!,
                      isSent: isSent,
                    ),
                    if (hasBodyText || transferCard != null)
                      const SizedBox(height: 9),
                  ],
                  if (transferCard != null) ...[
                    transferCard!,
                    if (hasBodyText) const SizedBox(height: 9),
                  ],
                  if (hasBodyText)
                    Align(
                      alignment: Alignment.centerLeft,
                      widthFactor: 1.0,
                      child: Text(
                        message.text!,
                        style: const TextStyle(
                          color: ChirpColors.textPrimary,
                          fontSize: 13.8,
                          height: 1.38,
                        ),
                      ),
                    ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (message.isEncrypted) ...[
                        Icon(
                          Icons.lock_outline_rounded,
                          size: 10.5,
                          color: isSent
                              ? Colors.white.withValues(alpha: 0.65)
                              : ChirpColors.headerMint,
                        ),
                        const SizedBox(width: 4),
                      ],
                      Text(
                        message.timestampLabel,
                        style: TextStyle(
                          color: isSent
                              ? Colors.white.withValues(alpha: 0.65)
                              : ChirpColors.textMuted,
                          fontSize: 10.8,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      if (isSent) ...[
                        const SizedBox(width: 5),
                        _DeliveryIndicator(state: message.deliveryState),
                      ],
                    ],
                  ),
                  if (message.isSent &&
                      message.deliveryState == MessageDeliveryState.failed) ...[
                    const SizedBox(height: 4),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            message.failureReason ?? 'Transmission failed',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Color(0xFFF3B7BC),
                              fontSize: 10.8,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        if (onRetry != null && !message.hasFilePayload) ...[
                          const SizedBox(width: 8),
                          InkWell(
                            key: ValueKey('retry_message_${message.id}'),
                            onTap: onRetry,
                            child: const Text(
                              'Retry',
                              style: TextStyle(
                                color: ChirpColors.headerMint,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _DateSeparatorPill extends StatelessWidget {
  const _DateSeparatorPill({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: ChirpColors.cardSurface,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: ChirpColors.cardBorder),
          ),
          child: Text(
            label,
            style: const TextStyle(
              color: ChirpColors.textSecondary,
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.2,
            ),
          ),
        ),
      ),
    );
  }
}

class _DeliveryIndicator extends StatelessWidget {
  const _DeliveryIndicator({required this.state});

  final MessageDeliveryState state;

  @override
  Widget build(BuildContext context) {
    return switch (state) {
      MessageDeliveryState.sending => Icon(
          Icons.schedule_rounded,
          size: 13,
          color: Colors.white.withValues(alpha: 0.6),
        ),
      MessageDeliveryState.sent => Icon(
          Icons.done_rounded,
          size: 14,
          color: Colors.white.withValues(alpha: 0.72),
        ),
      MessageDeliveryState.delivered => Icon(
          Icons.done_all_rounded,
          size: 14,
          color: Colors.white.withValues(alpha: 0.72),
        ),
      MessageDeliveryState.verified => const Icon(
          Icons.done_all_rounded,
          size: 14,
          color: Color(0xFF7FD0C4),
        ),
      MessageDeliveryState.failed => const Icon(
          Icons.error_outline_rounded,
          size: 14,
          color: Color(0xFFE06C75),
        ),
    };
  }
}
