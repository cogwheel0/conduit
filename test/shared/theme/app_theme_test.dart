import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/color_tokens.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_theme/conduit_theme.dart' as core;
import 'package:checks/checks.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS text selection uses the themed Android accent colors', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final definition = TweakcnThemes.catppuccin;
    final expectedAccent = definition.variantFor(Brightness.light).primary;

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final androidSelection = AppTheme.light(definition).textSelectionTheme;

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final iosSelection = AppTheme.light(definition).textSelectionTheme;

    check(iosSelection.cursorColor).equals(expectedAccent);
    check(iosSelection.selectionColor)
        .equals(expectedAccent.withValues(alpha: 0.2));
    check(iosSelection.selectionHandleColor).equals(expectedAccent);
    check(iosSelection).equals(androidSelection);
  });

  test('Material container roles come from the palette, not the seed', () {
    // fromSeed hue-shifts these roles (pink containers on the monochrome
    // Conduit palette), and Material controls read them directly.
    for (final definition in TweakcnThemes.all) {
      for (final brightness in Brightness.values) {
        final variant = definition.variantFor(brightness);
        final theme = brightness == Brightness.dark
            ? AppTheme.dark(definition)
            : AppTheme.light(definition);
        final scheme = theme.colorScheme;
        final surfaces = theme.extension<SurfaceThemeExtension>()!;
        final label = '${definition.id} $brightness';
        check(
          because: label,
          scheme.secondaryContainer,
        ).equals(variant.secondary);
        check(
          because: label,
          scheme.onSecondaryContainer,
        ).equals(variant.secondaryForeground);
        check(because: label, scheme.tertiaryContainer).equals(variant.muted);
        check(
          because: label,
          scheme.surfaceContainer,
        ).equals(surfaces.container);
        check(because: label, scheme.inverseSurface).equals(variant.foreground);
      }
    }
  });

  test('error color stays a legible red on every palette', () {
    // Palettes keep tweakcn's destructive verbatim (a button fill), but the
    // app also draws the error color as body-size text and icons on the page.
    for (final definition in TweakcnThemes.all) {
      for (final brightness in Brightness.values) {
        final variant = definition.variantFor(brightness);
        final error = _tokens(definition, brightness).statusError60;
        final label = '${definition.id} $brightness';
        check(
          because: label,
          contrastRatio(error, variant.background),
        ).isGreaterOrEqual(4.5);
        check(because: label, error.r > error.g && error.r > error.b).isTrue();
      }
    }
    // Legible presets pass through untouched.
    final catppuccin = TweakcnThemes.catppuccin.variantFor(Brightness.light);
    check(AppColorTokens.light(theme: TweakcnThemes.catppuccin).statusError60)
        .equals(catppuccin.destructive);
  });

  test('a failing red keeps its hue when lightened for contrast', () {
    // T3 Chat dark's destructive (#301015) nearly matches its page.
    final t3Dark = TweakcnThemes.t3Chat.variantFor(Brightness.dark);
    final error = _tokens(TweakcnThemes.t3Chat, Brightness.dark).statusError60;
    final sourceHue = HSLColor.fromColor(t3Dark.destructive).hue;
    check(HSLColor.fromColor(error).hue).isCloseTo(sourceHue, 1);
  });

  test('status text stays readable on every status fill', () {
    // Snackbars and badges draw on* text over the status fills.
    for (final definition in TweakcnThemes.all) {
      for (final brightness in Brightness.values) {
        final tokens = _tokens(definition, brightness);
        final label = '${definition.id} $brightness';
        for (final (name, fill, text) in [
          ('success', tokens.statusSuccess60, tokens.statusOnSuccess60),
          ('warning', tokens.statusWarning60, tokens.statusOnWarning60),
          ('info', tokens.statusInfo60, tokens.statusOnInfo60),
          ('error', tokens.statusError60, tokens.statusOnError60),
        ]) {
          check(
            because: '$label $name',
            contrastRatio(text, fill),
          ).isGreaterOrEqual(4.5);
        }
      }
    }
  });

  test('error container text uses the page text color', () {
    for (final definition in TweakcnThemes.all) {
      for (final brightness in Brightness.values) {
        final theme = brightness == Brightness.dark
            ? AppTheme.dark(definition)
            : AppTheme.light(definition);
        final scheme = theme.colorScheme;
        check(
          because: '${definition.id} $brightness',
          contrastRatio(scheme.onErrorContainer, scheme.errorContainer),
        ).isGreaterOrEqual(4.5);
      }
    }
  });

  test('inverse primary stays legible on the inverse surface', () {
    for (final definition in TweakcnThemes.all) {
      for (final brightness in Brightness.values) {
        final scheme =
            (brightness == Brightness.dark
                    ? AppTheme.dark(definition)
                    : AppTheme.light(definition))
                .colorScheme;
        check(
          because: '${definition.id} $brightness',
          contrastRatio(scheme.inversePrimary, scheme.inverseSurface),
        ).isGreaterOrEqual(4.5);
      }
    }
  });

  test('selected secondary containers keep their paired text legible', () {
    // The navigation bar's selected tab and active Mermaid controls draw
    // onSecondaryContainer on secondaryContainer.
    for (final definition in TweakcnThemes.all) {
      for (final brightness in Brightness.values) {
        final scheme =
            (brightness == Brightness.dark
                    ? AppTheme.dark(definition)
                    : AppTheme.light(definition))
                .colorScheme;
        check(
          because: '${definition.id} $brightness',
          contrastRatio(scheme.onSecondaryContainer, scheme.secondaryContainer),
        ).isGreaterOrEqual(3);
      }
    }
  });

  test('a selected segment stands out on every surface, locked or not', () {
    for (final definition in TweakcnThemes.all) {
      for (final brightness in Brightness.values) {
        final theme = brightness == Brightness.dark
            ? AppTheme.dark(definition)
            : AppTheme.light(definition);
        final style = theme.segmentedButtonTheme.style!;
        final surfaces = theme.extension<SurfaceThemeExtension>()!;
        final conduit = theme.extension<ConduitThemeExtension>()!;
        for (final (name, surface) in [
          ('page', surfaces.background),
          ('card', surfaces.card),
          ('popover', surfaces.popover),
          ('grouped page', conduit.groupedBackground),
          ('grouped card', conduit.groupedSurface),
        ]) {
          for (final (states, minFill, minLabel) in [
            ({WidgetState.selected}, 3.0, 4.5),
            // Quieter than the enabled one, and still told apart and read.
            ({WidgetState.selected, WidgetState.disabled}, 1.2, 3.0),
          ]) {
            final label = '${definition.id} $brightness $name $states';
            final fill = Color.alphaBlend(
              style.backgroundColor!.resolve(states)!,
              surface,
            );
            final text = Color.alphaBlend(
              style.foregroundColor!.resolve(states)!,
              fill,
            );
            check(
              because: label,
              contrastRatio(fill, surface),
            ).isGreaterOrEqual(minFill);
            check(
              because: label,
              contrastRatio(text, fill),
            ).isGreaterOrEqual(minLabel);
          }
        }
      }
    }
  });

  test('withMinContrast only moves colors that fall short', () {
    const surface = Color(0xFFFFFFFF);
    const passing = Color(0xFF1D4ED8);
    check(withMinContrast(passing, surface, 3)).equals(passing);
    const failing = Color(0xFFE8C468);
    final adjusted = withMinContrast(failing, surface, 3);
    check(contrastRatio(adjusted, surface)).isGreaterOrEqual(3);
    check(HSLColor.fromColor(adjusted).hue)
        .isCloseTo(HSLColor.fromColor(failing).hue, 1);
  });

  test('every token is the colour conduit_theme computes, unrounded', () {
    // The package's golden pins the values; this pins that each field reads
    // its own token, with Flutter's channels (an overlay's alpha is 0.08).
    for (final definition in TweakcnThemes.all) {
      for (final brightness in Brightness.values) {
        final t = _tokens(definition, brightness);
        final fields = <String, Color>{
          'neutralTone00': t.neutralTone00,
          'neutralTone10': t.neutralTone10,
          'neutralTone20': t.neutralTone20,
          'neutralTone40': t.neutralTone40,
          'neutralTone60': t.neutralTone60,
          'neutralTone80': t.neutralTone80,
          'neutralOnSurface': t.neutralOnSurface,
          'textSecondaryTone': t.textSecondaryTone,
          'textTertiaryTone': t.textTertiaryTone,
          'brandTone60': t.brandTone60,
          'brandOn60': t.brandOn60,
          'brandOn90': t.brandOn90,
          'accentIndigo60': t.accentIndigo60,
          'accentOnIndigo60': t.accentOnIndigo60,
          'accentTeal60': t.accentTeal60,
          'statusSuccess60': t.statusSuccess60,
          'statusOnSuccess60': t.statusOnSuccess60,
          'statusWarning60': t.statusWarning60,
          'statusOnWarning60': t.statusOnWarning60,
          'statusError60': t.statusError60,
          'statusOnError60': t.statusOnError60,
          'statusInfo60': t.statusInfo60,
          'statusOnInfo60': t.statusOnInfo60,
          'overlayWeak': t.overlayWeak,
          'overlayMedium': t.overlayMedium,
          'overlayStrong': t.overlayStrong,
          'scrimMedium': t.scrimMedium,
          'scrimStrong': t.scrimStrong,
          'codeBackground': t.codeBackground,
          'codeBorder': t.codeBorder,
          'codeText': t.codeText,
          'codeAccent': t.codeAccent,
        };
        final dark = brightness == Brightness.dark;
        final computed = core.computedColorTokens(
          core.paletteById(definition.id).variantFor(dark: dark),
          dark: dark,
        );
        check(fields.keys).deepEquals(core.kComputedColorTokens);
        for (final MapEntry(:key, :value) in computed.entries) {
          check(
            because: '${definition.id} $brightness $key',
            fields[key],
          ).equals(
            Color.from(
              alpha: value.a,
              red: value.r,
              green: value.g,
              blue: value.b,
            ),
          );
        }
      }
    }
  });

  test('product typography uses one ramp on Android and iOS', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final androidTextTheme = AppTheme.light(TweakcnThemes.t3Chat).textTheme;

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final iosTextTheme = AppTheme.light(TweakcnThemes.t3Chat).textTheme;

    check(androidTextTheme.displaySmall?.fontSize).equals(24);
    check(androidTextTheme.headlineLarge?.fontSize).equals(22);
    check(androidTextTheme.headlineMedium?.fontSize).equals(20);
    check(androidTextTheme.headlineSmall?.fontSize).equals(17);
    check(androidTextTheme.bodyLarge?.fontSize).equals(17);
    check(androidTextTheme.bodyMedium?.fontSize).equals(16);
    check(iosTextTheme.displaySmall?.fontSize).equals(24);
    check(iosTextTheme.headlineLarge?.fontSize).equals(22);
    check(iosTextTheme.headlineMedium?.fontSize).equals(20);
    check(iosTextTheme.headlineSmall?.fontSize).equals(17);
    check(iosTextTheme.bodyLarge?.fontSize).equals(17);
    check(iosTextTheme.bodyMedium?.fontSize).equals(16);
  });

  test('native chrome retains explicit Material and Cupertino ramps', () {
    const primary = Color(0xFF111111);
    const secondary = Color(0xFF555555);
    const tertiary = Color(0xFF777777);

    final material = AppTypography.materialChromeTextTheme(
      primary: primary,
      secondary: secondary,
      tertiary: tertiary,
    );
    final cupertino = AppTypography.cupertinoChromeTextTheme(
      primary: primary,
      secondary: secondary,
      tertiary: tertiary,
    );

    check(material.displaySmall?.fontSize).equals(36);
    check(cupertino.displaySmall?.fontSize).equals(24);
    check(material.titleLarge?.fontSize).equals(22);
    check(cupertino.titleLarge?.fontSize).equals(17);
    check(material.bodyMedium?.fontSize).equals(14);
    check(cupertino.bodyMedium?.fontSize).equals(16);
    check(AppTypography.materialChromeLabelSmallStyle.fontSize).equals(12);
    check(AppTypography.cupertinoChromeMicroStyle.fontSize).equals(11);
  });

  test('app themes wire native ramps into product and navigation chrome', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;

    final materialTheme = AppTheme.light(TweakcnThemes.t3Chat);
    final cupertinoTheme = AppTheme.cupertinoLight(TweakcnThemes.t3Chat);
    final darkTokens = AppColorTokens.dark(theme: TweakcnThemes.t3Chat);
    final darkMaterialTheme = AppTheme.dark(TweakcnThemes.t3Chat);
    final darkCupertinoTheme = AppTheme.cupertinoDark(TweakcnThemes.t3Chat);
    final conduitTheme = materialTheme.extension<ConduitThemeExtension>()!;

    check(materialTheme.textTheme.titleLarge?.fontSize).equals(17);
    check(materialTheme.inputDecorationTheme.hintStyle?.fontWeight)
        .equals(FontWeight.w400);
    check(materialTheme.inputDecorationTheme.hintStyle?.color)
        .equals(conduitTheme.inputPlaceholder);
    check(conduitTheme.inputPlaceholder).equals(conduitTheme.textTertiary);
    check(materialTheme.appBarTheme.titleTextStyle?.fontSize).equals(22);
    check(cupertinoTheme.textTheme.navTitleTextStyle.fontSize).equals(17);
    check(cupertinoTheme.textTheme.navLargeTitleTextStyle.fontSize).equals(34);
    check(cupertinoTheme.textTheme.tabLabelTextStyle.fontSize).equals(11);
    check(darkMaterialTheme.appBarTheme.titleTextStyle?.color)
        .equals(darkTokens.neutralOnSurface);
    check(
      darkMaterialTheme
          .cupertinoOverrideTheme
          ?.textTheme
          ?.tabLabelTextStyle
          .color,
    ).equals(darkTokens.textSecondaryTone);
    check(darkCupertinoTheme.textTheme.navTitleTextStyle.color)
        .equals(darkTokens.neutralOnSurface);
    check(darkCupertinoTheme.textTheme.tabLabelTextStyle.color)
        .equals(darkTokens.textSecondaryTone);
  });

  test('platform control geometry remains adaptive', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final androidInputPadding = AppTypography.inputVerticalPadding;
    final androidBadgeSize = AppTypography.badgeLargeSize;

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final iosInputPadding = AppTypography.inputVerticalPadding;
    final iosBadgeSize = AppTypography.badgeLargeSize;

    check(androidInputPadding).equals(14);
    check(iosInputPadding).equals(12);
    check(androidBadgeSize).equals(24);
    check(iosBadgeSize).equals(22);
  });
}

AppColorTokens _tokens(
  TweakcnThemeDefinition definition,
  Brightness brightness,
) => brightness == Brightness.dark
    ? AppColorTokens.dark(theme: definition)
    : AppColorTokens.light(theme: definition);
