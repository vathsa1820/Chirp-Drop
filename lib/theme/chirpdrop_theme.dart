import 'package:material_ui/material_ui.dart';

/// Visual tokens derived from the ChirpDrop 2.0 UI references:
/// - Deep OLED dark canvas and subtle charcoal grid styling
/// - Mint-to-periwinkle-to-mauve hero gradient header
/// - Indigo-violet glass glow highlights for active transfer previews
abstract final class ChirpColors {
  static const Color canvas = Color(0xFF050508);
  static const Color canvasGrid = Color(0xFF12131B);
  static const Color railBackground = Color(0xFF0A0B10);
  static const Color cardSurface = Color(0xFF101119);
  static const Color cardElevated = Color(0xFF161722);
  static const Color cardBorder = Color(0xFF242636);
  static const Color divider = Color(0xFF181A24);

  // Image 3 header gradient palette (mint -> cool slate -> periwinkle -> mauve)
  static const Color headerMint = Color(0xFF6B9C9D);
  static const Color headerSlate = Color(0xFF7B85A1);
  static const Color headerPeriwinkle = Color(0xFF938DB6);
  static const Color headerMauve = Color(0xFF837899);

  // Image 1 indigo/violet glowing transfer card palette
  static const Color indigoCardBase = Color(0xFF0E0E18);
  static const Color indigoGlowCore = Color(0xFF2B256B);
  static const Color indigoPillFill = Color(0xFF22204D);
  static const Color indigoPillBorder = Color(0xFF4B44AA);
  static const Color violetAccent = Color(0xFF9E5CF6);
  static const Color progressTrack = Color(0xFF3E3B68);

  // Text & status indicators
  static const Color textPrimary = Color(0xFFF6F7FB);
  static const Color textSecondary = Color(0xFF8D909E);
  static const Color textMuted = Color(0xFF6F7280);
  static const Color onlineGreen = Color(0xFF24D164);

  // Reference bottom dock & contrast pill (Image 5)
  static const Color dockSurface = Color(0xFF13141D);
  static const Color pillLight = Color(0xFFF4F5F8);
  static const Color pillDarkText = Color(0xFF0A0B10);

  static const LinearGradient heroHeaderGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [
      headerMint,
      headerSlate,
      headerPeriwinkle,
      headerMauve,
    ],
    stops: [0.0, 0.34, 0.68, 1.0],
  );
}

/// Application ThemeData aligned with the dark OLED reference screens.
abstract final class ChirpDropTheme {
  static ThemeData get dark {
    final base = ThemeData.dark(useMaterial3: true);
    return base.copyWith(
      scaffoldBackgroundColor: ChirpColors.canvas,
      colorScheme: const ColorScheme.dark(
        surface: ChirpColors.cardSurface,
        primary: ChirpColors.headerPeriwinkle,
        secondary: ChirpColors.headerMint,
        onSurface: ChirpColors.textPrimary,
      ),
      textTheme: base.textTheme.apply(
        bodyColor: ChirpColors.textPrimary,
        displayColor: ChirpColors.textPrimary,
      ),
      dividerColor: ChirpColors.divider,
      splashFactory: InkRipple.splashFactory,
    );
  }
}
