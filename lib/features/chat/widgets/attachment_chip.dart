import 'package:flutter/widgets.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';

import '../../../shared/theme/theme_extensions.dart';

/// Something attached, in one line: what it is, its name, and a way to remove it.
class AttachmentChip extends StatelessWidget {
  const AttachmentChip({
    super.key,
    required this.leading,
    required this.label,
    this.onDeleted,
    this.semanticLabel,
  });

  final Widget leading;
  final String label;

  /// Null for what can't be removed yet.
  final VoidCallback? onDeleted;

  /// Said instead of the [label], where that is not all there is to say.
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final deleteTooltip = MaterialLocalizations.of(context).deleteButtonTooltip;

    return Container(
      constraints: const BoxConstraints(maxWidth: 260),
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.sm,
        vertical: Spacing.xs,
      ),
      decoration: BoxDecoration(
        color: theme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(AppBorderRadius.round),
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          leading,
          const SizedBox(width: Spacing.xs),
          Flexible(
            child: Text(
              label,
              semanticsLabel: semanticLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: theme.textPrimary),
            ),
          ),
          if (onDeleted != null) ...[
            const SizedBox(width: Spacing.xs),
            Semantics(
              button: true,
              label: deleteTooltip,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onDeleted,
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(
                    Icons.close,
                    size: 16,
                    color: theme.textSecondary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
