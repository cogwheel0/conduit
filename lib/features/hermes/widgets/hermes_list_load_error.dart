import 'package:flutter/widgets.dart';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';

/// Says in the Hermes tab that one of its lists could not be read, with a
/// retry.
class HermesListLoadError extends StatelessWidget {
  const HermesListLoadError({
    super.key,
    required this.message,
    required this.onRetry,
  });

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.xs,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              message,
              style: AppTypography.bodySmallStyle.copyWith(color: theme.error),
            ),
          ),
          const SizedBox(width: Spacing.sm),
          HermesListRetry(onPressed: onRetry),
        ],
      ),
    );
  }
}

/// Retry for a Hermes list that could not be read.
class HermesListRetry extends StatelessWidget {
  const HermesListRetry({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => AdaptiveButton(
    onPressed: onPressed,
    label: AppLocalizations.of(context)!.retry,
    style: AdaptiveButtonStyle.tinted,
    size: AdaptiveButtonSize.small,
  );
}
