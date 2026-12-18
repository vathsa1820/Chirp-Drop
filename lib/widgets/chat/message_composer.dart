import 'package:material_ui/material_ui.dart';

import '../../models/chat_models.dart';
import '../../theme/chirpdrop_theme.dart';

/// Real bottom message composer supporting ChirpText acoustic messages and real
/// file/photo attachments over the OFDM modem (zero simulated file chips).
class MessageComposer extends StatelessWidget {
  const MessageComposer({
    super.key,
    required this.controller,
    required this.canSend,
    required this.showAttachmentTray,
    required this.connectionState,
    required this.onToggleAttachmentTray,
    required this.onSendText,
    this.onPickRealFile,
    this.onPickGalleryImage,
    this.onPickDocumentFile,
    this.onShareContactCard,
    this.pendingAttachmentPreview,
    this.isSendingRealFile = false,
    this.isSendingAcousticText = false,
  });

  final TextEditingController controller;
  final bool canSend;
  final bool showAttachmentTray;
  final PeerConnectionState connectionState;
  final VoidCallback onToggleAttachmentTray;
  final VoidCallback onSendText;
  final VoidCallback? onPickRealFile;
  final VoidCallback? onPickGalleryImage;
  final VoidCallback? onPickDocumentFile;
  final VoidCallback? onShareContactCard;
  final Widget? pendingAttachmentPreview;
  final bool isSendingRealFile;
  final bool isSendingAcousticText;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).padding.bottom;

    return Container(
      padding: EdgeInsets.fromLTRB(
        14,
        6,
        14,
        bottomInset > 0 ? bottomInset + 6 : 12,
      ),
      decoration: const BoxDecoration(
        color: ChirpColors.canvas,
        border: Border(
          top: BorderSide(color: ChirpColors.cardBorder, width: 0.7),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ?pendingAttachmentPreview,
          if (showAttachmentTray)
            _RealAttachmentShelf(
              onPickRealFile: onPickRealFile,
              onPickGalleryImage: onPickGalleryImage,
              onPickDocumentFile: onPickDocumentFile,
              onShareContactCard: onShareContactCard,
              isSendingRealFile: isSendingRealFile,
              isSendingAcousticText: isSendingAcousticText,
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              _ComposerIconButton(
                icon:
                    showAttachmentTray
                        ? Icons.close_rounded
                        : Icons.attach_file_rounded,
                isActive: showAttachmentTray,
                onTap: onToggleAttachmentTray,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Container(
                  constraints: const BoxConstraints(
                    minHeight: 44,
                    maxHeight: 112,
                  ),
                  decoration: BoxDecoration(
                    color: ChirpColors.cardSurface,
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(color: ChirpColors.cardBorder),
                  ),
                  child: TextField(
                    controller: controller,
                    minLines: 1,
                    maxLines: 4,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => onSendText(),
                    style: const TextStyle(
                      color: ChirpColors.textPrimary,
                      fontSize: 14,
                      height: 1.35,
                    ),
                    decoration: const InputDecoration(
                      hintText: 'Message via ChirpText or attach a file...',
                      hintStyle: TextStyle(
                        color: ChirpColors.textMuted,
                        fontSize: 13.5,
                      ),
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 15,
                        vertical: 11,
                      ),
                      isDense: true,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color:
                      (canSend && !isSendingAcousticText)
                          ? ChirpColors.pillLight
                          : ChirpColors.cardElevated,
                  border: Border.all(
                    color:
                        (canSend && !isSendingAcousticText)
                            ? ChirpColors.pillLight
                            : ChirpColors.cardBorder,
                  ),
                ),
                child: IconButton(
                  tooltip: 'Send ChirpText',
                  onPressed:
                      (canSend && !isSendingAcousticText) ? onSendText : null,
                  padding: EdgeInsets.zero,
                  icon:
                      isSendingAcousticText
                          ? const SizedBox(
                            width: 17,
                            height: 17,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: ChirpColors.pillDarkText,
                            ),
                          )
                          : Icon(
                            Icons.arrow_upward_rounded,
                            size: 20,
                            color:
                                canSend
                                    ? ChirpColors.pillDarkText
                                    : ChirpColors.textMuted,
                          ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ComposerIconButton extends StatelessWidget {
  const _ComposerIconButton({
    required this.icon,
    required this.isActive,
    required this.onTap,
  });

  final IconData icon;
  final bool isActive;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color:
                isActive ? ChirpColors.cardElevated : ChirpColors.cardSurface,
            shape: BoxShape.circle,
            border: Border.all(
              color:
                  isActive
                      ? ChirpColors.violetAccent.withValues(alpha: 0.7)
                      : ChirpColors.cardBorder,
            ),
          ),
          child: Icon(
            icon,
            size: 20,
            color:
                isActive
                    ? ChirpColors.textPrimary
                    : ChirpColors.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _RealAttachmentShelf extends StatelessWidget {
  const _RealAttachmentShelf({
    this.onPickRealFile,
    this.onPickGalleryImage,
    this.onPickDocumentFile,
    this.onShareContactCard,
    this.isSendingRealFile = false,
    this.isSendingAcousticText = false,
  });

  final VoidCallback? onPickRealFile;
  final VoidCallback? onPickGalleryImage;
  final VoidCallback? onPickDocumentFile;
  final VoidCallback? onShareContactCard;
  final bool isSendingRealFile;
  final bool isSendingAcousticText;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          if (onPickGalleryImage != null) ...[
            _AttachChip(
              key: const ValueKey('attach_gallery_chip'),
              icon: Icons.photo_library_rounded,
              label: isSendingRealFile ? 'Sending...' : 'Photos',
              accent: const Color(0xFF7FD0C4),
              onTap: isSendingRealFile ? null : onPickGalleryImage,
            ),
            const SizedBox(width: 8),
          ],
          if (onPickDocumentFile != null) ...[
            _AttachChip(
              key: const ValueKey('attach_document_chip'),
              icon: Icons.folder_open_rounded,
              label: isSendingRealFile ? 'Sending...' : 'Files',
              accent: const Color(0xFFA9B2FF),
              onTap: isSendingRealFile ? null : onPickDocumentFile,
            ),
            const SizedBox(width: 8),
          ],
          _AttachChip(
            icon: Icons.graphic_eq_rounded,
            label: isSendingRealFile ? 'Sending...' : 'Send File',
            accent: const Color(0xFF6DD49E),
            onTap: isSendingRealFile ? null : onPickRealFile,
          ),
          if (onShareContactCard != null) ...[
            const SizedBox(width: 8),
            _AttachChip(
              key: const ValueKey('attach_share_contact_chip'),
              icon: Icons.contact_page_rounded,
              label: isSendingAcousticText ? 'Sharing...' : 'Share Contact',
              accent: ChirpColors.headerMint,
              onTap:
                  (isSendingAcousticText || isSendingRealFile)
                      ? null
                      : onShareContactCard,
            ),
          ],
        ],
      ),
    );
  }
}

class _AttachChip extends StatelessWidget {
  const _AttachChip({
    super.key,
    required this.icon,
    required this.label,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: ChirpColors.cardSurface,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: ChirpColors.cardBorder),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: accent),
            const SizedBox(width: 6),
            Text(
              label,
              style: const TextStyle(
                color: ChirpColors.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
