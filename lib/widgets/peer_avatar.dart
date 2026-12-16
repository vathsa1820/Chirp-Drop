import 'dart:io' show File;

import 'package:material_ui/material_ui.dart';

import '../models/home_models.dart';
import '../theme/chirpdrop_theme.dart';

/// Circular contact / device avatar supporting optional local photo images,
/// white ring outlines, green online indicator dots, and dark count badges.
class PeerAvatar extends StatelessWidget {
  const PeerAvatar({
    super.key,
    required this.initials,
    required this.gradientColors,
    this.size = 50,
    this.imagePath,
    this.showOnlineDot = false,
    this.ringColor,
    this.ringWidth = 2.0,
    this.dotCutoutColor = ChirpColors.canvas,
    this.badgeCount = 0,
    this.deviceKind,
    this.borderRadius,
  });

  final String initials;
  final List<Color> gradientColors;
  final double size;
  final String? imagePath;
  final bool showOnlineDot;
  final Color? ringColor;
  final double ringWidth;
  final Color dotCutoutColor;
  final int badgeCount;
  final DeviceKind? deviceKind;
  final double? borderRadius;

  @override
  Widget build(BuildContext context) {
    final fontSize = (size * 0.34).clamp(11.0, 22.0);
    final shape = borderRadius == null ? BoxShape.circle : BoxShape.rectangle;
    final boxRadius =
        borderRadius == null ? null : BorderRadius.circular(borderRadius!);

    final monogramFallback = Stack(
      alignment: Alignment.center,
      children: [
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: shape,
              borderRadius: boxRadius,
              gradient: RadialGradient(
                center: const Alignment(-0.35, -0.45),
                radius: 0.9,
                colors: [
                  Colors.white.withValues(alpha: 0.22),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
        Text(
          initials,
          style: TextStyle(
            color: Colors.white,
            fontSize: fontSize,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.3,
          ),
        ),
      ],
    );

    Widget avatarContent = monogramFallback;
    final trimmedPhoto = imagePath?.trim();
    if (trimmedPhoto != null && trimmedPhoto.isNotEmpty) {
      try {
        final photoFile = File(trimmedPhoto);
        if (photoFile.existsSync()) {
          final img = Image.file(
            photoFile,
            width: size,
            height: size,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => monogramFallback,
          );
          avatarContent =
              borderRadius == null
                  ? ClipOval(child: img)
                  : ClipRRect(
                    borderRadius: BorderRadius.circular(
                      (borderRadius! - (ringColor != null ? ringWidth : 0))
                          .clamp(0.0, 100.0),
                    ),
                    child: img,
                  );
        }
      } catch (_) {
        avatarContent = monogramFallback;
      }
    }

    final innerCircle = Container(
      width: size,
      height: size,
      padding: ringColor != null ? EdgeInsets.all(ringWidth) : EdgeInsets.zero,
      decoration: BoxDecoration(
        shape: shape,
        borderRadius: boxRadius,
        border: ringColor != null
            ? Border.all(color: ringColor!, width: ringWidth)
            : null,
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: shape,
          borderRadius:
              borderRadius == null
                  ? null
                  : BorderRadius.circular(
                    (borderRadius! - (ringColor != null ? ringWidth : 0))
                        .clamp(0.0, 100.0),
                  ),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: gradientColors,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.25),
              blurRadius: 8,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: avatarContent,
      ),
    );

    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          innerCircle,
          if (showOnlineDot)
            Positioned(
              right: ringColor != null ? 1 : -1,
              bottom: ringColor != null ? 1 : -1,
              child: Container(
                width: size * 0.24,
                height: size * 0.24,
                decoration: BoxDecoration(
                  color: ChirpColors.onlineGreen,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: dotCutoutColor,
                    width: 2,
                  ),
                ),
              ),
            ),
          if (badgeCount > 0)
            Positioned(
              right: -2,
              top: -2,
              child: Container(
                constraints: const BoxConstraints(minWidth: 19, minHeight: 19),
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: const Color(0xFF0A0B0F),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.85),
                    width: 1.2,
                  ),
                ),
                alignment: Alignment.center,
                child: Text(
                  badgeCount > 99 ? '99+' : '$badgeCount',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          if (deviceKind != null && !showOnlineDot)
            Positioned(
              right: -1,
              bottom: -1,
              child: Container(
                width: 18,
                height: 18,
                decoration: BoxDecoration(
                  color: ChirpColors.cardElevated,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: dotCutoutColor,
                    width: 1.5,
                  ),
                ),
                child: Icon(
                  _iconForKind(deviceKind!),
                  size: 10,
                  color: ChirpColors.textPrimary,
                ),
              ),
            ),
        ],
      ),
    );
  }

  IconData _iconForKind(DeviceKind kind) {
    return switch (kind) {
      DeviceKind.phone => Icons.smartphone_rounded,
      DeviceKind.laptop => Icons.laptop_mac_rounded,
      DeviceKind.tablet => Icons.tablet_mac_rounded,
      DeviceKind.desktop => Icons.desktop_windows_rounded,
    };
  }
}
