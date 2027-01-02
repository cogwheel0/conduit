import 'package:flutter/widgets.dart';

import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';

/// A typed settings selector with platform-specific labels.
class AdaptiveSegmentedSelector<T extends Object> extends StatelessWidget {
  const AdaptiveSegmentedSelector({
    super.key,
    required this.value,
    required this.onChanged,
    required this.options,
    this.showIcons = true,
    this.semanticLabel,
    this.unchosenLabel,
  });

  final T value;
  final ValueChanged<T> onChanged;
  final List<
    ({
      T value,
      String label,
      IconData cupertinoIcon,
      IconData materialIcon,
      bool enabled,
    })
  >
  options;
  final bool showIcons;

  /// See [AdaptiveValueSegmentedControl.semanticLabel].
  final String? semanticLabel;

  /// See [AdaptiveValueSegmentedControl.unchosenLabel].
  final String? unchosenLabel;

  @override
  Widget build(BuildContext context) {
    final platform = Theme.of(context).platform;
    final isCupertino =
        platform == TargetPlatform.iOS || platform == TargetPlatform.macOS;
    return AdaptiveValueSegmentedControl<T>(
      value: value,
      onChanged: onChanged,
      semanticLabel: semanticLabel,
      unchosenLabel: unchosenLabel,
      segments: [
        for (final option in options)
          AdaptiveSegment<T>(
            value: option.value,
            enabled: option.enabled,
            semanticLabel: option.label,
            label: isCupertino
                ? Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Spacing.sm,
                      vertical: Spacing.xs,
                    ),
                    child: Text(option.label),
                  )
                : Text(option.label),
            icon: !showIcons
                ? null
                : isCupertino
                ? Icon(option.cupertinoIcon, size: IconSize.small)
                : Icon(option.materialIcon),
          ),
      ],
    );
  }
}

/// Segmented control specifically for ThemeMode selection with
/// system/light/dark options.
class ThemeModeSegmentedControl extends StatelessWidget {
  const ThemeModeSegmentedControl({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final ThemeMode value;
  final ValueChanged<ThemeMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AdaptiveSegmentedSelector<ThemeMode>(
      value: value,
      onChanged: onChanged,
      options: [
        (
          value: ThemeMode.system,
          label: l10n.system,
          cupertinoIcon: CupertinoIcons.sparkles,
          materialIcon: Icons.auto_mode,
          enabled: true,
        ),
        (
          value: ThemeMode.light,
          label: l10n.themeLight,
          cupertinoIcon: CupertinoIcons.sun_max,
          materialIcon: Icons.light_mode,
          enabled: true,
        ),
        (
          value: ThemeMode.dark,
          label: l10n.themeDark,
          cupertinoIcon: CupertinoIcons.moon_fill,
          materialIcon: Icons.dark_mode,
          enabled: true,
        ),
      ],
    );
  }
}
