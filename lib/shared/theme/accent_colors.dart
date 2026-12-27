import 'dart:ui' show Color;

import 'color_tokens.dart' show withMinContrast;
import 'theme_extensions.dart';

/// How much white the native sheets wash over a surface in dark mode
/// (`nativeSheetDarkElevation` in `NativeSheetUIFoundation.swift`).
const double _nativeSheetElevation = 0.11;

/// The accent where it is not a fill. `buttonPrimary` is one, under
/// `buttonPrimaryText`, and need not read on the app's surfaces. A tint is made
/// from the fill, never from one of these.
///
/// Every pair of them and what they stand on has a line in
/// `test/shared/theme/accent_contrast_test.dart`.
extension ConduitAccentColors on ConduitThemeExtension {
  Color get accentText => tokens.accentText;
  Color get accentTextOnTint => tokens.accentTextOnTint;
  Color get accentGraphic => tokens.accentGraphic;

  /// [accentText], its lightness moved on where [backgrounds] need it: for words
  /// on what is none of the surfaces the tokens are computed for.
  Color accentTextOn(Iterable<Color> backgrounds) => backgrounds.fold(
    accentText,
    (color, background) => withMinContrast(color, background, 4.5),
  );

  /// A mention's plate in the message box, and its words there.
  Color get mentionBackground => buttonPrimary.withValues(alpha: 0.12);
  Color get mentionText => accentTextOn([
    for (final surface in [composerSurface, composerRecordingSurface])
      Color.alphaBlend(mentionBackground, surface),
  ]);

  /// The message box, and while it records.
  Color get composerSurface => surfaceContainerHighest;
  Color get composerRecordingSurface =>
      Color.alphaBlend(buttonPrimary.withValues(alpha: 0.045), composerSurface);

  /// Behind a table's header row, and a link in it, wherever the table stands.
  Color get tableHeaderBackground =>
      textPrimary.withValues(alpha: isDark ? 0.08 : 0.04);
  Color get tableHeaderLink => accentTextOn([
    for (final surface in [
      surfaceBackground,
      cardBackground,
      chatBubbleUser,
      surfaces.popover,
    ])
      Color.alphaBlend(tableHeaderBackground, surface),
  ]);

  /// The track of a bar that fills in [accentText].
  Color get accentTrack => textPrimary.withValues(alpha: 0.12);

  /// The surfaces of a native iPhone sheet as it draws them, and the accent
  /// there.
  List<Color> get nativeSheetSurfaces => [
    for (final surface in [
      groupedBackground,
      groupedSurface,
      surfaceContainerHighest,
    ])
      isDark
          ? Color.lerp(surface, const Color(0xFFFFFFFF), _nativeSheetElevation)!
          : surface,
  ];
  Color get nativeSheetAccent => accentTextOn(nativeSheetSurfaces);
}
