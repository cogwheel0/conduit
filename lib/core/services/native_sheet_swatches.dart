import 'package:conduit/shared/theme/tweakcn_themes.dart';

/// The colour a palette row previews in Appearance, as ARGB: the palette's
/// primary, its ink and buttons, drawn as one disc beside the palette's
/// name (as Calendar marks a calendar), so Conduit reads as the monochrome
/// it is and a coloured palette shows its hue.
List<int> nativePaletteSwatches(TweakcnThemeVariant variant) => [
  variant.primary.toARGB32(),
];

/// The colours a Color Scheme tile paints its miniature screen with, as
/// ARGB: the palette's background, ink, fill and border in one appearance.
List<int> nativeSchemePreviewSwatches(TweakcnThemeVariant variant) => [
  variant.background.toARGB32(),
  variant.foreground.toARGB32(),
  variant.card.toARGB32(),
  variant.border.toARGB32(),
];
