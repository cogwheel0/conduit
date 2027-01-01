import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter/widgets.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/measure_size.dart';

/// Why a note can't be edited, or that it is gone.
class NoteAccessNotice extends StatelessWidget {
  const NoteAccessNotice({
    super.key,
    required this.notice,
    required this.icon,
    required this.offersDraft,
    required this.failed,
    required this.onSaveAsOwn,
    required this.onDiscard,
    required this.onOpenCopy,
    required this.onCopyKnown,
  });

  final String notice;
  final IconData icon;

  /// Whether there are words to keep as a note of one's own, or to discard.
  final bool offersDraft;

  /// Whether the last try at either failed.
  final bool failed;
  final VoidCallback? onSaveAsOwn;
  final VoidCallback? onDiscard;

  /// Opens the note's conflict copy, where the notice is about that.
  final VoidCallback? onOpenCopy;
  final VoidCallback onCopyKnown;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final error = offersDraft && failed
        ? Text(
            l10n.errorMessage,
            style: theme.bodySmall?.copyWith(color: theme.error),
          )
        : null;
    // Large buttons can leave a low page no room for a line of its own.
    final errorFirst = MediaQuery.textScalerOf(context).scale(1) > 1.3;
    return DecoratedBox(
      key: const ValueKey<String>('note-access-notice'),
      decoration: BoxDecoration(
        color: theme.surfaceContainer,
        borderRadius: BorderRadius.circular(AppBorderRadius.small),
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Spacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // In a low page the words give way, and what answers them stays in sight.
            Flexible(
              child: SingleChildScrollView(
                // An error that comes is in sight, however far these were scrolled.
                key: ValueKey(errorFirst && error != null),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (errorFirst && error != null) ...[
                      error,
                      const SizedBox(height: Spacing.xs),
                    ],
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          icon,
                          size: IconSize.small,
                          color: theme.iconSecondary,
                        ),
                        const SizedBox(width: Spacing.sm),
                        Expanded(
                          child: Text(
                            notice,
                            style: theme.bodySmall?.copyWith(
                              color: theme.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            if (offersDraft) ...[
              if (!errorFirst && error != null) ...[
                const SizedBox(height: Spacing.xs),
                error,
              ],
              const SizedBox(height: Spacing.sm),
              Wrap(
                spacing: Spacing.sm,
                runSpacing: Spacing.sm,
                children: [
                  ConduitButton(
                    key: const ValueKey<String>('note-save-as-own'),
                    text: l10n.noteSaveAsOwnNote,
                    isCompact: true,
                    onPressed: onSaveAsOwn,
                  ),
                  ConduitButton(
                    key: const ValueKey<String>('note-discard-draft'),
                    text: l10n.noteDiscardChanges,
                    isCompact: true,
                    isSecondary: true,
                    onPressed: onDiscard,
                  ),
                ],
              ),
            ] else if (onOpenCopy != null) ...[
              const SizedBox(height: Spacing.sm),
              Wrap(
                spacing: Spacing.sm,
                runSpacing: Spacing.sm,
                children: [
                  ConduitButton(
                    key: const ValueKey<String>('note-open-copy'),
                    text: l10n.noteOpenCopy,
                    isCompact: true,
                    onPressed: onOpenCopy,
                  ),
                  ConduitButton(
                    key: const ValueKey<String>('note-copy-known'),
                    text: l10n.done,
                    isCompact: true,
                    isSecondary: true,
                    onPressed: onCopyKnown,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// A notice over the lower edge of the page's [Stack], [above] what is docked there and
/// [below] the bar at its top.
class NoteLowNotice extends StatelessWidget {
  const NoteLowNotice({
    super.key,
    required this.below,
    required this.above,
    required this.onHeight,
    required this.child,
  });

  final double below;
  final double above;
  final ValueChanged<double> onHeight;
  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned(
    left: Spacing.inputPadding + MediaQuery.paddingOf(context).left,
    right: Spacing.inputPadding + MediaQuery.paddingOf(context).right,
    top: below,
    bottom: above,
    child: Align(
      alignment: Alignment.bottomCenter,
      child: MeasureSize(
        onChange: (size) => onHeight(size.height),
        child: Semantics(
          liveRegion: true,
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppBorderRadius.small),
              boxShadow: ConduitShadows.high(context),
            ),
            child: child,
          ),
        ),
      ),
    ),
  );
}
