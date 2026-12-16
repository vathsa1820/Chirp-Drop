import 'package:material_ui/material_ui.dart';

import '../theme/chirpdrop_theme.dart';

/// Shared dark architectural grid painter reused across the desktop overview
/// workspace and the chat timeline backdrop.
class SubtleDarkGridPainter extends CustomPainter {
  const SubtleDarkGridPainter({this.opacity = 1.0});

  final double opacity;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = ChirpColors.canvasGrid.withValues(alpha: opacity)
      ..strokeWidth = 1;
    const step = 36.0;
    for (double x = 0; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant SubtleDarkGridPainter oldDelegate) =>
      oldDelegate.opacity != opacity;
}
