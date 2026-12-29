import 'color_tokens.dart';
import 'palette.dart';
import 'registry.dart';

/// The stored id of the palette made from the device's own colours. A device
/// without them reads it as the default ([paletteById]).
const String kDevicePaletteId = 'device';

/// How many colours [devicePalette] takes: accent 1, accent 2, neutral 1 and
/// neutral 2, each as Android's `system_accent1_0` to `system_accent1_1000`.
const int kDeviceToneCount = 4 * _tonesEach;
const int _tonesEach = 13;

/// The palette of the colours Android makes from the wallpaper or the theme
/// (Android 12 and newer), or null when [tones] are not [kDeviceToneCount].
///
/// The greys are the device's own, tinted as it tints them. What says that
/// something worked or failed keeps Conduit's colours, whatever the wallpaper.
ThemePalette? devicePalette(List<int> tones) {
  if (tones.length != kDeviceToneCount) return null;
  // Android's are signed: an opaque one comes as a negative number.
  final opaque = [for (final tone in tones) 0xFF000000 | tone & 0xFFFFFF];
  final accent1 = _Tones(opaque, 0);
  final accent2 = _Tones(opaque, 1);
  final neutral1 = _Tones(opaque, 2);
  final neutral2 = _Tones(opaque, 3);
  final light = _variant(
    status: kDefaultPalette.light,
    background: neutral1[10],
    foreground: neutral1[900],
    card: neutral1[50],
    popover: neutral1[0],
    primary: accent1[600],
    primaryForeground: accent1[0],
    secondary: accent2[100],
    secondaryForeground: accent2[900],
    muted: neutral2[100],
    mutedForeground: neutral2[700],
    border: neutral2[200],
    sidebar: neutral1[50],
  );
  final dark = _variant(
    status: kDefaultPalette.dark,
    background: neutral1[900],
    foreground: neutral1[100],
    card: neutral1[800],
    popover: neutral1[800],
    primary: accent1[200],
    primaryForeground: accent1[800],
    secondary: accent2[700],
    secondaryForeground: accent2[100],
    muted: neutral2[800],
    mutedForeground: neutral2[200],
    border: neutral2[700],
    sidebar: neutral1[900],
  );
  return ThemePalette(
    id: kDevicePaletteId,
    labelKey: 'themePaletteDeviceLabel',
    descriptionKey: 'themePaletteDeviceDescription',
    light: light,
    dark: dark,
    preview: [light.primary, light.secondary, light.foreground],
  );
}

/// One family of tones, by Android's own numbers.
class _Tones {
  _Tones(this._all, this._family);

  static const _numbers = [
    0, 10, 50, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, //
  ];

  final List<int> _all;
  final int _family;

  int operator [](int number) =>
      _all[_family * _tonesEach + _numbers.indexOf(number)];
}

ThemeVariant _variant({
  required ThemeVariant status,
  required int background,
  required int foreground,
  required int card,
  required int popover,
  required int primary,
  required int primaryForeground,
  required int secondary,
  required int secondaryForeground,
  required int muted,
  required int mutedForeground,
  required int border,
  required int sidebar,
}) {
  // Makers of phones make these colours their own way: what is read on
  // another colour is held to it.
  int on(int color, int surface) => withMinContrast(
    ColorChannels.fromArgb(color),
    ColorChannels.fromArgb(surface),
    4.5,
  ).argb;
  final primaryText = on(primaryForeground, primary);
  final secondaryText = on(secondaryForeground, secondary);
  return ThemeVariant(
    background: background,
    foreground: on(foreground, background),
    card: card,
    cardForeground: on(foreground, card),
    popover: popover,
    popoverForeground: on(foreground, popover),
    primary: primary,
    primaryForeground: primaryText,
    secondary: secondary,
    secondaryForeground: secondaryText,
    muted: muted,
    mutedForeground: on(mutedForeground, muted),
    accent: secondary,
    accentForeground: secondaryText,
    destructive: status.destructive,
    destructiveForeground: status.destructiveForeground,
    border: border,
    input: border,
    ring: primary,
    sidebarBackground: sidebar,
    sidebarForeground: on(foreground, sidebar),
    sidebarPrimary: primary,
    sidebarPrimaryForeground: primaryText,
    sidebarAccent: secondary,
    sidebarAccentForeground: secondaryText,
    sidebarBorder: border,
    sidebarRing: primary,
    success: status.success,
    successForeground: status.successForeground,
    warning: status.warning,
    warningForeground: status.warningForeground,
    info: status.info,
    infoForeground: status.infoForeground,
    radius: 12,
  );
}
