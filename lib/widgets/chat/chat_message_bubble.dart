import 'package:material_ui/material_ui.dart';

import '../../models/chat_models.dart';
import '../../services/chat/reaction_codec.dart';
import '../../services/profile/contact_exchange_codec.dart';
import '../../theme/chirpdrop_theme.dart';
import 'contact_card_preview.dart';
import 'file_attachment_card.dart';

/// Chat timeline message item rendering optional date separators, distinct
/// sent/received bubble styles, file attachment previews, transfer cards,
/// contact cards, emoji reactions, timestamps, and delivery indicators.
class ChatMessageBubble extends StatefulWidget {
  const ChatMessageBubble({
    super.key,
    required this.message,
    this.transferCard,
    this.onRetry,
    this.savedContact,
    this.onSaveContact,
    this.onSelectReaction,
  });

  final ChatMessage message;
  final Widget? transferCard;
  final VoidCallback? onRetry;
  final SavedContactRecord? savedContact;
  final VoidCallback? onSaveContact;
  final ValueChanged<String>? onSelectReaction;

  @override
  State<ChatMessageBubble> createState() => _ChatMessageBubbleState();
}

class _ChatMessageBubbleState extends State<ChatMessageBubble> {
  bool _showPicker = false;

  @override
  void didUpdateWidget(covariant ChatMessageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onSelectReaction == null && _showPicker) {
      _showPicker = false;
    }
  }

  void _togglePicker() {
    if (widget.onSelectReaction == null) return;
    setState(() => _showPicker = !_showPicker);
  }

  void _handlePickEmoji(String emoji) {
    setState(() => _showPicker = false);
    widget.onSelectReaction?.call(emoji);
  }

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    final isSent = message.isSent;
    final hasBodyText = message.text != null && message.text!.trim().isNotEmpty;
    final canReact = widget.onSelectReaction != null;
    final groupedReactions = message.groupedReactions;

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

    final reactTrigger =
        canReact
            ? Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: InkWell(
                key: ValueKey('react_button_${message.id}'),
                onTap: _togglePicker,
                borderRadius: BorderRadius.circular(999),
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Icon(
                    Icons.add_reaction_outlined,
                    size: 16,
                    color:
                        _showPicker
                            ? ChirpColors.headerMint
                            : ChirpColors.textMuted,
                  ),
                ),
              ),
            )
            : null;

    final bubbleCard = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 380),
      child: GestureDetector(
        onLongPress: canReact ? _togglePicker : null,
        child: Container(
          padding: const EdgeInsets.fromLTRB(13, 11, 13, 9),
          decoration: bubbleDecoration,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (message.contactCard != null) ...[
                ContactCardPreview(
                  card: message.contactCard!,
                  isSent: isSent,
                  savedContact: widget.savedContact,
                  onSaveContact: widget.onSaveContact,
                ),
                if (message.attachment != null ||
                    hasBodyText ||
                    widget.transferCard != null)
                  const SizedBox(height: 9),
              ],
              if (message.attachment != null) ...[
                FileAttachmentCard(
                  attachment: message.attachment!,
                  isSent: isSent,
                ),
                if (hasBodyText || widget.transferCard != null)
                  const SizedBox(height: 9),
              ],
              if (widget.transferCard != null) ...[
                widget.transferCard!,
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
                    if (widget.onRetry != null && !message.hasFilePayload) ...[
                      const SizedBox(width: 8),
                      InkWell(
                        key: ValueKey('retry_message_${message.id}'),
                        onTap: widget.onRetry,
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
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (message.dateSeparatorLabel != null)
          _DateSeparatorPill(label: message.dateSeparatorLabel!),
        if (_showPicker && canReact)
          Align(
            alignment: isSent ? Alignment.centerRight : Alignment.centerLeft,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                isSent ? 48 : 0,
                2,
                isSent ? 0 : 48,
                4,
              ),
              child: _ReactionPickerBar(
                messageId: message.id,
                activeLocalEmoji: message.localReaction,
                onPick: _handlePickEmoji,
              ),
            ),
          ),
        Align(
          alignment: isSent ? Alignment.centerRight : Alignment.centerLeft,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              isSent ? 32 : 0,
              4,
              isSent ? 0 : 32,
              groupedReactions.isEmpty ? 6 : 2,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (isSent && reactTrigger != null) ...[
                  reactTrigger,
                  const SizedBox(width: 4),
                ],
                Flexible(child: bubbleCard),
                if (!isSent && reactTrigger != null) ...[
                  const SizedBox(width: 4),
                  reactTrigger,
                ],
              ],
            ),
          ),
        ),
        if (groupedReactions.isNotEmpty)
          Align(
            alignment: isSent ? Alignment.centerRight : Alignment.centerLeft,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                isSent ? 48 : 0,
                2,
                isSent ? 0 : 48,
                6,
              ),
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final group in groupedReactions)
                    _ReactionSummaryChip(
                      messageId: message.id,
                      emoji: group.emoji,
                      count: group.count,
                      isLocal: group.isLocal,
                      onTap:
                          canReact
                              ? () => widget.onSelectReaction!(group.emoji)
                              : null,
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _ReactionPickerBar extends StatelessWidget {
  const _ReactionPickerBar({
    required this.messageId,
    required this.activeLocalEmoji,
    required this.onPick,
  });

  final String messageId;
  final String? activeLocalEmoji;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: ValueKey('reaction_picker_$messageId'),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: ChirpColors.cardSurface,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: ChirpColors.cardBorder),
      ),
      child: Wrap(
        spacing: 2,
        runSpacing: 2,
        children: [
          for (final emoji in MessageReactionCodec.supportedEmojis)
            InkWell(
              key: ValueKey('reaction_picker_${messageId}_$emoji'),
              onTap: () => onPick(emoji),
              borderRadius: BorderRadius.circular(999),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                decoration: BoxDecoration(
                  color:
                      activeLocalEmoji == emoji
                          ? ChirpColors.headerMint.withValues(alpha: 0.2)
                          : Colors.transparent,
                  borderRadius: BorderRadius.circular(999),
                  border:
                      activeLocalEmoji == emoji
                          ? Border.all(color: ChirpColors.headerMint)
                          : null,
                ),
                child: Text(
                  emoji,
                  style: const TextStyle(fontSize: 16),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ReactionSummaryChip extends StatelessWidget {
  const _ReactionSummaryChip({
    required this.messageId,
    required this.emoji,
    required this.count,
    required this.isLocal,
    this.onTap,
  });

  final String messageId;
  final String emoji;
  final int count;
  final bool isLocal;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final label = count > 1 ? '$emoji $count' : emoji;
    return Semantics(
      button: onTap != null,
      selected: isLocal,
      child: InkWell(
        key: ValueKey('reaction_chip_${messageId}_$emoji'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color:
                isLocal
                    ? ChirpColors.headerMint.withValues(alpha: 0.2)
                    : ChirpColors.cardSurface,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: isLocal ? ChirpColors.headerMint : ChirpColors.cardBorder,
              width: isLocal ? 1.4 : 1.0,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color:
                  isLocal ? ChirpColors.headerMint : ChirpColors.textSecondary,
              fontSize: 12,
              fontWeight: isLocal ? FontWeight.w700 : FontWeight.w600,
            ),
          ),
        ),
      ),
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
