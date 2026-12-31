import 'package:conduit_core/features/chat/composer/composer_skills.dart'
    show isTerminalSkill;
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:riverpod/riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

class SkillSuggestionOverlay extends StatelessWidget {
  const SkillSuggestionOverlay({
    required this.skills,
    required this.selectionIndex,
    required this.onSkillSelected,
    super.key,
  });

  final AsyncValue<List<WorkspaceSkillSummary>> skills;
  final int selectionIndex;
  final ValueChanged<WorkspaceSkillSummary> onSkillSelected;

  @override
  Widget build(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    final borderColor = context.conduitTheme.cardBorder.withValues(
      alpha: brightness == Brightness.dark ? 0.6 : 0.4,
    );

    return Container(
      decoration: BoxDecoration(
        color: context.conduitTheme.cardBackground,
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        border: Border.all(color: borderColor, width: BorderWidth.thin),
        boxShadow: [
          BoxShadow(
            color: context.conduitTheme.cardShadow.withValues(
              alpha: brightness == Brightness.dark ? 0.28 : 0.16,
            ),
            blurRadius: 22,
            offset: const Offset(0, 8),
            spreadRadius: -4,
          ),
        ],
      ),
      child: skills.when(
        data: (items) {
          if (items.isEmpty) {
            return _SkillOverlayPlaceholder(
              leading: Icon(
                Icons.inbox_outlined,
                size: IconSize.medium,
                color: context.conduitTheme.textSecondary.withValues(
                  alpha: Alpha.medium,
                ),
              ),
              message: AppLocalizations.of(context)!.noResults,
            );
          }

          final activeIndex = selectionIndex.clamp(0, items.length - 1);
          return ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
              shrinkWrap: true,
              physics: const ClampingScrollPhysics(),
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(height: Spacing.xxs),
              itemBuilder: (context, index) {
                final skill = items[index];
                final from = isTerminalSkill(skill)
                    ? AppLocalizations.of(context)!.terminal
                    : skill.id;
                final selected = index == activeIndex;
                return Semantics(
                  button: true,
                  selected: selected,
                  label: '${skill.name}, $from',
                  child: GestureDetector(
                    key: ValueKey('skill-suggestion-${skill.id}'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onSkillSelected(skill),
                    child: Container(
                      decoration: BoxDecoration(
                        color: selected
                            ? context.conduitTheme.navigationSelectedBackground
                                  .withValues(alpha: 0.4)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(
                          AppBorderRadius.card,
                        ),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.sm,
                        vertical: Spacing.xs,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              skill.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodyMedium
                                  ?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: context.conduitTheme.textPrimary,
                                  ),
                            ),
                          ),
                          const SizedBox(width: Spacing.sm),
                          Flexible(
                            child: Text(
                              from,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: context.conduitTheme.textSecondary,
                                  ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          );
        },
        loading: () => _SkillOverlayPlaceholder(
          leading: SizedBox.square(
            dimension: IconSize.large,
            child: AdaptiveProgressIndicator(
              strokeWidth: BorderWidth.regular,
              color: context.conduitTheme.loadingIndicator,
            ),
          ),
        ),
        error: (_, _) => const SuggestionSearchFailed(),
      ),
    );
  }
}

class _SkillOverlayPlaceholder extends StatelessWidget {
  const _SkillOverlayPlaceholder({required this.leading, this.message});

  final Widget leading;
  final String? message;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.sm,
        vertical: Spacing.md,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          leading,
          if (message != null) ...[
            const SizedBox(width: Spacing.sm),
            Flexible(
              child: Text(
                message!,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: context.conduitTheme.textSecondary),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// In a list over the message box, in place of its rows: the search behind it
/// failed, so nobody knows whether something matches. Typing on asks again.
class SuggestionSearchFailed extends StatelessWidget {
  const SuggestionSearchFailed({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return Semantics(
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.sm,
          vertical: Spacing.md,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.error_outline,
              size: IconSize.medium,
              color: theme.error,
            ),
            const SizedBox(width: Spacing.sm),
            Flexible(
              child: Text(
                AppLocalizations.of(context)!.errorMessage,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: theme.textSecondary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
