import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/haptic_service.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/platform_scroll_physics.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/conduit_loading.dart';
import '../../../shared/widgets/on_screen_scope.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../navigation/providers/sidebar_search_providers.dart';
import '../../navigation/providers/sidebar_tab_scroll_registry.dart';

import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';

import '../../navigation/widgets/sidebar_disclosure.dart';

import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show readOffersAgain;

import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart'
    show HermesSchedulesSummaryKind, hermesJobsOffered, hermesSchedulesSummary;
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_failed_lists.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_lists_return.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_read_state.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_seen.dart';
import 'package:conduit_core/features/hermes/providers/hermes_session_search_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show hermesSignedOut;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import 'hermes_bot_tile.dart';
import 'hermes_jobs_sheet.dart';
import 'hermes_list_load_error.dart';
import 'hermes_list_look.dart';
import 'hermes_project_list.dart';
import 'hermes_rooms_section.dart';
import 'hermes_session_tile.dart';

/// Sidebar tab listing the user's Hermes server-side conversations, with one
/// compact entry point for scheduled agents when the server exposes jobs.
class HermesSessionsTab extends ConsumerStatefulWidget {
  const HermesSessionsTab({
    super.key,
    this.showBottomNavigationBar = true,
    this.searchController,
  });

  final bool showBottomNavigationBar;

  /// The search field over the list; the sidebar header's when null.
  final TextEditingController? searchController;

  @override
  ConsumerState<HermesSessionsTab> createState() => _HermesSessionsTabState();
}

/// How long typing pauses before the gateway is asked.
const Duration _kSearchDebounce = Duration(milliseconds: 300);

class _HermesSessionsTabState extends ConsumerState<HermesSessionsTab>
    with SidebarTabScrollRegistration<HermesSessionsTab> {
  final ScrollController _scrollController = ScrollController();

  /// Whether the archived chats are listed below their row.
  bool _showArchived = false;

  TextEditingController? _search;
  Timer? _searchDebounce;

  /// The search shown; empty lists the chats.
  String _query = '';

  @override
  SidebarTabId get sidebarTabId => SidebarTabId.hermes;

  @override
  ScrollController get sidebarScrollController => _scrollController;

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _search?.removeListener(_onSearchChanged);
    _scrollController.dispose();
    super.dispose();
  }

  void _bindSearch(TextEditingController controller) {
    if (identical(_search, controller)) return;
    // The last field's typing is not this one's search.
    _searchDebounce?.cancel();
    _search?.removeListener(_onSearchChanged);
    _search = controller..addListener(_onSearchChanged);
    _query = controller.text.trim();
  }

  void _onSearchChanged() {
    final text = _search?.text.trim() ?? '';
    _searchDebounce?.cancel();
    if (text == _query) return;
    // Cleared, the list comes back at once.
    if (text.isEmpty) {
      setState(() => _query = '');
      // Bots and rooms come on screen again with it.
      ref.invalidate(hermesFailedListReadsProvider);
      return;
    }
    _searchDebounce = Timer(_kSearchDebounce, () {
      if (mounted) setState(() => _query = text);
    });
  }

  @override
  Widget build(BuildContext context) {
    _bindSearch(
      widget.searchController ?? ref.watch(sidebarSearchFieldControllerProvider),
    );
    final searching = _query.isNotEmpty;
    final caps = ref.watch(hermesCapabilitiesProvider).asData?.value;
    final showJobs = hermesJobsOffered(caps);
    final sessionsAsync = ref.watch(hermesSessionsProvider);
    if (OnScreenScope.of(context)) ref.watch(hermesFailedListReadsProvider);
    // One message is enough where nothing could be read: the chats', once it is told.
    final tellFailure =
        !sessionsAsync.hasError ||
        ref
            .watch(hermesListsReturningProvider)
            .contains(hermesSessionsProvider);

    // The sidebar tab host has no Material ancestor; provide a transparent one
    // so InkWell / IconButton / CustomizationTile work inside this tab.
    // Top/bottom insets + the refresh edge offset mirror the Chats tab so the
    // content clears the native sidebar chrome and bottom tab bar.
    final scroll = CustomScrollView(
      controller: _scrollController,
      primary: false,
      physics: platformAlwaysScrollablePhysics(context),
      slivers: [
        SliverToBoxAdapter(
          child: SizedBox(height: sidebarTabContentTopPadding(context)),
        ),
        ...sidebarHistoryHeaderSlivers(context),
        if (searching)
          ..._searchSlivers(context, _query)
        else ...[
          ..._botSlivers(context, tellFailure: tellFailure),
          HermesRoomsSection(
            tellFailure: tellFailure,
            menu: _menuWithoutChats(sessionsAsync),
          ),
          if (showJobs)
            const SliverToBoxAdapter(
              child: HermesJobsLook(child: _ScheduledAgentsTile()),
            ),
          ..._sessionSlivers(context, sessionsAsync, tellFailure: tellFailure),
        ],
        SliverToBoxAdapter(
          child: SizedBox(
            height: sidebarTabContentBottomPadding(
              context,
              includeNativeBottomBar: widget.showBottomNavigationBar,
            ),
          ),
        ),
      ],
    );
    final refreshable = ConduitRefreshIndicator(
      edgeOffset: sidebarRefreshIndicatorEdgeOffset(context),
      onRefresh: () async {
        ConduitHaptics.lightImpact();
        readOffersAgain(ProviderScope.containerOf(context, listen: false));
        if (showJobs) ref.invalidate(hermesJobsProvider);
        ref.invalidate(hermesArchivedSessionsProvider);
        ref.invalidate(hermesBotsProvider);
        ref.invalidate(hermesRoomCapabilitiesProvider);
        ref.invalidate(hermesRoomsProvider);
        ref.invalidate(hermesSessionsProvider);
        await ref.read(hermesSessionsProvider.future);
      },
      child: scroll,
    );
    final primary = PrimaryScrollController(
      controller: _scrollController,
      child: refreshable,
    );
    return Material(
      type: MaterialType.transparency,
      child: SidebarTabScrollbar(
        builder: (child) => context.usesCupertinoChrome
            ? CupertinoScrollbar(controller: _scrollController, child: child)
            : Scrollbar(controller: _scrollController, child: child),
        child: primary,
      ),
    );
  }

  /// The Bot Mode roster, above everything else. Absent entirely on gateways
  /// without Bot Mode, which report no bots.
  List<Widget> _botSlivers(BuildContext context, {required bool tellFailure}) {
    final botsAsync = ref.watch(hermesBotsProvider);
    final service = ref.watch(hermesApiServiceProvider);
    final listed = hermesStillRead(service, botsAsync);
    final failed =
        tellFailure &&
        botsAsync.hasError &&
        !ref
            .watch(hermesListsReturningProvider)
            .contains(hermesBotsProvider);
    final bots = listed ?? const <HermesBot>[];
    if (bots.isEmpty && !failed) return const [];
    final expanded = ref.watch(hermesShowBotsProvider);
    return [
      SliverToBoxAdapter(
        child: _SectionHeader(
          title: AppLocalizations.of(context)!.hermesBotsTitle,
          count: listed?.length,
          expanded: expanded,
          onToggle: () {
            ConduitHaptics.selectionClick();
            ref.read(hermesShowBotsProvider.notifier).toggle();
          },
        ),
      ),
      if (failed)
        SliverToBoxAdapter(
          child: HermesListLoadError(
            key: const ValueKey<String>('hermes-bots-error'),
            error: botsAsync.error,
            reading: _showsReading(hermesBotsProvider, botsAsync),
            message: AppLocalizations.of(context)!.hermesBotsLoadError,
            onRetry: () => askForFailedHermesLists(
              ProviderScope.containerOf(context),
              [hermesBotsProvider],
            ),
          ),
        ),
      if (expanded)
        SliverPadding(
          padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
          sliver: SliverList.builder(
            itemCount: bots.length,
            itemBuilder: (context, index) => HermesBotTile(bot: bots[index]),
          ),
        ),
    ];
  }

  /// Whether [list], which could not be read, says that it is being read again in the
  /// place of why ([hermesListsAskedProvider]).
  bool _showsReading(HermesListProvider list, AsyncValue<Object?> read) =>
      read.isLoading &&
      (!hermesSignedOut(read.error) ||
          ref.watch(hermesListsAskedProvider).contains(list));

  /// Mark All as Read, where [chats] or the rooms have read state.
  /// And Group by Project, where the connection has projects.
  Widget? _menuOver(List<HermesSessionSummary> chats) {
    final service = ref.watch(hermesApiServiceProvider);
    final anyUnread = hermesMarkAllReadOffer(
      chats,
      // A gateway without rooms is not asked for them.
      rooms:
          hermesStillRead(service, ref.watch(hermesRoomCapabilitiesProvider)) ==
              null
          ? const []
          : hermesStillRead(service, ref.watch(hermesRoomsProvider)) ??
                const [],
      seen: ref.watch(hermesRoomSeenProvider),
    );
    final canGroup = service is HermesDesktopApiService && chats.isNotEmpty;
    return anyUnread == null && !canGroup
        ? null
        : _SessionsMenu(anyUnread: anyUnread, canGroup: canGroup);
  }

  /// The menu for the Rooms header, once it is read that no chat is listed whose
  /// header would have it.
  Widget? _menuWithoutChats(AsyncValue<List<HermesSessionSummary>> sessions) {
    final service = ref.watch(hermesApiServiceProvider);
    final listed = hermesStillRead(service, sessions);
    final archived = hermesStillRead(
      service,
      ref.watch(hermesArchivedSessionsProvider),
    );
    if (listed == null || archived == null) return null;
    final showScheduled = ref.watch(
      appSettingsProvider.select((s) => s.hermesShowScheduledSessions),
    );
    return hermesListedSessions([
          ...listed,
          ...archived,
        ], showScheduled: showScheduled).isEmpty
        ? _menuOver(const [])
        : null;
  }

  List<Widget> _sessionSlivers(
    BuildContext context,
    AsyncValue<List<HermesSessionSummary>> sessionsAsync, {
    required bool tellFailure,
  }) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final showScheduled = ref.watch(
      appSettingsProvider.select((s) => s.hermesShowScheduledSessions),
    );
    final projects = ref.watch(hermesProjectsProvider);
    final archivedAsync = ref.watch(hermesArchivedSessionsProvider);
    // A failed refresh keeps the chats it last listed for the connection in
    // use, and says it failed.
    final service = ref.watch(hermesApiServiceProvider);
    final archivedListed = hermesSessionRowsOf(
      service,
      archivedAsync,
      archived: true,
    );
    final archived = hermesListedSessions(
      archivedListed,
      showScheduled: showScheduled,
    );
    // The archived list has its own loading and failure: neither reads as
    // having no archived chats.
    final returning = ref.watch(hermesListsReturningProvider);
    final archivedFailed =
        tellFailure &&
        archivedAsync.hasError &&
        !returning.contains(hermesArchivedSessionsProvider);
    final archivedLoading =
        archivedAsync.isLoading &&
        hermesStillRead(service, archivedAsync) == null;
    List<Widget> rows(List<HermesSessionSummary> listed) {
      final sessions = hermesListedSessions(
        listed,
        showScheduled: showScheduled,
      );
      // Runs left out here rather than by the server, which cannot on
      // every backend: they may be most of what it listed, so the list
      // says so instead of reading as empty.
      final hiddenRuns =
          listed.length -
          sessions.length +
          archivedListed.length -
          archived.length;
      if (sessions.isEmpty &&
          archived.isEmpty &&
          !archivedFailed &&
          hiddenRuns == 0) {
        if (archivedLoading) return _loadingSlivers;
        return [
          SliverToBoxAdapter(
            child: _message(
              theme,
              Icons.smart_toy_outlined,
              l10n.hermesNoConversationsMessage,
              theme.textSecondary,
            ),
          ),
        ];
      }
      final pinned = [
        for (final session in sessions)
          if (session.pinned) session,
      ];
      final recent = [
        for (final session in sessions)
          if (!session.pinned) session,
      ];
      // Over the conversations, or over what there is of them.
      final menu = _menuOver([...sessions, ...archived]);
      return [
        if (pinned.isNotEmpty) ...[
          SliverToBoxAdapter(
            child: _SectionHeader(
              title: l10n.pinned,
              count: pinned.length,
              trailing: recent.isEmpty ? menu : null,
            ),
          ),
          _sessionList(pinned),
        ],
        if (recent.isNotEmpty) ...[
          SliverToBoxAdapter(
            child: _SectionHeader(
              title: l10n.hermesConversationsTitle,
              count: recent.length,
              trailing: menu,
            ),
          ),
          if (projects.tooOld)
            SliverToBoxAdapter(child: _quietLine(l10n.hermesProjectsTooOld)),
          if (ref.read(hermesProjectsProvider.notifier).arrange(recent)
              case (:final unplaced, :final groups)?)
            HermesProjectList(unplaced: unplaced, groups: groups)
          else
            _sessionList(recent),
        ],
        if (hiddenRuns > 0)
          SliverToBoxAdapter(
            child: _HiddenScheduledRuns(
              count: hiddenRuns,
              onShow: () => ref
                  .read(appSettingsProvider.notifier)
                  .setHermesShowScheduledSessions(true),
            ),
          ),
        if (archived.isNotEmpty) ...[
          SliverToBoxAdapter(
            child: _SectionHeader(
              key: const ValueKey<String>('hermes-archived-sessions'),
              title: l10n.archived,
              count: archived.length,
              trailing: sessions.isEmpty ? menu : null,
              expanded: _showArchived,
              onToggle: () {
                ConduitHaptics.selectionClick();
                setState(() => _showArchived = !_showArchived);
              },
            ),
          ),
          if (_showArchived) _sessionList(archived),
        ],
        if (archivedFailed) ...[
          if (archived.isEmpty)
            SliverToBoxAdapter(child: _SectionHeader(title: l10n.archived)),
          SliverToBoxAdapter(
            child: HermesListLoadError(
              key: const ValueKey<String>('hermes-archived-sessions-error'),
              error: archivedAsync.error,
              reading: _showsReading(
                hermesArchivedSessionsProvider,
                archivedAsync,
              ),
              message: l10n.hermesArchivedLoadError,
              onRetry: () => askForFailedHermesLists(
                ProviderScope.containerOf(context),
                [hermesArchivedSessionsProvider],
              ),
            ),
          ),
        ],
      ];
    }

    // The chats' message speaks for the bots and rooms too.
    void readAgain() =>
        askForFailedHermesLists(ProviderScope.containerOf(context));

    // A list that fails to reload keeps the chats of the connection in use,
    // and the archived ones, which are read on their own.
    final kept = hermesSessionRowsOf(service, sessionsAsync);
    if (sessionsAsync.hasError &&
        (kept.isNotEmpty || archivedListed.isNotEmpty)) {
      return [
        if (!returning.contains(hermesSessionsProvider))
          SliverToBoxAdapter(
            child: HermesListLoadError(
              key: const ValueKey<String>('hermes-sessions-error'),
              error: sessionsAsync.error,
              reading: _showsReading(hermesSessionsProvider, sessionsAsync),
              message: l10n.hermesConversationsLoadError,
              onRetry: readAgain,
            ),
          ),
        ...rows(kept),
      ];
    }
    if (sessionsAsync.hasError &&
        _showsReading(hermesSessionsProvider, sessionsAsync)) {
      return _loadingSlivers;
    }
    return sessionsAsync.when(
      // Only to go on with why it could not be read.
      skipLoadingOnReload: sessionsAsync.hasError,
      data: (_) => rows(kept),
      loading: () => _loadingSlivers,
      error: (error, _) => [
        SliverToBoxAdapter(
          child: _message(
            theme,
            Icons.error_outline,
            _errorText(error),
            theme.error,
            error: error,
            onRetry: readAgain,
          ),
        ),
      ],
    );
  }

  /// What a search for [query] found. A search of titles only says so, so it
  /// never reads as the gateway having found nothing.
  List<Widget> _searchSlivers(BuildContext context, String query) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    return ref
        .watch(hermesSessionSearchProvider(query))
        .when(
          data: (found) => [
            if (found.kind != HermesSessionSearchKind.fullText)
              SliverToBoxAdapter(
                child: Padding(
                  key: const ValueKey<String>('hermes-search-titles-only'),
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.md,
                    Spacing.md,
                    Spacing.md,
                    Spacing.xs,
                  ),
                  child: Text(
                    found.kind == HermesSessionSearchKind.titlesNoServerSearch
                        ? l10n.hermesSearchTitlesOnlyNoServerSearch
                        : l10n.hermesSearchTitlesOnlyUnreachable,
                    style: AppTypography.bodySmallStyle.copyWith(
                      color: theme.textSecondary,
                    ),
                  ),
                ),
              ),
            if (found.sessions.isEmpty)
              SliverToBoxAdapter(
                child: _message(
                  theme,
                  Icons.search_off,
                  l10n.noResults,
                  theme.textSecondary,
                ),
              )
            else
              _sessionList(found.sessions),
          ],
          loading: () => _loadingSlivers,
          error: (error, _) => [
            SliverToBoxAdapter(
              child: _message(
                theme,
                Icons.error_outline,
                _errorText(error),
                theme.error,
              ),
            ),
          ],
        );
  }

  static const List<Widget> _loadingSlivers = [
    SliverToBoxAdapter(
      child: Padding(
        padding: EdgeInsets.only(top: 64),
        child: Center(child: AdaptiveProgressIndicator()),
      ),
    ),
  ];

  Widget _quietLine(String text) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: Spacing.md,
      vertical: Spacing.xs,
    ),
    child: Text(
      text,
      style: AppTypography.bodySmallStyle.copyWith(
        color: context.conduitTheme.textSecondary,
      ),
    ),
  );

  Widget _sessionList(List<HermesSessionSummary> sessions) => SliverPadding(
    // The shared conversation tile supplies the 4.0.3 Hermes 8pt row
    // gutter. Keep list padding vertical to avoid doubling that inset
    // only in this tab.
    padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
    sliver: SliverList.builder(
      itemCount: sessions.length,
      itemBuilder: (context, index) =>
          HermesSessionTile(session: sessions[index]),
    ),
  );

  String _errorText(Object error) {
    final l10n = AppLocalizations.of(context)!;
    return hermesListErrorText(
      l10n,
      error,
      name: ref.watch(hermesActiveConnectionNameProvider),
      other: l10n.hermesConversationsLoadError,
    );
  }

  Widget _message(
    ConduitThemeExtension theme,
    IconData icon,
    String text,
    Color color, {
    Object? error,
    VoidCallback? onRetry,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 80, left: 24, right: 24),
      child: Column(
        children: [
          Icon(icon, size: 40, color: color),
          const SizedBox(height: Spacing.md),
          Text(
            text,
            textAlign: TextAlign.center,
            style: AppTypography.bodySmallStyle.copyWith(color: color),
          ),
          if (onRetry != null) ...[
            const SizedBox(height: Spacing.md),
            HermesListRetry(error: error, onPressed: onRetry),
          ],
        ],
      ),
    );
  }
}

class _ScheduledAgentsTile extends ConsumerWidget {
  const _ScheduledAgentsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobsAsync = ref.watch(hermesJobsProvider);
    final jobs = jobsAsync.value;
    final count = jobs?.length;
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final summary = hermesSchedulesSummary(
      jobs,
      failed: jobsAsync.hasError,
    );
    final subtitle = switch (summary.kind) {
      HermesSchedulesSummaryKind.loading => l10n.hermesSchedulesLoading,
      HermesSchedulesSummaryKind.unavailable => l10n.hermesSchedulesUnavailable,
      HermesSchedulesSummaryKind.none => l10n.hermesNoSchedulesYet,
      HermesSchedulesSummaryKind.active => l10n.hermesSchedulesSummary(
        summary.active,
        summary.total,
      ),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.sm,
        Spacing.md,
        Spacing.sm,
        Spacing.xs,
      ),
      child: InkWell(
        key: const ValueKey<String>('hermes-scheduled-agents-tile'),
        onTap: () => showHermesJobsSheet(context),
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.md,
            vertical: Spacing.sm,
          ),
          decoration: BoxDecoration(
            color: theme.surfaceBackground,
            borderRadius: BorderRadius.circular(AppBorderRadius.card),
            border: Border.all(color: theme.cardBorder),
          ),
          child: Row(
            children: [
              SizedBox(
                width: IconSize.xl,
                height: IconSize.xl,
                child: Icon(
                  Icons.event_repeat_rounded,
                  size: IconSize.medium,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(width: Spacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.hermesScheduledAgentsTitle,
                      style: AppTypography.bodyMediumStyle.copyWith(
                        color: theme.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: Spacing.xxs),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.bodySmallStyle.copyWith(
                        color: theme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if (count != null && count > 0) ...[
                const SizedBox(width: Spacing.sm),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Spacing.sm,
                    vertical: Spacing.xxs,
                  ),
                  decoration: BoxDecoration(
                    color: theme.surfaceContainer,
                    borderRadius: BorderRadius.circular(AppBorderRadius.pill),
                  ),
                  child: Text(
                    '$count',
                    style: AppTypography.labelMediumStyle.copyWith(
                      color: theme.textSecondary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
              const SizedBox(width: Spacing.xs),
              Icon(
                Icons.chevron_right_rounded,
                size: IconSize.listItem,
                color: theme.iconSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Says how many scheduled runs the list leaves out, with a button that
/// lists them again.
class _HiddenScheduledRuns extends StatelessWidget {
  const _HiddenScheduledRuns({required this.count, required this.onShow});

  final int count;
  final VoidCallback onShow;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      key: const ValueKey<String>('hermes-hidden-scheduled-runs'),
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.xs,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              l10n.hermesScheduledRunsHidden(count),
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: Spacing.sm),
          AdaptiveButton(
            onPressed: onShow,
            label: l10n.hermesShowScheduledRunsAction,
            style: AdaptiveButtonStyle.tinted,
            size: AdaptiveButtonSize.small,
          ),
        ],
      ),
    );
  }
}

/// The conversations' menu: Mark All as Read, where there is read state, for every
/// room and every session, archived ones too; and Group by Project.
class _SessionsMenu extends ConsumerWidget {
  const _SessionsMenu({required this.anyUnread, required this.canGroup});

  /// Null where there is no read state.
  final bool? anyUnread;
  final bool canGroup;

  static Future<void> _group(
    AppSettingsNotifier settings,
    bool on,
    BuildContext page,
    AppLocalizations l10n,
  ) async {
    try {
      await settings.setHermesGroupByProject(on);
    } on Object {
      if (page.mounted) {
        UiUtils.showMessage(
          page,
          l10n.namedActionFailed(l10n.hermesGroupByProject),
          isError: true,
        );
      }
    }
  }

  static Future<void> _markAllRead(
    HermesMarkAllRead marking,
    BuildContext page,
    AppLocalizations l10n,
  ) async {
    String? failure;
    try {
      final notMarked = await marking.run();
      if (notMarked > 0) failure = l10n.hermesMarkAllReadPartly(notMarked);
    } on Object {
      failure = l10n.hermesSessionUpdateFailed;
    }
    if (failure != null && page.mounted) {
      UiUtils.showMessage(page, failure, isError: true);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    // The open menu, and what it starts, can outlive this button: the list is
    // drawn anew.
    final marking = ref.read(hermesMarkAllReadProvider.notifier);
    final settings = ref.read(appSettingsProvider.notifier);
    final grouped = ref.watch(
      appSettingsProvider.select((s) => s.hermesGroupByProject),
    );
    final page = Navigator.of(context, rootNavigator: true).context;
    return AdaptivePopupMenuButton.widget<String>(
      key: const ValueKey<String>('hermes-sessions-menu'),
      semanticLabel: l10n.more,
      items: [
        if (anyUnread case final anyUnread?)
          AdaptivePopupMenuItem(
            value: 'mark-all-read',
            label: l10n.markAllAsRead,
            enabled: anyUnread && !ref.watch(hermesMarkAllReadProvider),
          ),
        if (canGroup)
          AdaptivePopupMenuItem(
            value: 'group-by-project',
            label: l10n.hermesGroupByProject,
            checked: grouped,
          ),
      ],
      onSelected: (_, item) => unawaited(
        item.value == 'group-by-project'
            ? _group(settings, !grouped, page, l10n)
            : _markAllRead(marking, page, l10n),
      ),
      // As New Folder beside the Chats list's Folders.
      child: SizedBox.square(
        dimension: TouchTarget.minimum,
        child: Icon(
          PlatformUiCapabilities.isIOS
              ? CupertinoIcons.ellipsis
              : Icons.more_horiz,
          size: IconSize.small,
          color: context.conduitTheme.iconSecondary,
        ),
      ),
    );
  }
}

/// Section header with an optional count badge.
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    super.key,
    required this.title,
    this.count,
    this.expanded,
    this.onToggle,
    this.trailing,
  });

  final String title;
  final int? count;

  /// At the header's end, beside what [onToggle] takes.
  final Widget? trailing;

  /// Disclosure state; null renders a plain, non-collapsible header.
  final bool? expanded;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final titleStyle = AppTypography.labelStyle.copyWith(
      color: theme.textSecondary,
      fontWeight: FontWeight.w700,
    );

    final header = Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.md,
        Spacing.md,
        Spacing.sm,
        Spacing.xs,
      ),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                if (expanded != null) ...[
                  Icon(
                    sidebarSectionDisclosureIcon(expanded!),
                    color: theme.iconSecondary,
                    size: IconSize.listItem,
                  ),
                  const SizedBox(width: Spacing.xxs),
                ],
                Flexible(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: titleStyle,
                  ),
                ),
                if (count != null) ...[
                  const SizedBox(width: Spacing.sm),
                  Text(
                    '$count',
                    style: AppTypography.labelMediumStyle.copyWith(
                      color: theme.textSecondary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );

    if (onToggle == null) return header;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onToggle,
      child: header,
    );
  }
}
