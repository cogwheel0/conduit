import 'dart:convert';
import 'dart:io';

import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_theme/conduit_theme.dart';

/// Every palette of the app, and Device Colors under each invented wallpaper
/// of `packages/conduit_theme`.
List<TweakcnThemeDefinition> everyPalette() {
  final file = File('packages/conduit_theme/test/fixtures/device_tones.json');
  final wallpapers =
      (jsonDecode(file.readAsStringSync()) as Map)['wallpapers'] as Map;
  return [
    ...TweakcnThemes.all,
    for (final families in wallpapers.values.cast<Map>())
      TweakcnThemeDefinition.fromCore(
        devicePalette([
          for (final family in families.values)
            for (final tone in family as List)
              int.parse(tone as String, radix: 16),
        ])!,
      ),
  ];
}
