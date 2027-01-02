import 'package:conduit_core/features/hermes/models/hermes_project.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/haptic_service.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../navigation/widgets/conversation_tile.dart';
import '../../navigation/widgets/sidebar_disclosure.dart'
    show sidebarSectionDisclosureIcon;
import 'hermes_session_tile.dart';

/// The Hermes conversations under their projects, in one list: each row is made only
/// as it comes on screen, however many projects there are.
class HermesProjectList extends ConsumerWidget {
  const HermesProjectList({
    required this.unplaced,
    required this.groups,
    super.key,
  });

  /// Those that Hermes has not placed yet, above the projects.
  final List<HermesSessionSummary> unplaced;
  final List<HermesProjectGroup> groups;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final closed = ref.watch(hermesClosedProjectsProvider);
    final rows = <Object>[
      ...unplaced,
      for (final group in groups) ...[
        group,
        if (!closed.contains(group.project?.id ?? '')) ...group.sessions,
      ],
    ];
    final keys = [for (final row in rows) _key(row)];
    final dots = groups.any((group) => group.project?.color != null);
    final at = {for (final (index, key) in keys.indexed) key: index};
    return SliverPadding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
      sliver: SliverList.builder(
        itemCount: rows.length,
        findChildIndexCallback: (key) => at[key],
        itemBuilder: (context, index) => switch (rows[index]) {
          final HermesSessionSummary session => HermesSessionTile(
            key: keys[index],
            session: session,
          ),
          final HermesProjectGroup group => _ProjectHeader(
            key: keys[index],
            group: group,
            open: !closed.contains(group.project?.id ?? ''),
            dots: dots,
          ),
          _ => const SizedBox.shrink(),
        },
      ),
    );
  }

  static Key _key(Object row) => row is HermesSessionSummary
      ? ValueKey('session:${row.id}')
      : ValueKey('project:${(row as HermesProjectGroup).project?.id ?? ''}');
}

class _ProjectHeader extends ConsumerWidget {
  const _ProjectHeader({
    required this.group,
    required this.open,
    required this.dots,
    super.key,
  });

  final HermesProjectGroup group;
  final bool open;

  /// Some project has a colour: each name leaves room for the dot.
  final bool dots;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final project = group.project;
    final name = project?.name ?? l10n.hermesNoProject;
    final color = _color(project);
    final unread =
        !open &&
        group.sessions.any((s) => s.unread == true && watchHermesSessionUnread(ref, s));
    void toggle() {
      ConduitHaptics.selectionClick();
      ref.read(hermesClosedProjectsProvider.notifier).toggle(project);
    }

    return Semantics(
      button: true,
      expanded: open,
      label: [
        name,
        '${group.sessions.length}',
        if (unread) l10n.chatUnreadState,
      ].join(', '),
      onTap: toggle,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: toggle,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: TouchTarget.minimum),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
            child: Row(
              children: [
                Icon(
                  sidebarSectionDisclosureIcon(open),
                  color: theme.iconSecondary,
                  size: IconSize.listItem,
                ),
                const SizedBox(width: Spacing.xs),
                if (dots) ...[
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                    ),
                    child: const SizedBox.square(dimension: 8),
                  ),
                  const SizedBox(width: Spacing.sm),
                ],
                Flexible(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.sidebarTitleStyle.copyWith(
                      color: theme.textSecondary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: Spacing.sm),
                Text(
                  '${group.sessions.length}',
                  style: AppTypography.labelMediumStyle.copyWith(
                    color: theme.textSecondary,
                  ),
                ),
                if (unread) ...[
                  const SizedBox(width: Spacing.sm),
                  const SidebarUnreadDot(),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  static Color? _color(HermesProject? project) {
    final rgb = project?.color;
    return rgb == null
        ? null
        : Color(0xFF000000 | int.parse(rgb.substring(1), radix: 16));
  }
}
