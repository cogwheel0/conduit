import 'package:flutter/widgets.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';

/// Something an answer has to open, by its name alone. Without [onTap] it is no
/// button.
class AnswerChip extends StatelessWidget {
  const AnswerChip({
    super.key,
    required this.name,
    this.kind,
    required this.icon,
    this.opening = false,
    required this.onTap,
  });

  final String name;

  /// What [icon] tells the eye, for a screen reader.
  final String? kind;
  final IconData icon;
  final bool opening;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return Semantics(
      container: true,
      button: onTap != null,
      label: kind == null ? name : '$name, $kind',
      excludeSemantics: true,
      onTap: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(
            maxWidth: 300,
            minHeight: TouchTarget.minimum,
          ),
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          decoration: BoxDecoration(
            color: theme.cardBackground,
            borderRadius: BorderRadius.circular(AppBorderRadius.md),
            border: Border.all(
              color: theme.textPrimary.withValues(alpha: 0.12),
              width: BorderWidth.regular,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (opening)
                const SizedBox.square(
                  dimension: IconSize.md,
                  child: AdaptiveProgressIndicator(),
                )
              else
                Icon(icon, size: IconSize.md, color: theme.iconSecondary),
              const SizedBox(width: Spacing.sm),
              Flexible(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.labelStyle.copyWith(
                    color: theme.textPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
