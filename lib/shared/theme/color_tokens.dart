import 'package:conduit_theme/conduit_theme.dart' as core;
import 'package:material_ui/material_ui.dart';

import 'tweakcn_themes.dart';

core.ColorChannels _channels(Color color) =>
    core.ColorChannels(a: color.a, r: color.r, g: color.g, b: color.b);

Color _color(core.ColorChannels channels) => Color.from(
  alpha: channels.a,
  red: channels.r,
  green: channels.g,
  blue: channels.b,
);

/// WCAG contrast ratio between two opaque colors.
double contrastRatio(Color a, Color b) =>
    _channels(a).contrastWith(_channels(b));

/// [color] with its HSL lightness moved away from [surface] until it reaches
/// [minContrast], keeping hue and saturation so status colors stay
/// recognizable. Returns [color] unchanged when it already passes.
Color withMinContrast(Color color, Color surface, double minContrast) {
  final channels = _channels(color);
  final result = core.withMinContrast(
    channels,
    _channels(surface),
    minContrast,
  );
  return identical(result, channels) ? color : _color(result);
}

/// The accent for words at [context], or for those on a tint of it; the theme's
/// primary where the app's tokens are not installed.
Color accentTextOf(BuildContext context, {bool onTint = false}) {
  final theme = Theme.of(context);
  final tokens = theme.extension<AppColorTokens>();
  return (onTint ? tokens?.accentTextOnTint : tokens?.accentText) ??
      theme.colorScheme.primary;
}

/// Immutable set of semantic color tokens exposed through [ThemeExtension].
///
/// The tokens are computed from the palette by `computedColorTokens` in
/// `package:conduit_theme`, which native screens read too, and provide
/// consistent mappings for light and dark modes. Widgets should prefer using
/// these tokens instead of hard-coded color values to ensure theme parity and
/// accessible contrast levels.
@immutable
class AppColorTokens extends ThemeExtension<AppColorTokens> {
  const AppColorTokens({
    required this.brightness,
    required this.neutralTone00,
    required this.neutralTone10,
    required this.neutralTone20,
    required this.neutralTone40,
    required this.neutralTone60,
    required this.neutralTone80,
    required this.neutralOnSurface,
    required this.textSecondaryTone,
    required this.textTertiaryTone,
    required this.brandTone60,
    required this.brandOn60,
    required this.brandOn90,
    required this.accentText,
    required this.accentTextOnTint,
    required this.accentGraphic,
    required this.accentIndigo60,
    required this.accentOnIndigo60,
    required this.accentTeal60,
    required this.statusSuccess60,
    required this.statusOnSuccess60,
    required this.statusWarning60,
    required this.statusOnWarning60,
    required this.statusError60,
    required this.statusOnError60,
    required this.statusInfo60,
    required this.statusOnInfo60,
    required this.overlayWeak,
    required this.overlayMedium,
    required this.overlayStrong,
    required this.scrimMedium,
    required this.scrimStrong,
    required this.codeBackground,
    required this.codeBorder,
    required this.codeText,
    required this.codeAccent,
  });

  final Brightness brightness;

  // Neutral tokens
  final Color neutralTone00;
  final Color neutralTone10;
  final Color neutralTone20;
  final Color neutralTone40;
  final Color neutralTone60;
  final Color neutralTone80;
  final Color neutralOnSurface;

  /// Secondary label tone (subtitles, captions, metadata): the palette's
  /// muted foreground, nudged to at least 4.5:1 on the page so it stays
  /// readable while sitting clearly below [neutralOnSurface].
  final Color textSecondaryTone;

  /// Tertiary label tone (placeholders, hints, de-emphasised glyphs):
  /// lighter than [textSecondaryTone], kept at 3:1 or better on the page.
  final Color textTertiaryTone;

  // Brand tokens
  final Color brandTone60;
  final Color brandOn60;
  final Color brandOn90;

  /// The accent for words, links and icons on any surface; [brandTone60] is a
  /// fill.
  final Color accentText;

  /// The same on a tint of the accent, as in a badge.
  final Color accentTextOnTint;

  /// The accent for spinners, bars, dots and icons that only decorate.
  final Color accentGraphic;

  // Accent tokens
  final Color accentIndigo60;
  final Color accentOnIndigo60;
  final Color accentTeal60;

  // Status tokens
  final Color statusSuccess60;
  final Color statusOnSuccess60;
  final Color statusWarning60;
  final Color statusOnWarning60;
  final Color statusError60;
  final Color statusOnError60;
  final Color statusInfo60;
  final Color statusOnInfo60;

  // Overlay tokens
  final Color overlayWeak;
  final Color overlayMedium;
  final Color overlayStrong;

  // Scrim tokens (for drawer/modal overlays)
  final Color scrimMedium;
  final Color scrimStrong;

  // Markdown/code tokens
  final Color codeBackground;
  final Color codeBorder;
  final Color codeText;
  final Color codeAccent;

  factory AppColorTokens.light({TweakcnThemeDefinition? theme}) {
    return AppColorTokens._fromTheme(
      theme ?? TweakcnThemes.conduit,
      Brightness.light,
    );
  }

  factory AppColorTokens.dark({TweakcnThemeDefinition? theme}) {
    return AppColorTokens._fromTheme(
      theme ?? TweakcnThemes.conduit,
      Brightness.dark,
    );
  }

  factory AppColorTokens._fromTheme(
    TweakcnThemeDefinition theme,
    Brightness brightness,
  ) {
    final tokens = core.computedColorTokens(
      theme.variantFor(brightness).toCore(),
      dark: brightness == Brightness.dark,
    );
    Color token(String name) => _color(tokens[name]!);

    return AppColorTokens(
      brightness: brightness,
      neutralTone00: token('neutralTone00'),
      neutralTone10: token('neutralTone10'),
      neutralTone20: token('neutralTone20'),
      neutralTone40: token('neutralTone40'),
      neutralTone60: token('neutralTone60'),
      neutralTone80: token('neutralTone80'),
      neutralOnSurface: token('neutralOnSurface'),
      textSecondaryTone: token('textSecondaryTone'),
      textTertiaryTone: token('textTertiaryTone'),
      brandTone60: token('brandTone60'),
      brandOn60: token('brandOn60'),
      brandOn90: token('brandOn90'),
      accentText: token('accentText'),
      accentTextOnTint: token('accentTextOnTint'),
      accentGraphic: token('accentGraphic'),
      accentIndigo60: token('accentIndigo60'),
      accentOnIndigo60: token('accentOnIndigo60'),
      accentTeal60: token('accentTeal60'),
      statusSuccess60: token('statusSuccess60'),
      statusOnSuccess60: token('statusOnSuccess60'),
      statusWarning60: token('statusWarning60'),
      statusOnWarning60: token('statusOnWarning60'),
      statusError60: token('statusError60'),
      statusOnError60: token('statusOnError60'),
      statusInfo60: token('statusInfo60'),
      statusOnInfo60: token('statusOnInfo60'),
      overlayWeak: token('overlayWeak'),
      overlayMedium: token('overlayMedium'),
      overlayStrong: token('overlayStrong'),
      scrimMedium: token('scrimMedium'),
      scrimStrong: token('scrimStrong'),
      codeBackground: token('codeBackground'),
      codeBorder: token('codeBorder'),
      codeText: token('codeText'),
      codeAccent: token('codeAccent'),
    );
  }

  @override
  AppColorTokens copyWith({
    Brightness? brightness,
    Color? neutralTone00,
    Color? neutralTone10,
    Color? neutralTone20,
    Color? neutralTone40,
    Color? neutralTone60,
    Color? neutralTone80,
    Color? neutralOnSurface,
    Color? textSecondaryTone,
    Color? textTertiaryTone,
    Color? brandTone60,
    Color? brandOn60,
    Color? brandOn90,
    Color? accentText,
    Color? accentTextOnTint,
    Color? accentGraphic,
    Color? accentIndigo60,
    Color? accentOnIndigo60,
    Color? accentTeal60,
    Color? statusSuccess60,
    Color? statusOnSuccess60,
    Color? statusWarning60,
    Color? statusOnWarning60,
    Color? statusError60,
    Color? statusOnError60,
    Color? statusInfo60,
    Color? statusOnInfo60,
    Color? overlayWeak,
    Color? overlayMedium,
    Color? overlayStrong,
    Color? scrimMedium,
    Color? scrimStrong,
    Color? codeBackground,
    Color? codeBorder,
    Color? codeText,
    Color? codeAccent,
  }) {
    return AppColorTokens(
      brightness: brightness ?? this.brightness,
      neutralTone00: neutralTone00 ?? this.neutralTone00,
      neutralTone10: neutralTone10 ?? this.neutralTone10,
      neutralTone20: neutralTone20 ?? this.neutralTone20,
      neutralTone40: neutralTone40 ?? this.neutralTone40,
      neutralTone60: neutralTone60 ?? this.neutralTone60,
      neutralTone80: neutralTone80 ?? this.neutralTone80,
      neutralOnSurface: neutralOnSurface ?? this.neutralOnSurface,
      textSecondaryTone: textSecondaryTone ?? this.textSecondaryTone,
      textTertiaryTone: textTertiaryTone ?? this.textTertiaryTone,
      brandTone60: brandTone60 ?? this.brandTone60,
      brandOn60: brandOn60 ?? this.brandOn60,
      brandOn90: brandOn90 ?? this.brandOn90,
      accentText: accentText ?? this.accentText,
      accentTextOnTint: accentTextOnTint ?? this.accentTextOnTint,
      accentGraphic: accentGraphic ?? this.accentGraphic,
      accentIndigo60: accentIndigo60 ?? this.accentIndigo60,
      accentOnIndigo60: accentOnIndigo60 ?? this.accentOnIndigo60,
      accentTeal60: accentTeal60 ?? this.accentTeal60,
      statusSuccess60: statusSuccess60 ?? this.statusSuccess60,
      statusOnSuccess60: statusOnSuccess60 ?? this.statusOnSuccess60,
      statusWarning60: statusWarning60 ?? this.statusWarning60,
      statusOnWarning60: statusOnWarning60 ?? this.statusOnWarning60,
      statusError60: statusError60 ?? this.statusError60,
      statusOnError60: statusOnError60 ?? this.statusOnError60,
      statusInfo60: statusInfo60 ?? this.statusInfo60,
      statusOnInfo60: statusOnInfo60 ?? this.statusOnInfo60,
      overlayWeak: overlayWeak ?? this.overlayWeak,
      overlayMedium: overlayMedium ?? this.overlayMedium,
      overlayStrong: overlayStrong ?? this.overlayStrong,
      scrimMedium: scrimMedium ?? this.scrimMedium,
      scrimStrong: scrimStrong ?? this.scrimStrong,
      codeBackground: codeBackground ?? this.codeBackground,
      codeBorder: codeBorder ?? this.codeBorder,
      codeText: codeText ?? this.codeText,
      codeAccent: codeAccent ?? this.codeAccent,
    );
  }

  @override
  AppColorTokens lerp(
    covariant ThemeExtension<AppColorTokens>? other,
    double t,
  ) {
    if (other is! AppColorTokens) {
      return this;
    }

    return AppColorTokens(
      brightness: t < 0.5 ? brightness : other.brightness,
      neutralTone00: Color.lerp(neutralTone00, other.neutralTone00, t)!,
      neutralTone10: Color.lerp(neutralTone10, other.neutralTone10, t)!,
      neutralTone20: Color.lerp(neutralTone20, other.neutralTone20, t)!,
      neutralTone40: Color.lerp(neutralTone40, other.neutralTone40, t)!,
      neutralTone60: Color.lerp(neutralTone60, other.neutralTone60, t)!,
      neutralTone80: Color.lerp(neutralTone80, other.neutralTone80, t)!,
      neutralOnSurface: Color.lerp(
        neutralOnSurface,
        other.neutralOnSurface,
        t,
      )!,
      textSecondaryTone: Color.lerp(
        textSecondaryTone,
        other.textSecondaryTone,
        t,
      )!,
      textTertiaryTone: Color.lerp(
        textTertiaryTone,
        other.textTertiaryTone,
        t,
      )!,
      brandTone60: Color.lerp(brandTone60, other.brandTone60, t)!,
      brandOn60: Color.lerp(brandOn60, other.brandOn60, t)!,
      brandOn90: Color.lerp(brandOn90, other.brandOn90, t)!,
      accentText: Color.lerp(accentText, other.accentText, t)!,
      accentTextOnTint: Color.lerp(
        accentTextOnTint,
        other.accentTextOnTint,
        t,
      )!,
      accentGraphic: Color.lerp(accentGraphic, other.accentGraphic, t)!,
      accentIndigo60: Color.lerp(accentIndigo60, other.accentIndigo60, t)!,
      accentOnIndigo60: Color.lerp(
        accentOnIndigo60,
        other.accentOnIndigo60,
        t,
      )!,
      accentTeal60: Color.lerp(accentTeal60, other.accentTeal60, t)!,
      statusSuccess60: Color.lerp(statusSuccess60, other.statusSuccess60, t)!,
      statusOnSuccess60: Color.lerp(
        statusOnSuccess60,
        other.statusOnSuccess60,
        t,
      )!,
      statusWarning60: Color.lerp(statusWarning60, other.statusWarning60, t)!,
      statusOnWarning60: Color.lerp(
        statusOnWarning60,
        other.statusOnWarning60,
        t,
      )!,
      statusError60: Color.lerp(statusError60, other.statusError60, t)!,
      statusOnError60: Color.lerp(statusOnError60, other.statusOnError60, t)!,
      statusInfo60: Color.lerp(statusInfo60, other.statusInfo60, t)!,
      statusOnInfo60: Color.lerp(statusOnInfo60, other.statusOnInfo60, t)!,
      overlayWeak: Color.lerp(overlayWeak, other.overlayWeak, t)!,
      overlayMedium: Color.lerp(overlayMedium, other.overlayMedium, t)!,
      overlayStrong: Color.lerp(overlayStrong, other.overlayStrong, t)!,
      scrimMedium: Color.lerp(scrimMedium, other.scrimMedium, t)!,
      scrimStrong: Color.lerp(scrimStrong, other.scrimStrong, t)!,
      codeBackground: Color.lerp(codeBackground, other.codeBackground, t)!,
      codeBorder: Color.lerp(codeBorder, other.codeBorder, t)!,
      codeText: Color.lerp(codeText, other.codeText, t)!,
      codeAccent: Color.lerp(codeAccent, other.codeAccent, t)!,
    );
  }

  /// Generates a Material [ColorScheme] that aligns with the defined tokens.
  ColorScheme toColorScheme() {
    final base = ColorScheme.fromSeed(
      seedColor: brandTone60,
      brightness: brightness,
    );

    return base.copyWith(
      primary: brandTone60,
      onPrimary: brandOn60,
      primaryContainer: brandTone60,
      onPrimaryContainer: brandOn90,
      secondary: accentIndigo60,
      onSecondary: accentOnIndigo60,
      tertiary: accentTeal60,
      onTertiary: neutralTone00,
      surface: neutralTone00,
      surfaceContainerLow: neutralTone10,
      surfaceContainerHighest: neutralTone20,
      onSurface: neutralOnSurface,
      onSurfaceVariant: neutralTone60,
      outline: neutralTone60,
      outlineVariant: neutralTone40,
      error: statusError60,
      onError: statusOnError60,
      surfaceTint: brandTone60,
      scrim: overlayStrong,
    );
  }

  /// Convenience helper to composite an overlay on top of the correct surface.
  Color overlayOnSurface(Color overlay, {Color? surface}) {
    final baseSurface = surface ?? neutralTone00;
    return Color.alphaBlend(overlay, baseSurface);
  }

  static AppColorTokens fallback({Brightness brightness = Brightness.light}) {
    return brightness == Brightness.dark
        ? AppColorTokens.dark()
        : AppColorTokens.light();
  }
}
