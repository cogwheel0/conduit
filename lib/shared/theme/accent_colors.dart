import 'dart:ui' show Color;

import 'theme_extensions.dart';

/// The accent where it is not a fill. `buttonPrimary` is one, under
/// `buttonPrimaryText`, and need not read on the app's surfaces.
extension ConduitAccentColors on ConduitThemeExtension {
  Color get accentText => tokens.accentText;
  Color get accentTextOnTint => tokens.accentTextOnTint;
  Color get accentGraphic => tokens.accentGraphic;
}
