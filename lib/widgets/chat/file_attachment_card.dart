import 'dart:io' show File;

import 'package:material_ui/material_ui.dart';

import '../../models/chat_models.dart';
import '../../theme/chirpdrop_theme.dart';

/// Reusable file preview card supporting images, videos, PDFs, ZIP archives,
/// and generic documents inside ChirpDrop chat bubbles.
class FileAttachmentCard extends StatelessWidget {
  const FileAttachmentCard({
    super.key,
    required this.attachment,
    required this.isSent,
  });

  final ChatAttachment attachment;
  final bool isSent;

  @override
  Widget build(BuildContext context) {
    return switch (attachment.fileType) {
      ChatFileType.image => _MediaPreviewCard(
          attachment: attachment,
          isSent: isSent,
          isVideo: false,
        ),
      ChatFileType.video => _MediaPreviewCard(
          attachment: attachment,
          isSent: isSent,
          isVideo: true,
        ),
      ChatFileType.pdf ||
      ChatFileType.zip ||
      ChatFileType.document =>
        _DocumentPreviewCard(
          attachment: attachment,
          isSent: isSent,
        ),
    };
  }
}

class _MediaPreviewCard extends StatelessWidget {
  const _MediaPreviewCard({
    required this.attachment,
    required this.isSent,
    required this.isVideo,
  });

  final ChatAttachment attachment;
  final bool isSent;
  final bool isVideo;

  bool get _isGif => attachment.fileName.toLowerCase().endsWith('.gif');

  bool _hasRenderableImage() {
    if (isVideo) return false;
    if (attachment.previewBytes != null &&
        attachment.previewBytes!.isNotEmpty) {
      return true;
    }
    final path = attachment.localFilePath;
    if (path == null || path.isEmpty) return false;
    final f = File(path);
    return f.existsSync() && f.lengthSync() > 0;
  }

  Widget _buildImageContent() {
    final cacheW = _isGif ? null : 720;
    if (attachment.previewBytes != null &&
        attachment.previewBytes!.isNotEmpty) {
      return Image.memory(
        attachment.previewBytes!,
        width: double.infinity,
        height: 180,
        cacheWidth: cacheW,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.medium,
        errorBuilder: (context, error, stackTrace) =>
            _buildFallbackBanner(corruptPreview: true),
      );
    }
    return Image.file(
      File(attachment.localFilePath!),
      width: double.infinity,
      height: 180,
      cacheWidth: cacheW,
      fit: BoxFit.cover,
      filterQuality: FilterQuality.medium,
      errorBuilder: (context, error, stackTrace) =>
          _buildFallbackBanner(corruptPreview: true),
    );
  }

  Widget _buildFallbackBanner({bool corruptPreview = false}) {
    final bannerColors = isVideo
        ? const [Color(0xFF231F4E), Color(0xFF121426)]
        : const [Color(0xFF28464B), Color(0xFF192234)];
    return Container(
      height: 110,
      width: double.infinity,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: bannerColors,
        ),
      ),
      child: Stack(
        children: [
          Positioned(
            right: -18,
            bottom: -24,
            child: Icon(
              isVideo
                  ? Icons.movie_creation_outlined
                  : (corruptPreview
                        ? Icons.broken_image_outlined
                        : Icons.landscape_rounded),
              size: 96,
              color: Colors.white.withValues(alpha: 0.08),
            ),
          ),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.black.withValues(alpha: 0.42),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Icon(
                    isVideo
                        ? Icons.play_arrow_rounded
                        : (corruptPreview
                              ? Icons.broken_image_outlined
                              : Icons.photo_rounded),
                    color: Colors.white,
                    size: isVideo ? 26 : 21,
                  ),
                ),
                if (corruptPreview) ...[
                  const SizedBox(height: 6),
                  const Text(
                    'Preview unavailable',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _openImageViewer(BuildContext context) {
    final viewerCacheW = _isGif ? null : 1600;
    showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final imageWidget = attachment.previewBytes != null &&
                attachment.previewBytes!.isNotEmpty
            ? Image.memory(
                attachment.previewBytes!,
                cacheWidth: viewerCacheW,
                fit: BoxFit.contain,
                errorBuilder: (c, e, s) =>
                    _buildFallbackBanner(corruptPreview: true),
              )
            : Image.file(
                File(attachment.localFilePath!),
                cacheWidth: viewerCacheW,
                fit: BoxFit.contain,
                errorBuilder: (c, e, s) =>
                    _buildFallbackBanner(corruptPreview: true),
              );
        return Dialog(
          backgroundColor: ChirpColors.cardSurface,
          insetPadding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${attachment.fileName} (${attachment.fileSizeLabel})',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: ChirpColors.textPrimary,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(dialogContext).pop(),
                      icon: const Icon(
                        Icons.close_rounded,
                        color: ChirpColors.textSecondary,
                        size: 20,
                      ),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 520),
                  child: InteractiveViewer(child: imageWidget),
                ),
              ),
              const SizedBox(height: 12),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final surface = isSent
        ? const Color(0xFF161534)
        : ChirpColors.cardSurface;
    final hasImage = _hasRenderableImage();

    return Container(
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.12),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Stack(
            children: [
              if (hasImage)
                GestureDetector(
                  onTap: () => _openImageViewer(context),
                  child: Container(
                    color: Colors.black.withValues(alpha: 0.25),
                    child: _buildImageContent(),
                  ),
                )
              else
                _buildFallbackBanner(),
              if (attachment.metaLabel != null)
                Positioned(
                  left: 10,
                  bottom: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.58),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      attachment.metaLabel!,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 10),
            child: Row(
              children: [
                Icon(
                  isVideo
                      ? Icons.videocam_rounded
                      : Icons.image_outlined,
                  size: 16,
                  color: isVideo
                      ? ChirpColors.headerPeriwinkle
                      : ChirpColors.headerMint,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    attachment.fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: ChirpColors.textPrimary,
                      fontSize: 12.8,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  attachment.fileSizeLabel,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DocumentPreviewCard extends StatelessWidget {
  const _DocumentPreviewCard({
    required this.attachment,
    required this.isSent,
  });

  final ChatAttachment attachment;
  final bool isSent;

  @override
  Widget build(BuildContext context) {
    final style = _DocVisualStyle.from(attachment.fileType);
    final surface = isSent
        ? const Color(0xFF171636)
        : ChirpColors.cardSurface;

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.12),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 44,
            decoration: BoxDecoration(
              color: style.accent.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: style.accent.withValues(alpha: 0.42),
              ),
            ),
            child: Icon(
              style.icon,
              size: 20,
              color: style.accent,
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  attachment.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  attachment.metaLabel != null
                      ? '${attachment.fileSizeLabel} • ${attachment.metaLabel}'
                      : '${attachment.fileSizeLabel} • ${style.badgeLabel}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ChirpColors.textSecondary,
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
            decoration: BoxDecoration(
              color: style.accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(7),
            ),
            child: Text(
              style.badgeLabel,
              style: TextStyle(
                color: style.accent,
                fontSize: 10,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DocVisualStyle {
  const _DocVisualStyle({
    required this.icon,
    required this.accent,
    required this.badgeLabel,
  });

  final IconData icon;
  final Color accent;
  final String badgeLabel;

  static _DocVisualStyle from(ChatFileType type) {
    return switch (type) {
      ChatFileType.pdf => const _DocVisualStyle(
          icon: Icons.picture_as_pdf_rounded,
          accent: Color(0xFFEF6C75),
          badgeLabel: 'PDF',
        ),
      ChatFileType.zip => const _DocVisualStyle(
          icon: Icons.folder_zip_rounded,
          accent: Color(0xFFF3B452),
          badgeLabel: 'ZIP',
        ),
      ChatFileType.document => const _DocVisualStyle(
          icon: Icons.description_rounded,
          accent: Color(0xFF9E96F5),
          badgeLabel: 'DOC',
        ),
      ChatFileType.image => const _DocVisualStyle(
          icon: Icons.image_rounded,
          accent: ChirpColors.headerMint,
          badgeLabel: 'IMG',
        ),
      ChatFileType.video => const _DocVisualStyle(
          icon: Icons.videocam_rounded,
          accent: ChirpColors.headerPeriwinkle,
          badgeLabel: 'VID',
        ),
    };
  }
}
