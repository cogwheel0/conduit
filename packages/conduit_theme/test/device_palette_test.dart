import 'dart:convert';
import 'dart:io';

import 'package:conduit_theme/conduit_theme.dart';
import 'package:test/test.dart';

void main() {
  final wallpapers =
      (jsonDecode(File('test/fixtures/device_tones.json').readAsStringSync())
              as Map)['wallpapers']
          as Map;
  /// As Android hands them over: opaque, and signed.
  List<int> tones(Map families) => [
    for (final family in families.values)
      for (final tone in family as List)
        (0xFF000000 | int.parse(tone as String, radix: 16)).toSigned(32),
  ];

  /// What is read on what, in both modes.
  void reads(ThemePalette palette, String name) {
    for (final v in [palette.light, palette.dark]) {
      for (final (what, text, surface) in [
        ('page', v.foreground, v.background),
        ('card', v.cardForeground, v.card),
        ('menu', v.popoverForeground, v.popover),
        ('primary', v.primaryForeground, v.primary),
        ('secondary', v.secondaryForeground, v.secondary),
        ('muted', v.mutedForeground, v.muted),
        ('accent', v.accentForeground, v.accent),
        ('sidebar', v.sidebarForeground, v.sidebarBackground),
      ]) {
        expect(
          contrastRatio(text, surface),
          greaterThanOrEqualTo(4.5),
          reason: '$name $what',
        );
      }
    }
  }

  test("takes the device's own tones, tinted greys and all", () {
    final sea = devicePalette(tones(wallpapers['sea'] as Map))!;
    expect(sea.light.background, 0xFFFCFCFF);
    expect(sea.dark.background, 0xFF181C20);
    expect(sea.light.primary, 0xFF31628D);
    expect(sea.dark.primary, 0xFF9DCBFB);
    expect(sea.light.destructive, kDefaultPalette.light.destructive);
  });

  test('reads under every wallpaper', () {
    for (final MapEntry(:key, :value) in wallpapers.entries) {
      reads(devicePalette(tones(value as Map))!, key as String);
    }
  });

  test('reads even where a maker gives every tone the same grey', () {
    reads(devicePalette(List.filled(kDeviceToneCount, 0x777777))!, 'grey');
  });

  test('is none without all the tones', () {
    expect(devicePalette(const []), isNull);
    expect(devicePalette(List.filled(kDeviceToneCount - 1, 0)), isNull);
  });
}
