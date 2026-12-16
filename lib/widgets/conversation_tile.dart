import 'package:material_ui/material_ui.dart';

import '../models/home_models.dart';
import '../theme/chirpdrop_theme.dart';
import 'peer_avatar.dart';

/// Recent conversation row matching the spacing, typography, green online dot,
/// and inline preview indicators from Image 3.
class ConversationTile extends StatelessWidget {
  const ConversationTile({
    super.key,
    required this.conversation,
    required this.isSelected,
    required this.onTap,
    this.onDelete,
  });

  final ConversationPreview conversation;
  final bool isSelected;
  final VoidCallback onTap;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
      child: Material(
        color: isSelected ? ChirpColors.cardElevated : Colors.transparent,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          hoverColor: ChirpColors.cardSurface.withValues(alpha: 0.75),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: isSelected
                    ? ChirpColors.headerPeriwinkle.withValues(alpha: 0.4)
                    : Colors.transparent,
              ),
            ),
            child: Row(
              children: [
                PeerAvatar(
                  initials: conversation.initials,
                  gradientColors: conversation.avatarGradient,
                  size: 50,
                  showOnlineDot: conversation.isOnline,
                  dotCutoutColor:
                      isSelected ? ChirpColors.cardElevated : ChirpColors.canvas,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              conversation.contactName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: ChirpColors.textPrimary,
                                fontSize: 15.5,
                                fontWeight: FontWeight.w600,
                                letterSpacing: -0.2,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            conversation.timestampLabel,
                            style: TextStyle(
                              color: conversation.unreadCount > 0
                                  ? ChirpColors.textSecondary
                                  : ChirpColors.textMuted,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          if (conversation.attachmentType ==
                                  PreviewAttachmentType.document &&
                              !conversation.trailingAttachmentBadge) ...[
                            const _AttachmentMicroBadge(
                              icon: Icons.description_rounded,
                            ),
                            const SizedBox(width: 6),
                          ],
                          Expanded(
                            child: conversation.attachmentType ==
                                    PreviewAttachmentType.transferring
                                ? _ActiveTransferSubtitle(
                                    fileName: conversation.transferFileName ??
                                        'Transferring file',
                                    progress: conversation.transferProgress,
                                  )
                                : Text(
                                    conversation.messagePreview,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: ChirpColors.textSecondary,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w400,
                                    ),
                                  ),
                          ),
                          if (conversation.trailingAttachmentBadge) ...[
                            const SizedBox(width: 6),
                            const _AttachmentMicroBadge(
                              icon: Icons.image_rounded,
                            ),
                          ],
                          if (conversation.unreadCount > 0) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: ChirpColors.indigoPillFill,
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: ChirpColors.indigoPillBorder,
                                  width: 0.9,
                                ),
                              ),
                              child: Text(
                                '${conversation.unreadCount}',
                                style: const TextStyle(
                                  color: ChirpColors.textPrimary,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                          if (onDelete != null) ...[
                            const SizedBox(width: 2),
                            PopupMenuButton<String>(
                              key: ValueKey('conversation_menu_${conversation.id}'),
                              tooltip: 'Conversation options',
                              color: ChirpColors.cardElevated,
                              padding: EdgeInsets.zero,
                              iconSize: 17,
                              icon: const Icon(
                                Icons.more_vert_rounded,
                                size: 17,
                                color: ChirpColors.textMuted,
                              ),
                              onSelected: (value) {
                                if (value == 'delete') {
                                  onDelete!();
                                }
                              },
                              itemBuilder: (context) => [
                                PopupMenuItem<String>(
                                  key: ValueKey('delete_conversation_${conversation.id}'),
                                  value: 'delete',
                                  child: const Text(
                                    'Delete Conversation',
                                    style: TextStyle(color: Color(0xFFF3B7BC)),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ],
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

class _AttachmentMicroBadge extends StatelessWidget {
  const _AttachmentMicroBadge({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 15,
      height: 15,
      decoration: BoxDecoration(
        color: ChirpColors.textMuted.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(3.5),
      ),
      child: Icon(
        icon,
        size: 10,
        color: ChirpColors.textPrimary.withValues(alpha: 0.85),
      ),
    );
  }
}

class _ActiveTransferSubtitle extends StatelessWidget {
  const _ActiveTransferSubtitle({
    required this.fileName,
    required this.progress,
  });

  final String fileName;
  final double progress;

  @override
  Widget build(BuildContext context) {
    final pct = (progress * 100).round();
    return Row(
      children: [
        const Icon(
          Icons.cloud_upload_outlined,
          size: 14,
          color: ChirpColors.violetAccent,
        ),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            'Sending $fileName • $pct%',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Color(0xFFB7B5E4),
              fontSize: 12.8,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ],
    );
  }
}
