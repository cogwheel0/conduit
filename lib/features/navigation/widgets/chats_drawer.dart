import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/platform_scroll_physics.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../shared/services/navigation_service.dart';
import '../../../shared/services/user_friendly_error_handler.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/themed_dialogs.dart';

import 'package:conduit/l10n/app_localizations.dart';

import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/themed_sheets.dart';

import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';

import 'conversation_tile.dart';
import 'create_folder_dialog.dart';
import 'folder_tree_guides.dart';
import 'sidebar_section_header.dart';

import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart';

import 'folder_icon.dart';
import '../providers/conversation_selection_provider.dart';
import '../providers/sidebar_search_providers.dart';
import '../providers/sidebar_tab_scroll_registry.dart';

import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart'
    show archivedChatsScreen, nativeScreenChosenProvider;

import '../../../platform/native_screen_launch.dart' show openSwitchableScreen;

/// Chevron / expand icon for section headers — matches folder row disclosure.
IconData sidebarSectionDisclosureIcon(bool isExpanded) {
  if (Platform.isIOS) {
    return isExpanded
        ? CupertinoIcons.chevron_down
        : CupertinoIcons.chevron_right;
  }
  return isExpanded ? Icons.expand_more : Icons.chevron_right_rounded;
}

class ChatsDrawer extends ConsumerStatefulWidget {
  const ChatsDrawer({super.key});

  @override
  ConsumerState<ChatsDrawer> createState() => _ChatsDrawerState();
}

class _ChatsDrawerState extends ConsumerState<ChatsDrawer>
    with
        AutomaticKeepAliveClientMixin,
        SidebarTabScrollRegistration<ChatsDrawer> {
  @override
  bool get wantKeepAlive => true;
  late final TextEditingController _sidebarSearchController;
  final ScrollController _listController = ScrollController();

  @override
  SidebarTabId get sidebarTabId => SidebarTabId.chats;

  @override
  ScrollController get sidebarScrollController => _listController;
  Timer? _debounce;
  String _query = '';
  bool _isLoadingMoreConversations = false;
  bool _isRefreshingEmptyState = false;

  /// Whether the archived chats are expanded here although they open as a
  /// native screen: that screen could not show, so the tap expanded them.
  bool _archivedExpandedInstead = false;

  /// The Archived row's tap is still opening the native screen, or it is up.
  bool _archivedScreenRequested = false;
  bool _hasVisiblePaginatedRows = false;
  RefreshIndicatorStatus? _refreshStatus;
  Timer? _refreshDoneHideTimer;

  @override
  void initState() {
    super.initState();
    _listController.addListener(_onListScrolled);
    _sidebarSearchController = ref.read(sidebarSearchFieldControllerProvider);
    _sidebarSearchController.addListener(_onSearchChanged);
  }

  Future<void> _refreshChats() async {
    try {
      if (_query.trim().isEmpty) {
        // Refresh main conversations list. The database stream delivers rows.
        try {
          await ref
              .read(conversationsProvider.notifier)
              .refresh(includeFolders: true);
        } catch (_) {}
      } else {
        // Refresh server-side search results and keep the local cache warm.
        refreshConversationsCache(ref, includeFolders: true);
        ref.invalidate(serverSearchProvider(_query));
        try {
          await ref.read(serverSearchProvider(_query).future);
        } catch (_) {}
      }

      // Await folders as well so the list stabilizes
      try {
        await ref.read(foldersProvider.future);
      } catch (_) {}
    } catch (_) {}
  }

  Future<void> _refreshEmptyStateChats() async {
    if (_isRefreshingEmptyState) return;
    setState(() => _isRefreshingEmptyState = true);
    try {
      await _refreshChats();
    } finally {
      if (mounted) {
        setState(() => _isRefreshingEmptyState = false);
      }
    }
  }

  void _onListScrolled() {
    unawaited(_maybeLoadMoreConversations());
  }

  void _queuePaginationCheck() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_maybeLoadMoreConversations());
    });
  }

  void _queueArchivedVisibilitySync(bool visible) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _query.isNotEmpty) return;
      // The native Archived screen pages archived chats into this shared
      // list, and what it hands back is looked up there once it has gone:
      // the list is the screen's until its request has finished, which
      // puts the drawer's own choice back.
      if (_archivedScreenRequested) return;
      final notifier = ref.read(conversationsProvider.notifier);
      if (notifier.archivedChatsVisible() == visible) return;
      unawaited(notifier.setArchivedChatsVisible(visible));
    });
  }

  Future<void> _maybeLoadMoreConversations() async {
    await _loadMoreConversations(automatic: true);
  }

  Future<void> _loadMoreConversations({bool automatic = false}) async {
    if (!mounted ||
        _query.isNotEmpty ||
        _isLoadingMoreConversations ||
        (automatic && !_hasVisiblePaginatedRows)) {
      return;
    }
    if (automatic && !_listController.hasClients) {
      return;
    }

    final conversationsAsync = ref.read(conversationsProvider);
    if (!conversationsAsync.hasValue || conversationsAsync.isLoading) {
      return;
    }

    final notifier = ref.read(conversationsProvider.notifier);
    if (!notifier.hasMoreRegularChats() ||
        notifier.isLoadingMoreRegularChats()) {
      return;
    }
    if (automatic) {
      final position = _listController.position;
      final distanceToBottom = position.maxScrollExtent - position.pixels;
      final shouldLoadMore =
          position.maxScrollExtent <= 0 || distanceToBottom <= 240;
      if (!shouldLoadMore) {
        return;
      }
    }

    setState(() => _isLoadingMoreConversations = true);
    try {
      await notifier.loadMore();
    } catch (_) {
      // The provider logs and preserves the current drawer state on failures.
    } finally {
      if (mounted) {
        setState(() => _isLoadingMoreConversations = false);
      }
    }
  }

  // Build a lazily-constructed sliver list of conversation tiles.
  Widget _conversationsSliver(
    List<dynamic> items, {
    List<bool> ancestorHasMoreSiblings = const <bool>[],
    bool foldersEnabled = false,
    List<Folder> folders = const <Folder>[],
    bool showPinnedIndicator = true,
  }) {
    return SliverList(
      delegate: SliverChildBuilderDelegate(
        (context, index) => _buildTileFor(
          items[index],
          ancestorHasMoreSiblings: ancestorHasMoreSiblings,
          showHierarchyBranch: ancestorHasMoreSiblings.isNotEmpty,
          hasMoreSiblings: index < items.length - 1,
          foldersEnabled: foldersEnabled,
          folders: folders,
          showPinnedIndicator: showPinnedIndicator,
        ),
        childCount: items.length,
      ),
    );
  }

  // Legacy helper removed: drawer now uses slivers with lazy delegates.

  Widget _buildRefreshableScrollableSlivers({required List<Widget> slivers}) {
    final refreshStatus = _refreshStatus;
    final usesCupertinoChrome = context.usesCupertinoChrome;
    final showRefreshSlot =
        refreshStatus != null &&
        refreshStatus != RefreshIndicatorStatus.canceled;
    final motionDuration = context.motionDuration(
      const Duration(milliseconds: 180),
    );
    final refreshIndicator = switch (refreshStatus) {
      RefreshIndicatorStatus.drag || RefreshIndicatorStatus.armed => Icon(
        usesCupertinoChrome
            ? CupertinoIcons.arrow_down
            : Icons.arrow_downward_rounded,
        key: const ValueKey<String>('chats-refresh-pull'),
        size: IconSize.sm,
        color: context.conduitTheme.textSecondary,
      ),
      RefreshIndicatorStatus.snap || RefreshIndicatorStatus.refresh => SizedBox(
        key: const ValueKey<String>('chats-refresh-progress'),
        width: IconSize.sm,
        height: IconSize.sm,
        child: Semantics(
          label: MaterialLocalizations.of(context)
              .refreshIndicatorSemanticLabel,
          child: usesCupertinoChrome
              ? CupertinoActivityIndicator(
                  radius: IconSize.sm / 2,
                  color: context.conduitTheme.loadingIndicator,
                )
              : AdaptiveProgressIndicator(
                  strokeWidth: 2,
                  color: context.conduitTheme.loadingIndicator,
                ),
        ),
      ),
      RefreshIndicatorStatus.done => Icon(
        usesCupertinoChrome ? CupertinoIcons.check_mark : Icons.check_rounded,
        key: const ValueKey<String>('chats-refresh-done'),
        size: IconSize.sm,
        color: context.conduitTheme.loadingIndicator,
      ),
      RefreshIndicatorStatus.canceled || null => const SizedBox.shrink(
        key: ValueKey<String>('chats-refresh-idle'),
      ),
    };

    // Reserve a compact gutter while pulling/refreshing so progress sits in
    // the list flow instead of painting over the first conversation tile.
    // Bottom inset keeps the last row clear of the native bottom tab bar.
    final paddedSlivers = <Widget>[
      SliverToBoxAdapter(
        child: AnimatedContainer(
          key: const ValueKey<String>('chats-refresh-slot'),
          duration: motionDuration,
          curve: Curves.easeOutCubic,
          height:
              sidebarTabContentTopPadding(context) +
              (showRefreshSlot ? Spacing.xl : 0),
          alignment: Alignment.bottomCenter,
          padding: EdgeInsets.only(bottom: showRefreshSlot ? Spacing.sm : 0),
          child: AnimatedSwitcher(
            duration: motionDuration,
            switchInCurve: Curves.easeOut,
            switchOutCurve: Curves.easeIn,
            transitionBuilder: (child, animation) => FadeTransition(
              opacity: animation,
              child: ScaleTransition(
                scale: Tween<double>(begin: 0.86, end: 1).animate(animation),
                child: child,
              ),
            ),
            child: refreshIndicator,
          ),
        ),
      ),
      ...sidebarHistoryHeaderSlivers(context),
      ...slivers,
      // Bottom padding for the tab bar and a little breathing room.
      SliverToBoxAdapter(
        child: SizedBox(height: sidebarTabContentBottomPadding(context)),
      ),
    ];

    final scroll = CustomScrollView(
      key: const PageStorageKey<String>('chats_drawer_scroll'),
      controller: _listController,
      physics: platformAlwaysScrollablePhysics(context),
      slivers: paddedSlivers,
    );

    final refreshableScroll = PrimaryScrollController(
      controller: _listController,
      child: RefreshIndicator.noSpinner(
        onRefresh: () {
          ConduitHaptics.lightImpact();
          return _refreshChats();
        },
        onStatusChange: _handleRefreshStatusChange,
        child: scroll,
      ),
    );

    return SidebarTabScrollbar(
      builder: (child) => Platform.isIOS
          ? CupertinoScrollbar(controller: _listController, child: child)
          : Scrollbar(controller: _listController, child: child),
      child: refreshableScroll,
    );
  }

  void _handleRefreshStatusChange(RefreshIndicatorStatus? status) {
    if (!mounted || _refreshStatus == status) return;
    _refreshDoneHideTimer?.cancel();
    setState(() => _refreshStatus = status);
    if (status != RefreshIndicatorStatus.done) return;

    final hideDelay = context.motionDuration(const Duration(milliseconds: 450));
    _refreshDoneHideTimer = Timer(hideDelay, () {
      if (!mounted || _refreshStatus != RefreshIndicatorStatus.done) return;
      setState(() => _refreshStatus = null);
    });
  }

  Widget _buildPaginationFooter() {
    final theme = context.conduitTheme;
    final showSpinner = _isLoadingMoreConversations;
    final showManualLoadMore = !showSpinner && !_hasVisiblePaginatedRows;

    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
        child: Center(
          child: showSpinner
              ? SizedBox(
                  width: IconSize.sm,
                  height: IconSize.sm,
                  child: AdaptiveProgressIndicator(
                    strokeWidth: 2,
                    color: theme.loadingIndicator,
                  ),
                )
              : showManualLoadMore
              ? ConduitButton(
                  key: const ValueKey<String>('chats-load-more'),
                  text: AppLocalizations.of(context)!.workspaceLoadMore,
                  onPressed: () => unawaited(_loadMoreConversations()),
                  isSecondary: true,
                  isCompact: true,
                )
              : const SizedBox(height: Spacing.md),
        ),
      ),
    );
  }

  Widget _buildArchivedPaginationFooter() {
    final theme = context.conduitTheme;
    final notifier = ref.read(conversationsProvider.notifier);
    final showSpinner = notifier.isLoadingMoreArchivedChats();
    final l10n = AppLocalizations.of(context)!;

    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
        child: Center(
          child: showSpinner
              ? SizedBox(
                  width: IconSize.sm,
                  height: IconSize.sm,
                  child: AdaptiveProgressIndicator(
                    strokeWidth: 2,
                    color: theme.loadingIndicator,
                  ),
                )
              : ConduitButton(
                  key: const ValueKey<String>('chats-archived-load-more'),
                  text: '${l10n.workspaceLoadMore}: ${l10n.archived}',
                  onPressed: () => unawaited(notifier.loadMoreArchived()),
                  isSecondary: true,
                  isCompact: true,
                ),
        ),
      ),
    );
  }

  Widget _buildEmptyState(String message) {
    final theme = context.conduitTheme;
    final refreshLabel = MaterialLocalizations.of(context)
        .refreshIndicatorSemanticLabel;
    return Center(
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                message,
                style: AppTypography.bodyMediumStyle.copyWith(
                  color: theme.textSecondary,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: Spacing.md),
              ConduitButton(
                text: refreshLabel,
                icon: Platform.isIOS ? CupertinoIcons.refresh : Icons.refresh,
                onPressed: () => unawaited(_refreshEmptyStateChats()),
                isSecondary: true,
                isCompact: true,
                isLoading: _isRefreshingEmptyState,
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _refreshDoneHideTimer?.cancel();
    _listController.removeListener(_onListScrolled);
    _sidebarSearchController.removeListener(_onSearchChanged);
    _listController.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    _debounce?.cancel();
    final query = _sidebarSearchController.text.trim();
    if (query.isEmpty) {
      if (mounted && _query.isNotEmpty) {
        setState(() => _query = '');
      }
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      setState(() => _query = query);
    });
  }

  /// Shows or hides a folder's contents on this device only. Opening one for
  /// the user, after a new subfolder or a move, stays here, as on the web.
  void _setFolderExpanded(String folderId, bool isExpanded) {
    final current = {...ref.read(expandedFoldersProvider)};
    current[folderId] = isExpanded;
    ref.read(expandedFoldersProvider.notifier).set(current);
  }

  /// The user opened or closed a folder: shown at once, and kept on the
  /// server for the next launch and other clients.
  void _toggleFolderExpanded(String folderId, bool isExpanded) {
    _setFolderExpanded(folderId, isExpanded);
    unawaited(
      ref
          .read(foldersProvider.notifier)
          .saveFolderExpanded(folderId, isExpanded),
    );
  }

  void _openFolderPage(String folderId) {
    if (NavigationService.currentFolderId == folderId) {
      return;
    }

    ConduitHaptics.selectionClick();
    ref.read(pendingFolderIdProvider.notifier).clear();
    NavigationService.router.goNamed(
      RouteNames.folder,
      pathParameters: {'id': folderId},
    );

    if (mounted) {
      closeSidebarDrawerIfOverlay(context);
    }
  }

  String? _normalizeParentId(String? parentId) {
    if (parentId == null || parentId.isEmpty) {
      return null;
    }
    return parentId;
  }

  bool _hasVisibleFolderConversationRows({
    required List<Folder> folders,
    required Set<String> folderIdsWithConversations,
    required Map<String, bool> expandedFolders,
  }) {
    if (folderIdsWithConversations.isEmpty) return false;

    final foldersById = <String, Folder>{
      for (final folder in folders) folder.id: folder,
    };
    for (final folderId in folderIdsWithConversations) {
      final startingFolder = foldersById[folderId];
      if (startingFolder == null) continue;
      var folder = startingFolder;

      final visitedFolderIds = <String>{};
      var branchIsVisible = true;
      while (true) {
        if (!visitedFolderIds.add(folder.id) ||
            !(expandedFolders[folder.id] ?? folder.isExpanded)) {
          branchIsVisible = false;
          break;
        }

        final parentId = _normalizeParentId(folder.parentId);
        if (parentId == null || !foldersById.containsKey(parentId)) {
          break;
        }
        folder = foldersById[parentId]!;
      }

      if (branchIsVisible) return true;
    }
    return false;
  }

  List<Widget> _buildFolderSectionSlivers({
    required List<Folder> folders,
    Map<String, List<dynamic>> folderConversationFallbacks =
        const <String, List<dynamic>>{},
    bool fetchFromServerForFolders = true,
  }) {
    final foldersById = <String, Folder>{
      for (final folder in folders) folder.id: folder,
    };

    final childFoldersByParentId = <String?, List<Folder>>{};
    for (final folder in folders) {
      final parentId = _normalizeParentId(folder.parentId);
      final resolvedParentId =
          parentId != null && foldersById.containsKey(parentId)
          ? parentId
          : null;
      childFoldersByParentId
          .putIfAbsent(resolvedParentId, () => <Folder>[])
          .add(folder);
    }

    for (final childFolders in childFoldersByParentId.values) {
      childFolders.sort(
        (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      );
    }

    final rootFolders = childFoldersByParentId[null] ?? const <Folder>[];
    final slivers = <Widget>[];

    for (var rootIndex = 0; rootIndex < rootFolders.length; rootIndex++) {
      final folder = rootFolders[rootIndex];
      slivers.addAll(
        _buildFolderBranchSlivers(
          folder: folder,
          allFolders: folders,
          childFoldersByParentId: childFoldersByParentId,
          folderConversationFallbacks: folderConversationFallbacks,
          fetchFromServerForFolders: fetchFromServerForFolders,
          depth: 0,
          hasMoreSiblings: rootIndex < rootFolders.length - 1,
        ),
      );
    }

    return slivers;
  }

  List<Widget> _buildFolderBranchSlivers({
    required Folder folder,
    required List<Folder> allFolders,
    required Map<String?, List<Folder>> childFoldersByParentId,
    Map<String, List<dynamic>> folderConversationFallbacks =
        const <String, List<dynamic>>{},
    bool fetchFromServerForFolders = true,
    required int depth,
    required bool hasMoreSiblings,
    List<bool> ancestorHasMoreSiblings = const <bool>[],
    Set<String> visitedFolderIds = const <String>{},
    bool suppressTrailingConversationGap = false,
  }) {
    if (visitedFolderIds.contains(folder.id)) {
      return const <Widget>[];
    }

    final nextVisitedFolderIds = {...visitedFolderIds, folder.id};
    final childFolders = childFoldersByParentId[folder.id] ?? const <Folder>[];
    final isExpanded =
        ref.watch(expandedFoldersProvider)[folder.id] ?? folder.isExpanded;
    final fallbackConversations =
        folderConversationFallbacks[folder.id] ?? const <dynamic>[];
    final placeholderConversations = fallbackConversations.isNotEmpty
        ? fallbackConversations
        : _placeholderConversationsForFolder(folder);
    final folderConversationsAsync = !fetchFromServerForFolders || !isExpanded
        ? null
        : ref.watch(folderConversationSummariesProvider(folder.id));
    final conversations =
        folderConversationsAsync?.maybeWhen(
          data: (loadedConversations) => loadedConversations.isNotEmpty
              ? loadedConversations
              : placeholderConversations,
          orElse: () => placeholderConversations,
        ) ??
        placeholderConversations;
    final isFolderLoading =
        fetchFromServerForFolders &&
        (folderConversationsAsync?.isLoading == true);
    final nextAncestorHasMoreSiblings = [
      ...ancestorHasMoreSiblings,
      hasMoreSiblings,
    ];
    final folderHeaderSliver = SliverToBoxAdapter(
      child: _buildFolderHeader(
        folder: folder,
        allFolders: allFolders,
        depth: depth,
        hasMoreSiblings: hasMoreSiblings,
        ancestorHasMoreSiblings: ancestorHasMoreSiblings,
      ),
    );
    final slivers = <Widget>[folderHeaderSliver];

    final hasExpandableContent =
        childFolders.isNotEmpty || conversations.isNotEmpty || isFolderLoading;
    if (!isExpanded || !hasExpandableContent) {
      slivers.add(
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)),
      );
      return slivers;
    }

    slivers.add(const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)));

    final hasTrailingChildContent = isFolderLoading || conversations.isNotEmpty;
    for (var index = 0; index < childFolders.length; index++) {
      final childFolder = childFolders[index];
      final isLastChildFolder = index == childFolders.length - 1;
      slivers.addAll(
        _buildFolderBranchSlivers(
          folder: childFolder,
          allFolders: allFolders,
          childFoldersByParentId: childFoldersByParentId,
          folderConversationFallbacks: folderConversationFallbacks,
          fetchFromServerForFolders: fetchFromServerForFolders,
          depth: depth + 1,
          hasMoreSiblings:
              index < childFolders.length - 1 || hasTrailingChildContent,
          ancestorHasMoreSiblings: nextAncestorHasMoreSiblings,
          visitedFolderIds: nextVisitedFolderIds,
          suppressTrailingConversationGap:
              isLastChildFolder && hasTrailingChildContent,
        ),
      );
    }

    if (childFolders.isNotEmpty && hasTrailingChildContent) {
      slivers.add(
        SliverToBoxAdapter(
          child: FolderTreeIntergroupGap(
            ancestorHasMoreSiblings: nextAncestorHasMoreSiblings,
            guideInset: kConversationTileHorizontalGutter,
          ),
        ),
      );
    }

    if (isFolderLoading && conversations.isEmpty) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.only(
            left:
                (nextAncestorHasMoreSiblings.length + 1) *
                FolderTreeHierarchyNode.segmentWidth,
          ),
          sliver: const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: Spacing.sm),
              child: Center(
                child: SizedBox(
                  width: IconSize.sm,
                  height: IconSize.sm,
                  child: AdaptiveProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          ),
        ),
      );
    } else if (conversations.isNotEmpty) {
      slivers.add(
        _conversationsSliver(
          conversations,
          ancestorHasMoreSiblings: nextAncestorHasMoreSiblings,
          foldersEnabled: true,
          folders: allFolders,
        ),
      );
      if (!suppressTrailingConversationGap) {
        slivers.add(
          const SliverToBoxAdapter(child: SizedBox(height: Spacing.sm)),
        );
      }
    }

    return slivers;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return _buildConversationList(context);
  }

  Widget _buildConversationList(BuildContext context) {
    final theme = context.conduitTheme;
    _hasVisiblePaginatedRows = false;

    if (_query.isEmpty) {
      final conversationsAsync = ref.watch(conversationsProvider);
      return conversationsAsync.when(
        // Pagination (loadMore/loadMoreArchived/setArchivedChatsVisible) bumps
        // a tick dependency that re-runs the whole Conversations build, which
        // reports as a loading-with-previous-value reload. Keep the previous
        // rows on screen during that reload instead of replacing the entire
        // drawer with a spinner and tearing down scroll state; the loading
        // branch below still renders for the true first load, which has no
        // previous value. (skipLoadingOnRefresh already defaults to true for
        // pull-to-refresh style invalidations.)
        skipLoadingOnReload: true,
        data: (items) {
          final list = items;
          final conversationsNotifier = ref.read(
            conversationsProvider.notifier,
          );
          final hasMoreRegularChats =
              conversationsNotifier.hasMoreRegularChats() ||
              _isLoadingMoreConversations;
          final foldersEnabled = ref.watch(foldersAvailableProvider);
          final foldersState = ref.watch(foldersProvider);
          final folders = foldersState.maybeWhen(
            data: (folders) => folders,
            orElse: () => const <Folder>[],
          );
          final hasVisibleFolders = foldersEnabled && folders.isNotEmpty;
          final providerArchivedCount = conversationsNotifier
              .archivedChatCount();

          if (list.isEmpty &&
              !hasVisibleFolders &&
              providerArchivedCount == 0) {
            return sidebarHistoryStateBelowHeader(
              context,
              _buildEmptyState(
                AppLocalizations.of(context)!.noConversationsYet,
              ),
            );
          }

          // Build sections
          final pinned = list.where((c) => c.pinned == true).toList();

          // Determine which folder IDs actually exist from the API
          final availableFolderIds = folders.map((f) => f.id).toSet();

          // Conversations that reference a non-existent/unknown folder should not disappear.
          // Treat those as regular until the folders list is available and contains the ID.
          final regular = list.where((c) {
            final hasFolder = (c.folderId != null && c.folderId!.isNotEmpty);
            final folderKnown =
                hasFolder && availableFolderIds.contains(c.folderId);
            return c.pinned != true &&
                c.archived != true &&
                (!hasFolder || !folderKnown);
          }).toList();
          final foldered = list.where((c) {
            final hasFolder = (c.folderId != null && c.folderId!.isNotEmpty);
            return c.pinned != true &&
                c.archived != true &&
                hasFolder &&
                availableFolderIds.contains(c.folderId);
          }).toList();
          final folderConversationFallbacks = <String, List<dynamic>>{};
          for (final conversation in foldered) {
            final folderId = conversation.folderId;
            if (folderId != null && folderId.isNotEmpty) {
              folderConversationFallbacks
                  .putIfAbsent(folderId, () => <dynamic>[])
                  .add(conversation);
            }
          }

          final archived = list
              .where((c) => c.pinned != true && c.archived == true)
              .toList();

          final showPinned = ref.watch(showPinnedProvider);
          final showFolders = ref.watch(showFoldersProvider);
          final showRecent = ref.watch(showRecentProvider);
          final showArchived = _archivedShownHere();
          if (showArchived != conversationsNotifier.archivedChatsVisible()) {
            _queueArchivedVisibilitySync(showArchived);
          }
          final archivedCount = providerArchivedCount > archived.length
              ? providerArchivedCount
              : archived.length;
          final hasMoreArchivedChats = conversationsNotifier
              .hasMoreArchivedChats();
          final isLoadingMoreArchivedChats = conversationsNotifier
              .isLoadingMoreArchivedChats();
          final expandedFolders = showFolders && foldersEnabled
              ? ref.watch(expandedFoldersProvider)
              : const <String, bool>{};
          _hasVisiblePaginatedRows =
              (showRecent && regular.isNotEmpty) ||
              (showFolders &&
                  foldersEnabled &&
                  _hasVisibleFolderConversationRows(
                    folders: folders,
                    folderIdsWithConversations: <String>{
                      ...folderConversationFallbacks.keys,
                      for (final folder in folders)
                        if (folder.conversationIds.isNotEmpty) folder.id,
                    },
                    expandedFolders: expandedFolders,
                  ));

          final sections = _SectionSequence(context);
          final slivers = <Widget>[
            ..._pinnedSectionSlivers(
              pinned,
              sections: sections,
              showPinned: showPinned,
              foldersEnabled: foldersEnabled,
              folders: folders,
            ),
            // The Folders header stays while there are none, so New Folder
            // is always at hand; it collapses only once it has folders.
            if (foldersEnabled) ...[
              SliverToBoxAdapter(
                child: _buildFoldersSectionHeader(
                  isFirst: sections.next(),
                  collapsible: hasVisibleFolders,
                ),
              ),
              if (showFolders && hasVisibleFolders)
                ...foldersState.when(
                  data: (folders) => _buildFolderSectionSlivers(
                    folders: folders,
                    folderConversationFallbacks: folderConversationFallbacks,
                  ),
                  loading: () => [
                    const SliverToBoxAdapter(child: SizedBox.shrink()),
                  ],
                  error: (e, st) => [
                    const SliverToBoxAdapter(child: SizedBox.shrink()),
                  ],
                ),
            ],
            ..._recentSectionSlivers(
              regular,
              sections: sections,
              showRecent: showRecent,
              foldersEnabled: foldersEnabled,
              folders: folders,
            ),

            if (archivedCount > 0) ...[
              const SliverToBoxAdapter(
                child: SizedBox(height: kSidebarSectionTopSpacing),
              ),
              SliverPadding(
                padding: const EdgeInsets.symmetric(
                  horizontal: kConversationTileHorizontalGutter,
                ),
                sliver: SliverToBoxAdapter(
                  child: _buildArchivedHeader(
                    archivedCount,
                    opensScreen: true,
                  ),
                ),
              ),
              if (showArchived) ...[
                if (archived.isNotEmpty) ...[
                  const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)),
                  _conversationsSliver(
                    archived,
                    foldersEnabled: foldersEnabled,
                    folders: folders,
                  ),
                ],
                if (isLoadingMoreArchivedChats || hasMoreArchivedChats)
                  _buildArchivedPaginationFooter(),
              ],
            ],
            if (hasMoreRegularChats) _buildPaginationFooter(),
          ];
          if (hasMoreRegularChats && _hasVisiblePaginatedRows) {
            _queuePaginationCheck();
          }
          return _buildRefreshableScrollableSlivers(slivers: slivers);
        },
        loading: () => sidebarHistoryStateBelowHeader(
          context,
          const Center(child: AdaptiveProgressIndicator(strokeWidth: 2.0)),
        ),
        error: (e, _) => sidebarHistoryStateBelowHeader(
          context,
          Center(
            child: Padding(
              padding: const EdgeInsets.all(Spacing.md),
              child: Text(
                AppLocalizations.of(context)!.failedToLoadChats,
                style: AppTypography.bodyMediumStyle.copyWith(
                  color: theme.textSecondary,
                ),
              ),
            ),
          ),
        ),
      );
    }

    // Server-backed search
    final searchAsync = ref.watch(serverSearchProvider(_query));
    return searchAsync.when(
      data: (list) {
        if (list.isEmpty) {
          return sidebarHistoryStateBelowHeader(
            context,
            _buildEmptyState(AppLocalizations.of(context)!.noResults),
          );
        }

        final pinned = list.where((c) => c.pinned == true).toList();

        // For search results, apply the same folder safety logic
        final foldersEnabled = ref.watch(foldersAvailableProvider);
        final foldersState = ref.watch(foldersProvider);
        final folders = foldersState.maybeWhen(
          data: (folders) => folders,
          orElse: () => const <Folder>[],
        );
        final availableFolderIds = folders.map((f) => f.id).toSet();

        final regular = list.where((c) {
          final hasFolder = (c.folderId != null && c.folderId!.isNotEmpty);
          final folderKnown =
              hasFolder && availableFolderIds.contains(c.folderId);
          return c.pinned != true &&
              c.archived != true &&
              (!hasFolder || !folderKnown);
        }).toList();

        final foldered = list.where((c) {
          final hasFolder = (c.folderId != null && c.folderId!.isNotEmpty);
          return c.pinned != true &&
              c.archived != true &&
              hasFolder &&
              availableFolderIds.contains(c.folderId);
        }).toList();
        final folderSearchResults = <String, List<dynamic>>{};
        for (final conversation in foldered) {
          final folderId = conversation.folderId;
          if (folderId != null && folderId.isNotEmpty) {
            folderSearchResults
                .putIfAbsent(folderId, () => <dynamic>[])
                .add(conversation);
          }
        }

        final archived = list
            .where((c) => c.pinned != true && c.archived == true)
            .toList();

        final showPinned = ref.watch(showPinnedProvider);
        final showFolders = ref.watch(showFoldersProvider);
        final showRecent = ref.watch(showRecentProvider);
        final hasVisibleFolders = foldersEnabled && folders.isNotEmpty;

        final sections = _SectionSequence(context);
        final slivers = <Widget>[
          ..._pinnedSectionSlivers(
            pinned,
            sections: sections,
            showPinned: showPinned,
            foldersEnabled: foldersEnabled,
            folders: folders,
          ),
          if (foldersEnabled) ...[
            SliverToBoxAdapter(
              child: _buildFoldersSectionHeader(
                isFirst: sections.next(),
                collapsible: hasVisibleFolders,
              ),
            ),
            if (showFolders && hasVisibleFolders)
              ...foldersState.when(
                data: (folders) => _buildFolderSectionSlivers(
                  folders: folders,
                  folderConversationFallbacks: folderSearchResults,
                  fetchFromServerForFolders: false,
                ),
                loading: () => <Widget>[
                  const SliverToBoxAdapter(child: SizedBox.shrink()),
                ],
                error: (e, st) => <Widget>[
                  const SliverToBoxAdapter(child: SizedBox.shrink()),
                ],
              ),
          ],
          ..._recentSectionSlivers(
            regular,
            sections: sections,
            showRecent: showRecent,
            foldersEnabled: foldersEnabled,
            folders: folders,
          ),
        ];

        if (archived.isNotEmpty) {
          slivers.addAll([
            const SliverToBoxAdapter(
              child: SizedBox(height: kSidebarSectionTopSpacing),
            ),
            SliverPadding(
              padding: const EdgeInsets.symmetric(
                horizontal: kConversationTileHorizontalGutter,
              ),
              sliver: SliverToBoxAdapter(
                child: _buildArchivedHeader(archived.length),
              ),
            ),
          ]);
          if (ref.watch(showArchivedProvider)) {
            slivers.add(
              const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)),
            );
            slivers.add(
              _conversationsSliver(
                archived,
                foldersEnabled: foldersEnabled,
                folders: folders,
              ),
            );
          }
        }

        return _buildRefreshableScrollableSlivers(slivers: slivers);
      },
      loading: () => sidebarHistoryStateBelowHeader(
        context,
        const Center(child: AdaptiveProgressIndicator(strokeWidth: 2.0)),
      ),
      error: (e, _) => sidebarHistoryStateBelowHeader(
        context,
        Center(
          child: Padding(
            padding: const EdgeInsets.all(Spacing.md),
            child: Text(
              'Search failed',
              style: AppTypography.bodyMediumStyle.copyWith(
                color: context.sidebarTheme.foreground.withValues(alpha: 0.7),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The Pinned section: its header and, while open, its chats. Rows leave
  /// out the pin glyph, which the header already says.
  List<Widget> _pinnedSectionSlivers(
    List<Conversation> pinned, {
    required _SectionSequence sections,
    required bool showPinned,
    required bool foldersEnabled,
    required List<Folder> folders,
  }) {
    if (pinned.isEmpty) return const <Widget>[];
    return [
      SliverToBoxAdapter(
        child: SidebarSectionHeader(
          key: const ValueKey<String>('chats-section-pinned'),
          title: AppLocalizations.of(context)!.pinned,
          isFirst: sections.next(),
          isExpanded: showPinned,
          onToggle: () => ref.read(showPinnedProvider.notifier).toggle(),
        ),
      ),
      if (showPinned)
        _conversationsSliver(
          pinned,
          foldersEnabled: foldersEnabled,
          folders: folders,
          showPinnedIndicator: false,
        ),
    ];
  }

  /// Chats outside Pinned and Folders, under one Recent header that
  /// collapses them.
  List<Widget> _recentSectionSlivers(
    List<Conversation> conversations, {
    required _SectionSequence sections,
    required bool showRecent,
    required bool foldersEnabled,
    required List<Folder> folders,
  }) {
    if (conversations.isEmpty) return const <Widget>[];
    return [
      SliverToBoxAdapter(
        child: SidebarSectionHeader(
          key: const ValueKey<String>('chats-section-recent'),
          title: AppLocalizations.of(context)!.recent,
          isFirst: sections.next(),
          isExpanded: showRecent,
          onToggle: () => ref.read(showRecentProvider.notifier).toggle(),
        ),
      ),
      if (showRecent)
        _conversationsSliver(
          conversations,
          foldersEnabled: foldersEnabled,
          folders: folders,
        ),
    ];
  }

  /// Header of the Folders section, with New Folder at its trailing end.
  /// With no folders yet it has nothing to collapse, so it shows no chevron.
  Widget _buildFoldersSectionHeader({
    required bool isFirst,
    required bool collapsible,
  }) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    return SidebarSectionHeader(
      key: const ValueKey<String>('chats-section-folders'),
      title: l10n.folders,
      isFirst: isFirst,
      isExpanded: collapsible ? ref.watch(showFoldersProvider) : null,
      onToggle: collapsible
          ? () => ref.read(showFoldersProvider.notifier).toggle()
          : null,
      chevronKey: const ValueKey<String>('folders-section-leading'),
      trailing: ConduitIconButton(
        tooltip: l10n.newFolder,
        icon: Platform.isIOS
            ? CupertinoIcons.folder_badge_plus
            : Icons.create_new_folder_outlined,
        iconColor: theme.iconSecondary,
        isCompact: true,
        onPressed: () =>
            CreateFolderDialog.show(context, ref, onError: _showDrawerError),
      ),
    );
  }

  Widget _buildFolderHeader({
    required Folder folder,
    required List<Folder> allFolders,
    required int depth,
    required bool hasMoreSiblings,
    required List<bool> ancestorHasMoreSiblings,
  }) {
    final folderId = folder.id;
    final name = folder.name;
    final theme = context.conduitTheme;
    final routeListenable = NavigationService.router.routeInformationProvider;

    return ValueListenableBuilder<RouteInformation>(
      valueListenable: routeListenable,
      builder: (context, routeInformation, child) {
        final expandedMap = ref.watch(expandedFoldersProvider);
        final isExpanded = expandedMap[folderId] ?? folder.isExpanded;
        final isCurrentFolder = NavigationService.currentFolderId == folderId;

        final rowContent = ChatStyleSidebarTile(
          key: ValueKey<String>('folder-open-$folderId'),
          surfaceKey: ValueKey<String>('folder-surface-$folderId'),
          selected: isCurrentFolder,
          tintKey: ValueKey<String>('folder-active-tint-$folderId'),
          pressedKey: ValueKey<String>('folder-pressed-tint-$folderId'),
          onTap: () => _openFolderPage(folderId),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: TouchTarget.listItem),
            child: Padding(
              // The folder symbol starts where chat titles do.
              padding: const EdgeInsets.symmetric(
                horizontal: kSidebarRowHorizontalPadding,
                vertical: Spacing.xxs,
              ),
              child: Row(
                children: [
                  FolderIconGlyph(
                    key: ValueKey<String>('folder-icon-$folderId'),
                    iconAlias: folder.meta?['icon']?.toString(),
                    isOpen: isExpanded,
                    size: IconSize.listItem,
                    color: isCurrentFolder
                        ? theme.iconPrimary
                        : theme.iconSecondary,
                  ),
                  const SizedBox(width: Spacing.sm),
                  Expanded(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.sidebarTitleStyle.copyWith(
                        color: isCurrentFolder
                            ? theme.textPrimary
                            : theme.textSecondary,
                        fontWeight: isCurrentFolder
                            ? FontWeight.w600
                            : FontWeight.w400,
                        height: 1.4,
                      ),
                    ),
                  ),
                  if (folder.shared) ...[
                    const SizedBox(width: Spacing.sm),
                    // Same badge treatment as the conversation tile's
                    // "On device" label; owner and permission live on the
                    // folder page header.
                    Container(
                      key: ValueKey<String>('folder-shared-badge-$folderId'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.xs,
                        vertical: Spacing.xxs,
                      ),
                      decoration: BoxDecoration(
                        color: theme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(AppBorderRadius.xs),
                      ),
                      child: Text(
                        AppLocalizations.of(context)!.sharedBadge,
                        style: AppTypography.labelStyle.copyWith(
                          color: theme.textSecondary,
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                      ),
                    ),
                  ],
                  const SizedBox(width: Spacing.sm),
                  ConduitIconButton(
                    key: ValueKey<String>('folder-expand-$folderId'),
                    icon: sidebarSectionDisclosureIcon(isExpanded),
                    iconColor: theme.iconSecondary,
                    tooltip: name,
                    isCompact: true,
                    onPressed: () {
                      ConduitHaptics.selectionClick();
                      _toggleFolderExpanded(folderId, !isExpanded);
                    },
                  ),
                ],
              ),
            ),
          ),
        );

        final contextTile = ConduitContextMenu(
          actions: _buildFolderActions(folder, allFolders),
          previewBuilder: buildConversationTileContextPreview,
          child: rowContent,
        );

        return depth == 0
            ? contextTile
            : FolderTreeHierarchyNode(
                key: ValueKey<String>('tree-guides-folder-$folderId'),
                ancestorHasMoreSiblings: ancestorHasMoreSiblings,
                showBranch: true,
                hasMoreSiblings: hasMoreSiblings,
                guideInset: kConversationTileHorizontalGutter,
                child: contextTile,
              );
      },
    );
  }

  List<Conversation> _placeholderConversationsForFolder(Folder folder) {
    return folder.conversationIds
        .map(
          (conversationId) =>
              _placeholderConversation(conversationId, folder.id),
        )
        .toList(growable: false);
  }

  Conversation _placeholderConversation(
    String conversationId,
    String folderId,
  ) {
    const fallbackTitle = 'Chat';
    final epoch = DateTime.fromMillisecondsSinceEpoch(0);
    return Conversation(
      id: conversationId,
      title: fallbackTitle,
      createdAt: epoch,
      updatedAt: epoch,
      folderId: folderId,
      messages: const [],
    );
  }

  Future<void> _showDrawerError(String message) async {
    if (!mounted) return;
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    await ThemedDialogs.show<void>(
      context,
      title: l10n.errorMessage,
      content: Text(
        message,
        style: AppTypography.bodyMediumStyle.copyWith(
          color: theme.textSecondary,
        ),
      ),
      actions: [
        AdaptiveButton(
          onPressed: () => Navigator.of(context).pop(),
          label: l10n.ok,
          style: AdaptiveButtonStyle.plain,
        ),
      ],
    );
  }

  List<ConduitContextMenuAction> _buildFolderActions(
    Folder folder,
    List<Folder> folders,
  ) {
    // Rename/move/delete are owner operations; the server rejects them for a
    // folder shared to this account. A subfolder is allowed with a write grant
    // (`routers/folders.py:create_folder`).
    if (folder.shared && !folder.canWrite) {
      return const <ConduitContextMenuAction>[];
    }
    final l10n = AppLocalizations.of(context)!;
    final folderId = folder.id;
    final newFolderAction = ConduitContextMenuAction(
      cupertinoIcon: CupertinoIcons.folder_badge_plus,
      sfSymbol: 'folder.badge.plus',
      materialIcon: Icons.create_new_folder_outlined,
      label: l10n.newFolder,
      onBeforeClose: () => ConduitHaptics.selectionClick(),
      onSelected: () async {
        _setFolderExpanded(folderId, true);
        await CreateFolderDialog.show(
          context,
          ref,
          onError: _showDrawerError,
          parentId: folderId,
        );
      },
    );
    if (folder.shared) return [newFolderAction];
    final moveTargets = _folderMoveTargetEntries(folder, folders);
    final canMove =
        _normalizeParentId(folder.parentId) != null || moveTargets.isNotEmpty;

    return [
      newFolderAction,
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.pencil,
        sfSymbol: 'pencil',
        materialIcon: Icons.edit_rounded,
        label: l10n.rename,
        onBeforeClose: () => ConduitHaptics.selectionClick(),
        onSelected: () async {
          await _renameFolder(context, folder);
        },
      ),
      if (canMove)
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.folder,
          sfSymbol: 'folder',
          materialIcon: Icons.drive_file_move_outline,
          label: l10n.move,
          onBeforeClose: () => ConduitHaptics.selectionClick(),
          onSelected: () async {
            await _moveFolder(folder, folders);
          },
        ),
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.delete,
        sfSymbol: 'trash',
        materialIcon: Icons.delete_rounded,
        label: l10n.delete,
        destructive: true,
        onBeforeClose: () => ConduitHaptics.mediumImpact(),
        onSelected: () async {
          await _confirmAndDeleteFolder(context, folder);
        },
      ),
    ];
  }

  List<FolderTreeListEntry> _folderMoveTargetEntries(
    Folder folder,
    List<Folder> folders,
  ) {
    final foldersById = <String, Folder>{
      for (final candidate in folders) candidate.id: candidate,
    };
    final currentParentId = _normalizeParentId(folder.parentId);

    final eligibleFolders = folders
        .where((candidate) {
          // Own folders never re-parent under another user's folder.
          if (candidate.id == folder.id || candidate.shared) {
            return false;
          }
          return !_isFolderDescendant(
            folderId: candidate.id,
            ancestorId: folder.id,
            foldersById: foldersById,
          );
        })
        .toList(growable: false);
    return folderTreeEntriesForTargets(
      folders: eligibleFolders,
      omitFolderId: currentParentId,
    );
  }

  bool _isFolderDescendant({
    required String folderId,
    required String ancestorId,
    required Map<String, Folder> foldersById,
  }) {
    var cursor = _normalizeParentId(foldersById[folderId]?.parentId);
    final visited = <String>{};
    while (cursor != null && visited.add(cursor)) {
      if (cursor == ancestorId) {
        return true;
      }
      cursor = _normalizeParentId(foldersById[cursor]?.parentId);
    }
    return false;
  }

  Future<void> _moveFolder(Folder folder, List<Folder> folders) async {
    final l10n = AppLocalizations.of(context)!;
    final target = await _showFolderMoveSheet(folder, folders);
    if (!mounted || target == null) return;

    final nextParentId = target.parentId;
    if (_normalizeParentId(folder.parentId) == nextParentId) {
      return;
    }

    try {
      final api = ref.read(apiServiceProvider);
      if (api == null) throw Exception('No API service');
      await api.updateFolderParent(folder.id, nextParentId);
      if (!mounted) return;

      ConduitHaptics.selectionClick();
      ref
          .read(foldersProvider.notifier)
          .updateFolderFromRemote(
            folder.id,
            (current) => current.copyWith(
              parentId: nextParentId,
              updatedAt: DateTime.now(),
            ),
          );
      if (nextParentId != null) {
        _setFolderExpanded(nextParentId, true);
      }
      refreshConversationsCache(ref, includeFolders: true);
    } catch (e, stackTrace) {
      if (!mounted) return;
      DebugLogger.error(
        'move-folder-failed',
        scope: 'drawer',
        error: e,
        stackTrace: stackTrace,
      );
      await _showDrawerError(l10n.failedToMoveFolder);
    }
  }

  Future<_FolderMoveTarget?> _showFolderMoveSheet(
    Folder folder,
    List<Folder> folders,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final currentParentId = _normalizeParentId(folder.parentId);
    final moveTargets = _folderMoveTargetEntries(folder, folders);

    if (Platform.isIOS) {
      const topLevelId = '__top_level__';
      try {
        final selectedId = await NativeSheetBridge.instance
            .presentOptionsSelector(
              title: l10n.moveFolder,
              options: [
                if (currentParentId != null)
                  NativeSheetOptionConfig(
                    id: topLevelId,
                    label: l10n.topLevel,
                    sfSymbol: 'folder.badge.minus',
                  ),
                for (final entry in moveTargets)
                  NativeSheetOptionConfig(
                    id: entry.folder.id,
                    label: entry.folder.name,
                    sfSymbol: 'folder',
                    ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
                    showBranch: true,
                    hasMoreSiblings: entry.hasMoreSiblings,
                  ),
              ],
              rethrowErrors: true,
            );
        if (selectedId == null) {
          return null;
        }
        if (selectedId == topLevelId) {
          return const _FolderMoveTarget(parentId: null);
        }
        return _FolderMoveTarget(parentId: selectedId);
      } catch (_) {
        if (!mounted) {
          return null;
        }
      }
    }

    if (!mounted) {
      return null;
    }

    return ThemedSheets.showSurface<_FolderMoveTarget>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) {
        final theme = sheetContext.conduitTheme;
        final maxListHeight = MediaQuery.sizeOf(sheetContext).height * 0.62;

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.moveFolder,
              style: AppTypography.headlineSmallStyle.copyWith(
                color: theme.textPrimary,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: Spacing.md),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxListHeight),
              child: ListView(
                shrinkWrap: true,
                physics: const ClampingScrollPhysics(),
                padding: EdgeInsets.zero,
                children: [
                  if (currentParentId != null)
                    _FolderMoveTargetTile(
                      icon: Platform.isIOS
                          ? CupertinoIcons.folder_badge_minus
                          : Icons.folder_off_outlined,
                      label: l10n.topLevel,
                      onTap: () =>
                          Navigator.of(sheetContext)
                              .pop(const _FolderMoveTarget(parentId: null)),
                    ),
                  for (final entry in moveTargets)
                    FolderTreeHierarchyNode(
                      key: ValueKey<String>(
                        'move-folder-tree-${entry.folder.id}',
                      ),
                      ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
                      showBranch: true,
                      hasMoreSiblings: entry.hasMoreSiblings,
                      child: _FolderMoveTargetTile(
                        icon: Platform.isIOS
                            ? CupertinoIcons.folder
                            : Icons.folder_outlined,
                        label: entry.folder.name,
                        onTap: () => Navigator.of(sheetContext)
                            .pop(_FolderMoveTarget(parentId: entry.folder.id)),
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _renameFolder(BuildContext context, Folder folder) async {
    final l10n = AppLocalizations.of(context)!;
    final newName = await ThemedDialogs.promptTextInput(
      context,
      title: l10n.rename,
      hintText: l10n.folderName,
      initialValue: folder.name,
      confirmText: l10n.save,
      cancelText: l10n.cancel,
    );

    if (newName == null) return;
    if (newName.isEmpty || newName == folder.name) return;

    try {
      final api = ref.read(apiServiceProvider);
      if (api == null) throw Exception('No API service');
      await api.updateFolder(folder.id, name: newName);
      ConduitHaptics.selectionClick();
      ref
          .read(foldersProvider.notifier)
          .updateFolderFromRemote(
            folder.id,
            (current) =>
                current.copyWith(name: newName, updatedAt: DateTime.now()),
          );
      refreshConversationsCache(ref, includeFolders: true);
    } catch (e, stackTrace) {
      if (!mounted) return;
      DebugLogger.error(
        'rename-folder-failed',
        scope: 'drawer',
        error: e,
        stackTrace: stackTrace,
      );
      await _showDrawerError(l10n.failedToRenameFolder);
    }
  }

  Future<void> _confirmAndDeleteFolder(
    BuildContext context,
    Folder folder,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n.deleteFolderTitle,
      message: l10n.deleteFolderMessage,
      confirmText: l10n.delete,
      isDestructive: true,
    );
    if (!mounted) return;
    if (!confirmed) return;

    final deleteFolderError = l10n.failedToDeleteFolder;
    try {
      final api = ref.read(apiServiceProvider);
      if (api == null) throw Exception('No API service');
      await api.deleteFolder(folder.id);
      // Back no longer returns to the deleted folder.
      NavigationService.forgetPath('/folder/${folder.id}');
      ConduitHaptics.mediumImpact();
      ref.read(foldersProvider.notifier).removeFolderFromRemote(folder.id);
      refreshConversationsCache(ref, includeFolders: true);
    } catch (e, stackTrace) {
      if (!mounted) return;
      DebugLogger.error(
        'delete-folder-failed',
        scope: 'drawer',
        error: e,
        stackTrace: stackTrace,
      );
      await _showDrawerError(deleteFolderError);
    }
  }

  Widget _buildTileFor(
    dynamic conv, {
    List<bool> ancestorHasMoreSiblings = const <bool>[],
    bool showHierarchyBranch = false,
    bool hasMoreSiblings = false,
    bool foldersEnabled = false,
    List<Folder> folders = const <Folder>[],
    bool showPinnedIndicator = true,
  }) {
    final conversation = conv as Conversation;
    final scopedId = conversationScopedId(conversation);
    // Only rebuild this tile when its own selected state changes.
    final isActive = ref.watch(
      activeConversationProvider.select(
        (active) => isSameStoredConversation(active, conversation),
      ),
    );
    final title = conversation.title.isEmpty ? 'Chat' : conversation.title;
    final isLoadingSelected = ref.watch(
      conversationSelectionProvider.select(
        (selection) =>
            selection.isLoading && selection.pendingConversationId == scopedId,
      ),
    );
    final bool isPinned = conversation.pinned && showPinnedIndicator;
    // Select this conversation's own membership rather than watching the
    // whole set: any chat going active/inactive anywhere used to rebuild
    // every mounted tile in the drawer.
    final bool isGenerating = ref.watch(
      answeringChatIdsProvider.select(
        (answering) => conversationIsAmong(conversation, answering),
      ),
    );
    final bool isAwaitingApproval = ref.watch(
      awaitingApprovalChatIdsProvider.select(
        (pending) => conversationIsAmong(conversation, pending),
      ),
    );
    final bool unread = isConversationUnread(
      conversation,
      selected: isActive,
      generating: isGenerating,
    );

    final tileWidget = ConversationTile(
      key: ValueKey<String>('drawer-chat-$scopedId'),
      title: title,
      pinned: isPinned,
      selected: isActive,
      unread: unread,
      isLoading: isLoadingSelected,
      isGenerating: isGenerating,
      isAwaitingApproval: isAwaitingApproval,
      badge: isDirectLocalConversation(conversation)
          ? AppLocalizations.of(context)!.onDevice
          : null,
      onTap: () => _selectConversation(conversation),
    );

    final isReadOnly = isReadOnlySharedConversation(
      conversation,
      ref.watch(currentUserProvider2.select((user) => user?.id)),
    );
    final contextTile = ConduitContextMenu(
      // Pin/rename/move/delete all fail server-side on another user's chat.
      actions: isReadOnly
          ? const <ConduitContextMenuAction>[]
          : buildConversationActionsWithFolders(
              context: context,
              ref: ref,
              conversation: conversation,
              foldersEnabled: foldersEnabled,
              folders: folders,
              // Search results are a server snapshot that would keep showing
              // the chat read, and leaving the open chat marks it read again.
              canMarkUnread: _query.isEmpty && !unread && !isActive,
            ),
      previewBuilder: buildConversationTileContextPreview,
      child: tileWidget,
    );

    final tile = showHierarchyBranch
        ? FolderTreeHierarchyNode(
            key: ValueKey<String>('tree-guides-chat-$scopedId'),
            ancestorHasMoreSiblings: ancestorHasMoreSiblings,
            showBranch: true,
            hasMoreSiblings: hasMoreSiblings,
            guideInset: kConversationTileHorizontalGutter,
            child: contextTile,
          )
        : contextTile;

    return tile;
  }

  /// Whether the archived chats are listed under their row: as the person
  /// left the row, or, where they open as a native screen, only when that
  /// screen could not show.
  bool _archivedShownHere() =>
      ref.watch(nativeScreenChosenProvider(archivedChatsScreen))
      ? _archivedExpandedInstead
      : ref.watch(showArchivedProvider);

  /// Opens the native Archived chats screen, which pages archived chats into
  /// the list the drawer shares with it; once it has gone and what it handed
  /// back is done, the drawer's own choice is put back. Where it cannot
  /// show, the row expands as it does without it.
  Future<void> _openArchivedScreen() async {
    // One at a time: a second tap while the screen is opening or up must
    // not run what follows, which would take the archived chats out of the
    // list the screen is showing.
    if (_archivedScreenRequested) return;
    _archivedScreenRequested = true;
    final conversations = ref.read(conversationsProvider.notifier);
    var expandedHere = false;
    try {
      await openSwitchableScreen(
        context,
        ref,
        archivedChatsScreen,
        openFlutter: () async {
          expandedHere = true;
          if (!mounted) return;
          setState(() => _archivedExpandedInstead = !_archivedExpandedInstead);
        },
      );
    } finally {
      _archivedScreenRequested = false;
    }
    // The screen showed this time: an expansion left from a time it could
    // not is over, or the row would lead to the screen with its chats still
    // listed here.
    if (!expandedHere && mounted && _archivedExpandedInstead) {
      setState(() => _archivedExpandedInstead = false);
    }
    unawaited(
      conversations.setArchivedChatsVisible(
        mounted && _query.isEmpty && _archivedShownHere(),
      ),
    );
  }

  /// The archived chats' row. In the list, with the native screen chosen,
  /// it leads to that screen; search results keep their own group.
  Widget _buildArchivedHeader(int count, {bool opensScreen = false}) {
    final theme = context.conduitTheme;
    final leads =
        opensScreen &&
        ref.watch(nativeScreenChosenProvider(archivedChatsScreen));
    final show = leads
        ? _archivedExpandedInstead
        : ref.watch(showArchivedProvider);
    return GestureDetector(
      key: leads ? const ValueKey<String>('chats-archived-screen-row') : null,
      behavior: HitTestBehavior.opaque,
      onTap: () {
        if (leads) {
          unawaited(_openArchivedScreen());
          return;
        }
        final visible = !show;
        ref.read(showArchivedProvider.notifier).set(visible);
        if (_query.isEmpty) {
          unawaited(
            ref
                .read(conversationsProvider.notifier)
                .setArchivedChatsVisible(visible),
          );
        }
      },
      child: Container(
        decoration: BoxDecoration(
          color: show
              ? theme.navigationSelectedBackground
              : theme.surfaceContainer,
          borderRadius: BorderRadius.circular(AppBorderRadius.small),
          border: Border.all(
            color: show
                ? theme.navigationSelected
                : theme.surfaceContainerHighest.withValues(alpha: 0.40),
            width: BorderWidth.thin,
          ),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: TouchTarget.listItem),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.md,
              vertical: Spacing.xs,
            ),
            child: Row(
              children: [
                Icon(
                  Platform.isIOS
                      ? CupertinoIcons.archivebox
                      : Icons.archive_rounded,
                  color: theme.iconPrimary,
                  size: IconSize.listItem,
                ),
                const SizedBox(width: Spacing.sm),
                Expanded(
                  child: Text(
                    AppLocalizations.of(context)!.archived,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.sidebarTitleStyle.copyWith(
                      color: theme.textPrimary,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ),
                const SizedBox(width: Spacing.sm),
                Text(
                  '$count',
                  style: AppTypography.sidebarSupportingStyle.copyWith(
                    color: theme.textSecondary,
                  ),
                ),
                const SizedBox(width: Spacing.xs),
                Icon(
                  leads && !show
                      ? (Platform.isIOS
                            ? CupertinoIcons.chevron_forward
                            : Icons.chevron_right)
                      : show
                      ? (Platform.isIOS
                            ? CupertinoIcons.chevron_up
                            : Icons.expand_less)
                      : (Platform.isIOS
                            ? CupertinoIcons.chevron_down
                            : Icons.expand_more),
                  color: theme.iconSecondary,
                  size: IconSize.listItem,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _selectConversation(Conversation conversation) =>
      openSidebarConversation(context, ref, conversation);
}

/// Opens [conversation] as tapping it in the sidebar's Chats list does: the
/// selection flow, then the chat, closing an overlaid sidebar; a failure is
/// offered again. Nothing happens if the page moved on meanwhile.
Future<void> openSidebarConversation(
  BuildContext context,
  WidgetRef ref,
  Conversation conversation,
) async {
  final originRoute = NavigationService.currentRoute;
  final originRouteRevision = NavigationService.currentRouteRevision;
  final result = await ref
      .read(conversationSelectionProvider.notifier)
      .select(conversation);
  switch (result.disposition) {
    case ConversationSelectionDisposition.committed:
      if (!context.mounted ||
          (NavigationService.currentRoute != originRoute ||
              NavigationService.currentRouteRevision != originRouteRevision)) {
        return;
      }
      NavigationService.router.go(Routes.chat);
      closeSidebarDrawerIfOverlay(context);
      return;
    case ConversationSelectionDisposition.canceled:
      return;
    case ConversationSelectionDisposition.failed:
      if (!context.mounted ||
          result.error == null ||
          (NavigationService.currentRoute != originRoute ||
              NavigationService.currentRouteRevision != originRouteRevision)) {
        return;
      }
      UserFriendlyErrorHandler().showErrorSnackbar(
        context,
        result.error,
        onRetry: () {
          if (context.mounted) {
            unawaited(openSidebarConversation(context, ref, conversation));
          }
        },
      );
  }
}

class _FolderMoveTarget {
  const _FolderMoveTarget({required this.parentId});

  final String? parentId;
}

class _FolderMoveTargetTile extends StatelessWidget {
  const _FolderMoveTargetTile({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: TouchTarget.listItem),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.sm,
          ),
          child: Row(
            children: [
              Icon(icon, color: theme.iconPrimary, size: IconSize.listItem),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.sidebarTitleStyle.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w400,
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

// Bottom quick actions widget removed as design now shows only profile card
// Notifier classes extracted to drawer_section_notifiers.dart
// Conversation tile widgets extracted to conversation_tile.dart
// Create folder dialog extracted to create_folder_dialog.dart

// (classes removed - see drawer_section_notifiers.dart)

/// Hands out "is this the first section" once per list build, so only the
/// header right below the toolbar gets the tighter top spacing.
class _SectionSequence {
  _SectionSequence(BuildContext context)
    : _first = SidebarHistoryHeaderScope.maybeOf(context) == null;

  bool _first;

  bool next() {
    final first = _first;
    _first = false;
    return first;
  }
}
