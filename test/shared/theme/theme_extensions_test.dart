import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/color_tokens.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:checks/checks.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/palettes.dart';

void main() {
  test('sidebar tint keeps legible accents and softens saturated ones', () {
    for (final definition in everyPalette()) {
      for (final brightness in Brightness.values) {
        final sidebar = SidebarThemeExtension.fromVariant(
          definition.variantFor(brightness),
        );
        // The folder count badge draws the densest fill under full text.
        final badge = Color.alphaBlend(
          sidebar.tint.withValues(alpha: SidebarThemeExtension.tintMaxOpacity),
          sidebar.background,
        );
        check(
          because: '${definition.id} $brightness',
          contrastRatio(sidebar.foreground, badge),
        ).isGreaterOrEqual(4.5);

        // The folder page draws the same badge on the plain page surface.
        final page =
            (brightness == Brightness.dark
                    ? AppTheme.dark(definition)
                    : AppTheme.light(definition))
                .extension<ConduitThemeExtension>()!
                .surfaceBackground;
        final pageBadge = Color.alphaBlend(
          sidebar.tint.withValues(alpha: SidebarThemeExtension.tintMaxOpacity),
          page,
        );
        check(
          because: '${definition.id} $brightness folder page',
          contrastRatio(sidebar.foreground, pageBadge),
        ).isGreaterOrEqual(4.5);
      }
    }
    // Tweakcn's Catppuccin sidebar accent is saturated sky blue.
    final catppuccin = SidebarThemeExtension.fromVariant(
      TweakcnThemes.catppuccin.variantFor(Brightness.light),
    );
    check(catppuccin.tint).not((it) => it.equals(catppuccin.accent));
    final t3 = SidebarThemeExtension.fromVariant(
      TweakcnThemes.t3Chat.variantFor(Brightness.light),
    );
    check(t3.tint).equals(t3.accent);
  });

  test('text tiers step down from primary and stay readable', () {
    for (final definition in everyPalette()) {
      for (final brightness in Brightness.values) {
        final theme = brightness == Brightness.dark
            ? AppTheme.dark(definition)
            : AppTheme.light(definition);
        final conduit = theme.extension<ConduitThemeExtension>()!;
        final page = conduit.surfaceBackground;
        final primary = contrastRatio(conduit.textPrimary, page);
        final secondary = contrastRatio(conduit.textSecondary, page);
        final tertiary = contrastRatio(conduit.textTertiary, page);
        final label = '${definition.id} $brightness';

        // Each tier reads as quieter than the one above it.
        check(because: '$label primary > secondary', primary)
            .isGreaterThan(secondary);
        check(because: '$label secondary > tertiary', secondary)
            .isGreaterThan(tertiary);
        // Secondary text carries content (subtitles, captions), so it keeps
        // body-text contrast; tertiary is for hints and placeholders.
        check(because: '$label secondary', secondary).isGreaterOrEqual(4.5);
        check(because: '$label tertiary', tertiary).isGreaterOrEqual(3.0);
        check(because: label, conduit.inputPlaceholder)
            .equals(conduit.textTertiary);

        // What is off is weaker than what is on, and still there.
        for (final surface in [page, conduit.surfaceContainerHighest]) {
          final off = contrastRatio(
            Color.alphaBlend(conduit.iconDisabled, surface),
            surface,
          );
          final on = contrastRatio(conduit.iconSecondary, surface);
          check(because: '$label off', off).isGreaterOrEqual(1.7);
          check(because: '$label on > off', on / off).isGreaterThan(1.5);
        }
      }
    }
  });

  test('grouped cards on the plain page never match the page', () {
    for (final definition in everyPalette()) {
      for (final brightness in Brightness.values) {
        final theme = brightness == Brightness.dark
            ? AppTheme.dark(definition)
            : AppTheme.light(definition);
        final conduit = theme.extension<ConduitThemeExtension>()!;
        check(
          because: '${definition.id} $brightness',
          conduit.groupedSurfaceOnPage,
        ).not((it) => it.equals(conduit.surfaceBackground));
      }
    }
  });

  for (final platform in TargetPlatform.values) {
    testWidgets('uses Cupertino chrome on ${platform.name}', (tester) async {
      late bool usesCupertinoChrome;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: platform),
          home: Builder(
            builder: (context) {
              usesCupertinoChrome = context.usesCupertinoChrome;
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      expect(
        usesCupertinoChrome,
        platform == TargetPlatform.iOS || platform == TargetPlatform.macOS,
      );
    });
  }

  testWidgets('iOS reduce motion disables motion durations', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

    late bool reduceMotion;
    late Duration duration;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            reduceMotion = context.reduceMotion;
            duration = context.motionDuration(
              const Duration(milliseconds: 180),
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    expect(reduceMotion, isTrue);
    expect(duration, Duration.zero);
  });

  testWidgets('MediaQuery can override platform disable animations', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

    late bool reduceMotion;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: false),
        child: Builder(
          builder: (context) {
            reduceMotion = context.reduceMotion;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    expect(reduceMotion, isFalse);
  });
}
