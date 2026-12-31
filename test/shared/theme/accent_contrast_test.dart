import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/color_tokens.dart' show contrastRatio;
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/markdown/renderer/code_syntax_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/palettes.dart';

const _words = 4.5;
const _mark = 3.0;

Color _on(Color color, double alpha, Color surface) =>
    Color.alphaBlend(color.withValues(alpha: alpha), surface);

/// Every place the accent is drawn on, as it is composed there. A new place adds
/// its line here; where it fails, it needs a token for tints, or
/// `ConduitAccentColors.accentTextOn` with what it stands on.
List<(String, Color, double, Map<String, Color>)> _pairs(
  ConduitThemeExtension t,
) {
  final surfaces = {
    'page': t.surfaceBackground,
    'container': t.surfaceContainer,
    'card': t.cardBackground,
    'menu': t.surfaces.popover,
    'muted': t.surfaces.muted,
    'sidebar': t.sidebarBackground,
    'grouped page': t.groupedBackground,
    'grouped card': t.groupedSurface,
    'own message': t.chatBubbleUser,
  };
  Map<String, Color> tinted(double alpha) => {
    for (final MapEntry(:key, :value) in surfaces.entries)
      '$key, ${(alpha * 100).round()} % tint': _on(
        t.buttonPrimary,
        alpha,
        value,
      ),
  };
  Map<String, Color> tracks(Color track) => {
    for (final MapEntry(:key, :value) in surfaces.entries)
      'track on $key': Color.alphaBlend(track, value),
  };
  return [
    ('words and links', t.accentText, _words, surfaces),
    ('spinners, dots and outlines', t.accentGraphic, _mark, surfaces),
    // Selected rows and the queued pill put a tint under a symbol.
    ('symbols on a tint', t.accentText, _mark, tinted(0.12)),
    // Badges 10 %, chips and the chosen tab 12 %, the terminal's badge 14 %,
    // release notes and tinted buttons 15 %.
    for (final alpha in [0.08, 0.10, 0.12, 0.14, 0.15])
      ('words on a tint', t.accentTextOnTint, _words, tinted(alpha)),
    (
      'a mention in the message box',
      t.mentionText,
      _words,
      {
        'at rest': Color.alphaBlend(t.mentionBackground, t.composerSurface),
        'recording': Color.alphaBlend(
          t.mentionBackground,
          t.composerRecordingSurface,
        ),
      },
    ),
    (
      "a link in a table's header",
      t.tableHeaderLink,
      _words,
      {
        for (final key in ['page', 'card', 'menu', 'own message'])
          key: Color.alphaBlend(t.tableHeaderBackground, surfaces[key]!),
      },
    ),
    ('bars', t.accentText, _mark, tracks(t.accentTrack)),
    (
      'gauges',
      t.accentGraphic,
      _mark,
      {'track': t.surfaceContainerHighest, 'track of a load': t.dividerColor},
    ),
    (
      "a native sheet's words",
      t.nativeSheetAccent,
      _words,
      {
        for (final (index, surface) in t.nativeSheetSurfaces.indexed)
          '$index': surface,
      },
    ),
  ];
}

void main() {
  test('the accent reads wherever it is drawn, in every scheme', () {
    final short = <String>[];
    for (final palette in everyPalette()) {
      for (final theme in [AppTheme.light(palette), AppTheme.dark(palette)]) {
        final colors = theme.extension<ConduitThemeExtension>()!;
        for (final (place, color, ratio, backgrounds) in _pairs(colors)) {
          for (final MapEntry(:key, value: background) in backgrounds.entries) {
            final found = contrastRatio(color, background);
            if (found < ratio) {
              short.add(
                '${palette.id} ${theme.brightness.name}: $place, $key: '
                '${found.toStringAsFixed(2)}, not $ratio',
              );
            }
          }
        }
      }
    }
    expect(short, isEmpty, reason: short.join('\n'));
  });

  test('the colours of code read on its card, in every scheme', () {
    final short = <String>[];
    for (final palette in everyPalette()) {
      for (final theme in [AppTheme.light(palette), AppTheme.dark(palette)]) {
        final colors = theme.extension<ConduitThemeExtension>()!;
        final card = Color.alphaBlend(
          CodeSyntaxTheme.cardTint(colors),
          colors.surfaceBackground,
        );
        for (final boldText in [false, true]) {
          final styles = CodeSyntaxTheme.highlightTheme(
            colors,
            boldText: boldText,
          );
          // It keys the cache of what is highlighted already.
          expect(
            CodeSyntaxTheme.highlightTheme(colors, boldText: boldText),
            same(styles),
          );
          for (final MapEntry(:key, value: style) in styles.entries) {
            if (style.color case final color?
                when contrastRatio(color, card) < _words) {
              short.add('${palette.id} ${theme.brightness.name}: $key');
            }
          }
        }
      }
    }
    expect(short, isEmpty, reason: short.join('\n'));
  });
}
