import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'contrast.dart';
import 'palette.dart';

/// A colour as Flutter's `Color` holds it: alpha, red, green and blue as
/// doubles from 0 to 1.
///
/// The phone's tokens are computed with Flutter's colour arithmetic, which
/// keeps channels unrounded between steps (an overlay's alpha is 0.08, not
/// 20/255), so the computation here keeps them the same way: the Flutter app
/// builds a `Color` from exactly these channels, and draws and blends exactly
/// what it did before the computation moved here. [argb] rounds like
/// `Color.toARGB32`, for code that wants 32 bits.
@immutable
class ColorChannels {
  const ColorChannels({
    required this.a,
    required this.r,
    required this.g,
    required this.b,
  });

  /// The channels `Color(argb)` holds.
  ColorChannels.fromArgb(int argb)
    : a = ((argb >> 24) & 0xFF) / 255,
      r = ((argb >> 16) & 0xFF) / 255,
      g = ((argb >> 8) & 0xFF) / 255,
      b = (argb & 0xFF) / 255;

  final double a;
  final double r;
  final double g;
  final double b;

  /// `0xAARRGGBB`, each channel rounded to the nearest of 0 to 255.
  int get argb =>
      _toInt8(a) << 24 | _toInt8(r) << 16 | _toInt8(g) << 8 | _toInt8(b);

  /// This colour with its alpha replaced, as `Color.withValues(alpha:)`.
  ColorChannels withAlpha(double alpha) =>
      ColorChannels(a: alpha, r: r, g: g, b: b);

  /// WCAG's relative luminance of the unrounded channels.
  double get luminance => channelLuminance(r, g, b);

  /// WCAG's contrast ratio with [other], from 1 to 21.
  double contrastWith(ColorChannels other) {
    final la = luminance;
    final lb = other.luminance;
    return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
  }

  /// [from] moved [t] of the way to [to], channel by channel, as
  /// `Color.lerp`.
  static ColorChannels lerp(ColorChannels from, ColorChannels to, double t) {
    double channel(double x, double y) => _clamp01(x * (1.0 - t) + y * t);
    return ColorChannels(
      a: channel(from.a, to.a),
      r: channel(from.r, to.r),
      g: channel(from.g, to.g),
      b: channel(from.b, to.b),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ColorChannels &&
      other.a == a &&
      other.r == r &&
      other.g == g &&
      other.b == b;

  @override
  int get hashCode => Object.hash(a, r, g, b);

  @override
  String toString() =>
      'ColorChannels(0x${argb.toRadixString(16).padLeft(8, '0')})';

  static int _toInt8(double x) => (x * 255.0).round().clamp(0, 255);
}

final ColorChannels _black = ColorChannels.fromArgb(0xFF000000);
final ColorChannels _white = ColorChannels.fromArgb(0xFFFFFFFF);

/// [color] with its HSL lightness moved away from [surface] until it reaches
/// [minContrast], keeping hue and saturation so status colours stay
/// recognisable. Returns [color] itself when it already passes.
ColorChannels withMinContrast(
  ColorChannels color,
  ColorChannels surface,
  double minContrast,
) {
  if (color.contrastWith(surface) >= minContrast) return color;
  final hsl = _Hsl.fromArgb(color.argb);
  final darken = _black.contrastWith(surface) >= _white.contrastWith(surface);
  for (var step = 1; step <= 20; step++) {
    final lightness = darken
        ? hsl.lightness * (1 - step / 20)
        : hsl.lightness + (1 - hsl.lightness) * step / 20;
    final candidate = ColorChannels.fromArgb(hsl.argbWithLightness(lightness));
    if (candidate.contrastWith(surface) >= minContrast) return candidate;
  }
  return darken ? _black : _white;
}

/// Text colour for content drawn on [surface]: [preferred] when legible,
/// otherwise whichever of the palette's text or page colours reads better,
/// falling back to black or white.
ColorChannels readableOn(
  ColorChannels surface, {
  required ColorChannels preferred,
  required ColorChannels foreground,
  required ColorChannels background,
  double minContrast = 4.5,
}) {
  if (preferred.contrastWith(surface) >= minContrast) return preferred;
  final palette =
      foreground.contrastWith(surface) >= background.contrastWith(surface)
      ? foreground
      : background;
  if (palette.contrastWith(surface) >= minContrast) return palette;
  return _black.contrastWith(surface) >= _white.contrastWith(surface)
      ? _black
      : _white;
}

/// The phone's error colour for a palette.
///
/// Palettes keep tweakcn's `destructive` verbatim, and shadcn uses it as a
/// button fill under white text. The phone also draws the error colour
/// directly on the page as text and icons, which needs 4.5:1. A red that
/// falls short (T3 Chat dark: #301015 on #221D27) keeps its hue with
/// adjusted lightness; a non-red preset (Claude light: near-black #141413)
/// falls back to a red.
ColorChannels legibleDestructive({
  required ColorChannels destructive,
  required ColorChannels background,
  required bool dark,
}) {
  final readsAsRed =
      destructive.r > destructive.g && destructive.r > destructive.b;
  final base = readsAsRed
      ? destructive
      : ColorChannels.fromArgb(dark ? 0xFFE5677D : 0xFFB53333);
  return withMinContrast(base, background, 4.5);
}

/// What words and icons in the accent are drawn on in [variant]: the page,
/// cards, menus, muted fills and the sidebar.
List<int> accentLayers(ThemeVariant variant) => <int>[
  variant.background,
  variant.card,
  variant.popover,
  variant.muted,
  variant.sidebarBackground,
];

/// The same under a tint of the accent.
List<int> accentTintLayers(ThemeVariant variant) => <int>[
  for (final layer in accentLayers(variant))
    mixColor(layer, variant.primary, 0.15),
];

/// [variant]'s primary, which is a fill and only has to read under its own
/// label, with its lightness moved as far as [ratio] on [layers] needs.
ColorChannels _accentOn(ThemeVariant variant, List<int> layers, double ratio) =>
    layers.fold(
      ColorChannels.fromArgb(variant.primary),
      (color, layer) =>
          withMinContrast(color, ColorChannels.fromArgb(layer), ratio),
    );

/// The phone's computed colour tokens, in the order they are written. The
/// names are the fields of the Flutter app's `AppColorTokens`.
const List<String> kComputedColorTokens = <String>[
  'neutralTone00',
  'neutralTone10',
  'neutralTone20',
  'neutralTone40',
  'neutralTone60',
  'neutralTone80',
  'neutralOnSurface',
  'textSecondaryTone',
  'textTertiaryTone',
  'brandTone60',
  'brandOn60',
  'brandOn90',
  'accentText',
  'accentTextOnTint',
  'accentGraphic',
  'accentIndigo60',
  'accentOnIndigo60',
  'accentTeal60',
  'statusSuccess60',
  'statusOnSuccess60',
  'statusWarning60',
  'statusOnWarning60',
  'statusError60',
  'statusOnError60',
  'statusInfo60',
  'statusOnInfo60',
  'overlayWeak',
  'overlayMedium',
  'overlayStrong',
  'scrimMedium',
  'scrimStrong',
  'codeBackground',
  'codeBorder',
  'codeText',
  'codeAccent',
];

/// [variant]'s computed colour tokens, keyed and ordered as
/// [kComputedColorTokens]: the colours the phone draws with beyond the
/// palette's own roles. [dark] says which brightness [variant] is.
Map<String, ColorChannels> computedColorTokens(
  ThemeVariant variant, {
  required bool dark,
}) {
  ColorChannels c(int argb) => ColorChannels.fromArgb(argb);
  final background = c(variant.background);
  final foreground = c(variant.foreground);
  final mutedForeground = c(variant.mutedForeground);

  final statusError = legibleDestructive(
    destructive: c(variant.destructive),
    background: background,
    dark: dark,
  );
  ColorChannels onStatus(ColorChannels fill, int preferred) => readableOn(
    fill,
    preferred: c(preferred),
    foreground: foreground,
    background: background,
  );
  final statusSuccess = c(variant.success);
  final statusWarning = c(variant.warning);
  final statusInfo = c(variant.info);

  final tokens = <String, ColorChannels>{
    'neutralTone00': background,
    'neutralTone10': background,
    'neutralTone20': c(variant.card),
    'neutralTone40': c(variant.muted),
    'neutralTone60': mutedForeground,
    'neutralTone80': foreground,
    'neutralOnSurface': foreground,
    // Secondary labels: at least 4.5:1 on the page.
    'textSecondaryTone': withMinContrast(mutedForeground, background, 4.5),
    // Tertiary labels sit visibly below the secondary tier, at 3:1 or better.
    'textTertiaryTone': withMinContrast(
      ColorChannels.lerp(mutedForeground, background, dark ? 0.35 : 0.3),
      background,
      3.0,
    ),
    'brandTone60': c(variant.primary),
    'brandOn60': c(variant.primaryForeground),
    'brandOn90': c(variant.primaryForeground),
    'accentText': _accentOn(variant, accentLayers(variant), 4.5),
    'accentTextOnTint': _accentOn(variant, accentTintLayers(variant), 4.5),
    'accentGraphic': _accentOn(variant, accentLayers(variant), 3),
    'accentIndigo60': c(variant.secondary),
    'accentOnIndigo60': c(variant.secondaryForeground),
    'accentTeal60': c(variant.accent),
    'statusSuccess60': statusSuccess,
    'statusOnSuccess60': onStatus(statusSuccess, variant.successForeground),
    'statusWarning60': statusWarning,
    'statusOnWarning60': onStatus(statusWarning, variant.warningForeground),
    'statusError60': statusError,
    'statusOnError60': onStatus(statusError, variant.destructiveForeground),
    'statusInfo60': statusInfo,
    'statusOnInfo60': onStatus(statusInfo, variant.infoForeground),
    'overlayWeak': foreground.withAlpha(dark ? 0.12 : 0.08),
    'overlayMedium': foreground.withAlpha(dark ? 0.2 : 0.16),
    'overlayStrong': foreground.withAlpha(dark ? 0.36 : 0.32),
    // Scrims darken in both modes.
    'scrimMedium': _black.withAlpha(dark ? 0.5 : 0.2),
    'scrimStrong': _black.withAlpha(dark ? 0.6 : 0.32),
    'codeBackground': c(variant.muted),
    'codeBorder': c(variant.border),
    'codeText': foreground,
    'codeAccent': c(variant.accent),
  };
  return <String, ColorChannels>{
    for (final token in kComputedColorTokens) token: tokens[token]!,
  };
}

/// A colour in HSL, as Flutter's `HSLColor` converts it: from the colour's
/// 8-bit channels, and back to 8-bit channels.
class _Hsl {
  _Hsl._(this.alpha, this.hue, this.saturation, this.lightness);

  factory _Hsl.fromArgb(int argb) {
    final red = ((argb >> 16) & 0xFF) / 0xFF;
    final green = ((argb >> 8) & 0xFF) / 0xFF;
    final blue = (argb & 0xFF) / 0xFF;

    final max = math.max(red, math.max(green, blue));
    final min = math.min(red, math.min(green, blue));
    final delta = max - min;

    final alpha = ((argb >> 24) & 0xFF) / 0xFF;
    var hue = 0.0;
    if (max == 0.0) {
      hue = 0.0;
    } else if (max == red) {
      hue = 60.0 * (((green - blue) / delta) % 6);
    } else if (max == green) {
      hue = 60.0 * (((blue - red) / delta) + 2);
    } else if (max == blue) {
      hue = 60.0 * (((red - green) / delta) + 4);
    }
    if (hue.isNaN) hue = 0.0;
    final lightness = (max + min) / 2.0;
    final saturation = min == max
        ? 0.0
        : _clamp01(delta / (1.0 - (2.0 * lightness - 1.0).abs()));
    return _Hsl._(alpha, hue, saturation, lightness);
  }

  final double alpha;
  final double hue;
  final double saturation;
  final double lightness;

  int argbWithLightness(double lightness) {
    final chroma = (1.0 - (2.0 * lightness - 1.0).abs()) * saturation;
    final secondary = chroma * (1.0 - (((hue / 60.0) % 2.0) - 1.0).abs());
    final match = lightness - chroma / 2.0;
    final (red, green, blue) = switch (hue) {
      < 60.0 => (chroma, secondary, 0.0),
      < 120.0 => (secondary, chroma, 0.0),
      < 180.0 => (0.0, chroma, secondary),
      < 240.0 => (0.0, secondary, chroma),
      < 300.0 => (secondary, 0.0, chroma),
      _ => (chroma, 0.0, secondary),
    };
    int byte(double x) => (x * 0xFF).round() & 0xFF;
    return byte(alpha) << 24 |
        byte(red + match) << 16 |
        byte(green + match) << 8 |
        byte(blue + match);
  }
}

/// Flutter's `clampDouble(x, 0, 1)`, NaN included.
double _clamp01(double x) {
  if (x < 0.0) return 0.0;
  if (x > 1.0) return 1.0;
  if (x.isNaN) return 1.0;
  return x;
}
