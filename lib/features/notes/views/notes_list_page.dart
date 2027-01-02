import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';

import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import 'package:conduit/l10n/app_localizations.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';

import '../../../shared/services/navigation_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/platform_scroll_physics.dart';
import '../../../shared/utils/locale_display_formatters.dart';

import 'package:conduit_markdown/conduit_markdown.dart';

import '../../../shared/widgets/adaptive_route_shell.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/conduit_loading.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/utils/ui_utils.dart';
import '../providers/notes_providers.dart';
import '../utils/note_context_actions.dart';

/// Page displaying the list of all notes with search and time grouping.
class NotesListPage extends ConsumerStatefulWidget {
  const NotesListPage({super.key});

  @override
  ConsumerState<NotesListPage> createState() => _NotesListPageState();
}

class _NotesListPageState extends ConsumerState<NotesListPage> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode(debugLabel: 'notes_search');
  final ScrollController _scrollController = ScrollController();
  Timer? _debounce;
  String _query = '';

  // Section expansion state
  final Map<TimeRange, bool> _expandedSections = {};

  @override
  void initState() {
    super.initState();
    // Default all sections to expanded
    for (final range in TimeRange.values) {
      _expandedSections[range] = true;
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    _searchFocusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      setState(() => _query = _searchController.text.trim());
    });
  }

  Future<void> _refreshNotes() async {
    ConduitHaptics.lightImpact();
    await ref.read(notesListProvider.notifier).refresh();
  }

  Future<void> _createNewNote() async {
    ConduitHaptics.lightImpact();

    final dateFormat = DateFormat('yyyy-MM-dd');
    final defaultTitle = dateFormat.format(DateTime.now());

    final note = await ref
        .read(noteCreatorProvider.notifier)
        .createNote(title: defaultTitle);

    if (note != null && mounted) {
      context.goNamed(RouteNames.noteEditor, pathParameters: {'id': note.id});
    }
  }

  Future<void> _deleteNote(Note note) =>
      confirmAndDeleteNote(context, ref, note);

  Future<void> _togglePin(Note note) => toggleNotePin(context, ref, note);

  @override
  Widget build(BuildContext context) {
    // The Share action depends on this; watching rebuilds the menu when the
    // account's permissions arrive or change.
    ref.watch(workspaceCapabilitiesProvider);
    // The words go with the account they were typed in.
    ref.listen(personInChargeProvider, (_, _) {
      _debounce?.cancel();
      _searchController.clear();
      setState(() => _query = '');
    });
    // Check if notes feature is enabled - redirect to chat if disabled
    final notesEnabled = ref.watch(notesFeatureEnabledProvider);
    if (!notesEnabled) {
      // Redirect back to chat on next frame
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          context.go('/chat');
        }
      });
      // Show empty scaffold while redirecting
      return const AdaptiveRouteShell(body: SizedBox.shrink());
    }

    final l10n = AppLocalizations.of(context)!;

    return AdaptiveRouteShell(
      backgroundColor: context.conduitTheme.surfaceBackground,
      extendBodyBehindAppBar: true,
      appBar: AdaptiveAppBar(title: l10n.notes),
      body: Stack(
        children: [
          Positioned.fill(child: _buildBody(context)),
          Positioned(
            top: MediaQuery.of(context).padding.top + kTextTabBarHeight,
            left: 0,
            right: 0,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                Spacing.inputPadding,
                Spacing.xs,
                Spacing.inputPadding,
                Spacing.sm,
              ),
              child: _buildFloatingSearchField(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFloatingSearchField(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return ConduitGlassSearchField(
      controller: _searchController,
      focusNode: _searchFocusNode,
      hintText: l10n.searchNotes,
      wrapsHint: false,
      onChanged: (_) => _onSearchChanged(),
      query: _query,
      onClear: () {
        _searchController.clear();
        setState(() => _query = '');
        _searchFocusNode.unfocus();
      },
    );
  }

  Widget _buildBody(BuildContext context) {
    final notesAsync = _query.isEmpty
        ? ref.watch(notesListProvider)
        : ref.watch(filteredNotesProvider(_query));

    return notesAsync.when(
      data: (notes) => _buildNotesList(context, notes),
      loading: () => _buildLoading(context),
      error: (error, stack) => _buildError(context, error),
    );
  }

  Widget _buildNotesList(BuildContext context, List<Note> notes) {
    if (notes.isEmpty) {
      return _buildEmptyState(context);
    }

    final pinnedNotes = notes
        .where((note) => note.isPinned)
        .toList(growable: false);
    final unpinnedNotes = notes
        .where((note) => !note.isPinned)
        .toList(growable: false);

    // Group notes by time range
    final grouped = <TimeRange, List<Note>>{};
    for (final note in unpinnedNotes) {
      final range = getTimeRangeForTimestamp(note.updatedDateTime);
      grouped.putIfAbsent(range, () => []).add(note);
    }

    // Build slivers
    final slivers = <Widget>[];

    if (pinnedNotes.isNotEmpty) {
      slivers.add(
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          sliver: SliverToBoxAdapter(
            child: _buildPinnedSectionHeader(context, pinnedNotes.length),
          ),
        ),
      );
      slivers.add(
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)),
      );
      slivers.add(
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          sliver: SliverList(
            delegate: SliverChildBuilderDelegate(
              (context, index) => _buildNoteCard(context, pinnedNotes[index]),
              childCount: pinnedNotes.length,
            ),
          ),
        ),
      );
      slivers.add(
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.md)),
      );
    }

    for (final range in TimeRange.values) {
      final rangeNotes = grouped[range];
      if (rangeNotes != null && rangeNotes.isNotEmpty) {
        // Section header
        slivers.add(
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
            sliver: SliverToBoxAdapter(
              child: _buildSectionHeader(context, range, rangeNotes.length),
            ),
          ),
        );

        // Notes in section
        if (_expandedSections[range] ?? true) {
          slivers.add(
            const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)),
          );
          slivers.add(
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) =>
                      _buildNoteCard(context, rangeNotes[index]),
                  childCount: rangeNotes.length,
                ),
              ),
            ),
          );
        }

        slivers.add(
          const SliverToBoxAdapter(child: SizedBox(height: Spacing.md)),
        );
      }
    }

    return _buildRefreshableScrollView(slivers);
  }

  /// The bar, and the search field with the room around it.
  double _appBarHeight(BuildContext context) =>
      kTextTabBarHeight +
      ConduitGlassSearchField.heightOf(context) +
      Spacing.xs +
      Spacing.xs +
      Spacing.sm;

  Widget _buildRefreshableScrollView(List<Widget> slivers) {
    // Add top padding for floating app bar and search bar
    final topPadding = MediaQuery.of(context).padding.top;
    final appBarHeight = _appBarHeight(context);
    final paddedSlivers = <Widget>[
      SliverToBoxAdapter(child: SizedBox(height: topPadding + appBarHeight)),
      ...slivers,
      SliverToBoxAdapter(
        child: SizedBox(
          height: MediaQuery.viewPaddingOf(context).bottom + Spacing.lg,
        ),
      ),
    ];

    final refreshable = ConduitRefreshIndicator(
      edgeOffset: topPadding + kTextTabBarHeight,
      onRefresh: _refreshNotes,
      child: CustomScrollView(
        controller: _scrollController,
        primary: false,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        physics: platformAlwaysScrollablePhysics(context),
        slivers: paddedSlivers,
      ),
    );
    final primary = PrimaryScrollController(
      controller: _scrollController,
      child: refreshable,
    );
    return context.usesCupertinoChrome
        ? CupertinoScrollbar(controller: _scrollController, child: primary)
        : Scrollbar(controller: _scrollController, child: primary);
  }

  Widget _buildPinnedSectionHeader(BuildContext context, int count) {
    final theme = context.conduitTheme;
    final sidebarTheme = context.sidebarTheme;
    final l10n = AppLocalizations.of(context)!;

    return Padding(
      padding: const EdgeInsets.symmetric(
        vertical: Spacing.sm,
        horizontal: Spacing.xs,
      ),
      child: Row(
        children: [
          Icon(
            UiUtils.pinIcon,
            color: sidebarTheme.foreground.withValues(alpha: 0.55),
            size: IconSize.sm,
          ),
          const SizedBox(width: Spacing.xs),
          Text(
            l10n.pinned,
            style: AppTypography.labelStyle.copyWith(
              color: sidebarTheme.foreground.withValues(alpha: 0.8),
              fontWeight: FontWeight.w600,
              letterSpacing: 0.2,
            ),
          ),
          const SizedBox(width: Spacing.sm),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: theme.surfaceContainer,
              borderRadius: BorderRadius.circular(AppBorderRadius.pill),
            ),
            child: Text(
              LocaleDisplayFormatters.integer(context, count),
              style: AppTypography.labelMediumStyle.copyWith(
                color: theme.textSecondary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionHeader(BuildContext context, TimeRange range, int count) {
    final theme = context.conduitTheme;
    final sidebarTheme = context.sidebarTheme;
    final l10n = AppLocalizations.of(context)!;
    final isExpanded = _expandedSections[range] ?? true;

    String label;
    switch (range) {
      case TimeRange.today:
        label = l10n.today;
      case TimeRange.yesterday:
        label = l10n.yesterday;
      case TimeRange.previousSevenDays:
        label = l10n.previous7Days;
      case TimeRange.previousThirtyDays:
        label = l10n.previous30Days;
      case TimeRange.older:
        label = l10n.older;
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        ConduitHaptics.selectionClick();
        setState(() => _expandedSections[range] = !isExpanded);
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          vertical: Spacing.sm,
          horizontal: Spacing.xs,
        ),
        child: Row(
          children: [
            AnimatedRotation(
              turns: isExpanded ? 0.25 : 0,
              duration: context.motionDuration(
                AnimationDuration.microInteraction,
              ),
              curve: Curves.easeOutCubic,
              child: Icon(
                Platform.isIOS
                    ? CupertinoIcons.chevron_right
                    : Icons.chevron_right_rounded,
                color: sidebarTheme.foreground.withValues(alpha: 0.5),
                size: IconSize.sm,
              ),
            ),
            const SizedBox(width: Spacing.xs),
            Text(
              label,
              style: AppTypography.labelStyle.copyWith(
                color: sidebarTheme.foreground.withValues(alpha: 0.8),
                fontWeight: FontWeight.w600,
                letterSpacing: 0.2,
              ),
            ),
            const SizedBox(width: Spacing.sm),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: theme.surfaceContainer,
                borderRadius: BorderRadius.circular(AppBorderRadius.pill),
              ),
              child: Text(
                LocaleDisplayFormatters.integer(context, count),
                style: AppTypography.labelMediumStyle.copyWith(
                  color: theme.textSecondary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNoteCard(BuildContext context, Note note) {
    final theme = context.conduitTheme;
    final sidebarTheme = context.sidebarTheme;
    final l10n = AppLocalizations.of(context)!;

    final locale = Localizations.localeOf(context).toLanguageTag();
    final timeFormat = MediaQuery.alwaysUse24HourFormatOf(context)
        ? DateFormat.Hm(locale)
        : DateFormat.jm(locale);
    final accountId = ref.watch(
      currentUserProvider2.select((user) => user?.id),
    );
    final ownerName = noteSharedOwner(note, accountId: accountId)?.name?.trim();
    final readOnly =
        noteWriteAccess(note, accountId: accountId) == NoteWriteAccess.denied;
    final dateFormat = DateFormat.MMMd(locale);
    final isToday = _isToday(note.updatedDateTime);
    final timeText = isToday
        ? timeFormat.format(note.updatedDateTime)
        : dateFormat.format(note.updatedDateTime);

    final title = note.title.isEmpty ? l10n.untitled : note.title;
    final preview = ConduitMarkdownPreprocessor.toPlainText(
      note.listPreviewMarkdown,
    );
    final hasContent = preview.isNotEmpty;

    // Compute opaque background for proper context menu snapshot rendering
    final cardBackground = Color.alphaBlend(
      sidebarTheme.tint.withValues(alpha: 0.5),
      sidebarTheme.background,
    );

    return ConduitContextMenu(
      actions: _buildNoteActions(context, note),
      child: Padding(
        padding: const EdgeInsets.only(bottom: Spacing.sm),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            ConduitHaptics.selectionClick();
            context.goNamed(
              RouteNames.noteEditor,
              pathParameters: {'id': note.id},
            );
          },
          onLongPress: null, // Handled by ConduitContextMenu
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: cardBackground,
              borderRadius: BorderRadius.circular(AppBorderRadius.card),
              border: Border.all(
                color: sidebarTheme.border.withValues(alpha: 0.15),
                width: BorderWidth.thin,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.04),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.02),
                  blurRadius: 4,
                  offset: const Offset(0, 1),
                ),
              ],
            ),
            child: Padding(
              padding: const EdgeInsets.all(Spacing.md),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Note icon
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: sidebarTheme.tint,
                      borderRadius: BorderRadius.circular(AppBorderRadius.sm),
                      border: Border.all(
                        color: sidebarTheme.border.withValues(alpha: 0.2),
                        width: BorderWidth.thin,
                      ),
                    ),
                    child: Icon(
                      Platform.isIOS
                          ? CupertinoIcons.doc_text_fill
                          : Icons.description_rounded,
                      color: sidebarTheme.foreground.withValues(alpha: 0.6),
                      size: IconSize.md,
                    ),
                  ),
                  const SizedBox(width: Spacing.md),
                  // Content
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Title
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.bodyMediumStyle.copyWith(
                                  color: sidebarTheme.foreground,
                                  fontWeight: FontWeight.w600,
                                  height: 1.3,
                                ),
                                semanticsLabel: title,
                              ),
                            ),
                            if (readOnly) ...[
                              const SizedBox(width: Spacing.xs),
                              Icon(
                                Platform.isIOS
                                    ? CupertinoIcons.lock
                                    : Icons.lock_outline,
                                key: ValueKey<String>(
                                  'note-card-read-only-${note.id}',
                                ),
                                color: sidebarTheme.foreground.withValues(
                                  alpha: 0.5,
                                ),
                                size: 14,
                                semanticLabel: l10n.readOnly,
                              ),
                            ],
                            if (note.isPinned) ...[
                              const SizedBox(width: Spacing.xs),
                              Icon(
                                UiUtils.pinIcon,
                                color: theme.accentText,
                                size: 14,
                              ),
                            ],
                          ],
                        ),
                        if (hasContent) ...[
                          const SizedBox(height: Spacing.xxs),
                          Text(
                            preview,
                            style: AppTypography.bodySmallStyle.copyWith(
                              color: sidebarTheme.foreground.withValues(
                                alpha: 0.6,
                              ),
                              height: 1.4,
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                        const SizedBox(height: Spacing.sm),
                        // Metadata row
                        Row(
                          children: [
                            Icon(
                              Platform.isIOS
                                  ? CupertinoIcons.clock
                                  : Icons.schedule_rounded,
                              color: sidebarTheme.foreground.withValues(
                                alpha: 0.4,
                              ),
                              size: 12,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              timeText,
                              style: AppTypography.labelMediumStyle.copyWith(
                                color: sidebarTheme.foreground.withValues(
                                  alpha: 0.5,
                                ),
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            // The owner is named only on someone else's note.
                            if (ownerName != null) ...[
                              const SizedBox(width: Spacing.sm),
                              Text(
                                '·',
                                style: AppTypography.labelMediumStyle.copyWith(
                                  color: sidebarTheme.foreground.withValues(
                                    alpha: 0.3,
                                  ),
                                ),
                              ),
                              const SizedBox(width: Spacing.sm),
                              Flexible(
                                child: Text(
                                  l10n.sharedFolderOwner(ownerName),
                                  style: AppTypography.labelMediumStyle
                                      .copyWith(
                                        color: sidebarTheme.foreground
                                            .withValues(alpha: 0.5),
                                        fontWeight: FontWeight.w500,
                                      ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool _isToday(DateTime date) {
    final now = DateTime.now();
    return date.year == now.year &&
        date.month == now.month &&
        date.day == now.day;
  }

  List<ConduitContextMenuAction> _buildNoteActions(
    BuildContext context,
    Note note,
  ) {
    return buildNoteContextMenuActions(
      context: context,
      ref: ref,
      note: note,
      onEdit: (note) async {
        context.pushNamed(
          RouteNames.noteEditor,
          pathParameters: {'id': note.id},
        );
      },
      onTogglePin: _togglePin,
      onDelete: _deleteNote,
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final theme = context.conduitTheme;
    final sidebarTheme = context.sidebarTheme;
    final l10n = AppLocalizations.of(context)!;
    final isSearchActive = _query.isNotEmpty;
    final topPadding = MediaQuery.of(context).padding.top;
    final appBarHeight = _appBarHeight(context);

    return Center(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          Spacing.xxl,
          topPadding + appBarHeight,
          Spacing.xxl,
          Spacing.xxl,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: sidebarTheme.tint.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(AppBorderRadius.lg),
              ),
              child: Icon(
                isSearchActive
                    ? (Platform.isIOS
                          ? CupertinoIcons.search
                          : Icons.search_off_rounded)
                    : (Platform.isIOS
                          ? CupertinoIcons.doc_text
                          : Icons.note_add_rounded),
                size: 32,
                color: sidebarTheme.foreground.withValues(alpha: 0.4),
              ),
            ),
            const SizedBox(height: Spacing.lg),
            Text(
              isSearchActive ? l10n.noNotesFound : l10n.noNotesYet,
              style: AppTypography.bodyLargeStyle.copyWith(
                color: sidebarTheme.foreground.withValues(alpha: 0.8),
                fontWeight: FontWeight.w600,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: Spacing.xs),
            Text(
              isSearchActive
                  ? l10n.tryDifferentSearch
                  : l10n.createFirstNoteHint,
              style: AppTypography.bodySmallStyle.copyWith(
                color: sidebarTheme.foreground.withValues(alpha: 0.5),
              ),
              textAlign: TextAlign.center,
            ),
            if (!isSearchActive) ...[
              const SizedBox(height: Spacing.lg),
              AdaptiveButton.child(
                onPressed: _createNewNote,
                color: theme.buttonPrimary,
                style: AdaptiveButtonStyle.filled,
                padding: const EdgeInsets.symmetric(
                  horizontal: Spacing.lg,
                  vertical: Spacing.md,
                ),
                borderRadius: BorderRadius.circular(AppBorderRadius.button),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Platform.isIOS ? CupertinoIcons.add : Icons.add_rounded,
                    ),
                    const SizedBox(width: Spacing.sm),
                    Text(l10n.createNote),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLoading(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final topPadding = MediaQuery.of(context).padding.top;
    final appBarHeight = _appBarHeight(context);
    return Padding(
      padding: EdgeInsets.only(top: topPadding + appBarHeight),
      child: Center(child: ImprovedLoadingState(message: l10n.loadingNotes)),
    );
  }

  Widget _buildError(BuildContext context, Object error) {
    final theme = context.conduitTheme;
    final sidebarTheme = context.sidebarTheme;
    final l10n = AppLocalizations.of(context)!;
    final topPadding = MediaQuery.of(context).padding.top;
    final appBarHeight = _appBarHeight(context);

    return Center(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          Spacing.xxl,
          topPadding + appBarHeight,
          Spacing.xxl,
          Spacing.xxl,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: sidebarTheme.tint.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(AppBorderRadius.lg),
              ),
              child: Icon(
                Platform.isIOS
                    ? CupertinoIcons.exclamationmark_triangle
                    : Icons.error_outline_rounded,
                size: 32,
                color: theme.error,
              ),
            ),
            const SizedBox(height: Spacing.md),
            Text(
              l10n.failedToLoadNotes,
              style: AppTypography.bodyMediumStyle.copyWith(
                color: sidebarTheme.foreground.withValues(alpha: 0.8),
                fontWeight: FontWeight.w600,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: Spacing.lg),
            AdaptiveButton.child(
              onPressed: _refreshNotes,
              color: sidebarTheme.foreground.withValues(alpha: 0.8),
              style: AdaptiveButtonStyle.bordered,
              borderRadius: BorderRadius.circular(AppBorderRadius.button),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Platform.isIOS
                        ? CupertinoIcons.refresh
                        : Icons.refresh_rounded,
                  ),
                  const SizedBox(width: Spacing.sm),
                  Text(l10n.retry),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
