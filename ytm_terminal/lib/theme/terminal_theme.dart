import 'package:flutter/material.dart';

/// Refined modern AMOLED (`#000000`) design system.
/// Pure black OLED canvas for zero battery waste, layered with subtle obsidian
/// surfaces, crisp hairline borders, high-contrast sans-serif typography, and
/// selective monospace for tabular durations, counters, and status badges.
class TerminalTheme {
  // Core AMOLED palette
  static const Color bg = Color(0xFF000000);
  static const Color surface = Color(0xFF0B0E11);
  static const Color surfaceElevated = Color(0xFF12161B);
  static const Color surfaceMuted = Color(0xFF161B22);
  static const Color border = Color(0xFF1F262E);

  // Brand & semantic colors
  static const Color accent = Color(0xFF00FF66);
  static const Color accentDim = Color(0x2400FF66); // #00FF66 @ 14%
  static const Color accentSoft = Color(0xFF0A2416);
  static const Color textPrimary = Color(0xFFF3F6FA);
  static const Color textSecondary = Color(0xFF9BA7B4);
  static const Color textMuted = Color(0xFF6E7A87);
  static const Color warning = Color(0xFFFFB800);
  static const Color danger = Color(0xFFFF5C5C);
  static const Color info = Color(0xFF38BDF8);

  // Typography
  static const String monoFont = 'monospace';

  static const TextStyle monoBadge = TextStyle(
    fontFamily: monoFont,
    fontSize: 11,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.4,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle monoTime = TextStyle(
    fontFamily: monoFont,
    fontSize: 11.5,
    fontWeight: FontWeight.w500,
    color: textSecondary,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  // Spacing scale (4px rhythm)
  static const double spaceXs = 4;
  static const double spaceSm = 8;
  static const double spaceMd = 12;
  static const double spaceLg = 16;
  static const double spaceXl = 24;

  // Shape radii
  static const double radiusSm = 8;
  static const double radiusMd = 12;
  static const double radiusLg = 16;
  static const double radiusPill = 999;

  static ThemeData build() {
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      scaffoldBackgroundColor: bg,
      canvasColor: bg,
      cardColor: surface,
      dividerColor: border,
      splashFactory: InkRipple.splashFactory,
      highlightColor: accent.withValues(alpha: 0.06),
      splashColor: accent.withValues(alpha: 0.10),
      colorScheme: const ColorScheme.dark(
        surface: bg,
        primary: accent,
        secondary: info,
        error: danger,
        onSurface: textPrimary,
        onPrimary: bg,
        outline: border,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusLg),
          side: const BorderSide(color: border),
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          side: BorderSide(color: border),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: surfaceElevated,
        contentTextStyle: const TextStyle(
          color: textPrimary,
          fontSize: 13,
          fontWeight: FontWeight.w500,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusMd),
          side: const BorderSide(color: border),
        ),
        behavior: SnackBarBehavior.floating,
      ),
      textTheme: const TextTheme(
        titleLarge: TextStyle(
          color: textPrimary,
          fontSize: 20,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.3,
          height: 1.25,
        ),
        titleMedium: TextStyle(
          color: textPrimary,
          fontSize: 16,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.15,
          height: 1.3,
        ),
        bodyLarge: TextStyle(
          color: textPrimary,
          fontSize: 15,
          fontWeight: FontWeight.w500,
          height: 1.35,
        ),
        bodyMedium: TextStyle(
          color: textPrimary,
          fontSize: 14,
          height: 1.35,
        ),
        bodySmall: TextStyle(
          color: textSecondary,
          fontSize: 12.5,
          height: 1.3,
        ),
        labelSmall: TextStyle(
          fontFamily: monoFont,
          color: textMuted,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}
