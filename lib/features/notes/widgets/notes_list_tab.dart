import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';

import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/l10n/app_localizations.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/models/note.dart';

import '../../../shared/services/navigation_service.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/platform_scroll_physics.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../navigation/providers/sidebar_tab_scroll_registry.dart';

import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../navigation/providers/sidebar_providers.dart';
import '../../navigation/widgets/conversation_tile.dart';
import '../../navigation/widgets/sidebar_section_header.dart';
import '../../navigation/utils/sidebar_create_action.dart';
import '../providers/notes_providers.dart';
import '../utils/note_context_actions.dart';

/// Simplified notes list for the sidebar Notes tab.
class NotesListTab extends ConsumerStatefulWidget {
  const NotesListTab({super.key, this.searchController});

  final TextEditingController? searchController;

  @override
  ConsumerState<NotesListTab> createState() => _NotesListTabState();
}

class _NotesListTabState extends ConsumerState<NotesListTab>
    with
        AutomaticKeepAliveClientMixin,
        SidebarTabScrollRegistration<NotesListTab> {
  static final _noteRoutePattern = RegExp(r'^/notes/(.+)$');

  String? _activeNoteId;
  bool _isRefreshingEmptyState = false;
  final ScrollController _scrollController = ScrollController();

  @override
  SidebarTabId get sidebarTabId => SidebarTabId.notes;

  @override
  ScrollController get sidebarScrollController => _scrollController;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _activeNoteId = _parseNoteId(_currentPath);
    NavigationService.router.routeInformationProvider.addListener(
      _onRouteChanged,
    );
  }

  @override
  void dispose() {
    NavigationService.router.routeInformationProvider.removeListener(
      _onRouteChanged,
    );
    _scrollController.dispose();
    super.dispose();
  }

  String get _currentPath =>
      NavigationService.router.routeInformationProvider.value.uri.path;

  static String? _parseNoteId(String location) =>
      _noteRoutePattern.firstMatch(location)?.group(1);

  void _onRouteChanged() {
    final newId = _parseNoteId(_currentPath);
    if (newId != _activeNoteId) {
      setState(() => _activeNoteId = newId);
    }
  }

  Future<void> _onNoteTap(Note note) async {
    NavigationService.router.go('/notes/${note.id}');
    closeSidebarDrawerIfOverlay(context);
  }

  Future<void> _deleteNote(Note note) =>
      confirmAndDeleteNote(context, ref, note);

  Future<void> _togglePin(Note note) => toggleNotePin(context, ref, note);

  Future<void> _refreshNotes({bool includeHaptic = false}) async {
    if (includeHaptic) {
      ConduitHaptics.lightImpact();
    }
    await ref.read(notesListProvider.notifier).refresh();
  }

  Future<void> _refreshEmptyStateNotes() async {
    if (_isRefreshingEmptyState) return;
    setState(() => _isRefreshingEmptyState = true);
    try {
      await _refreshNotes();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'empty-state-refresh-failed',
        scope: 'notes/sidebar',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (mounted) {
        setState(() => _isRefreshingEmptyState = false);
      }
    }
  }

  Widget _buildEmptyState(String message) {
    final theme = context.conduitTheme;
    final refreshLabel = MaterialLocalizations.of(context)
        .refreshIndicatorSemanticLabel;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              message,
              style: AppTypography.sidebarSupportingStyle.copyWith(
                color: theme.textSecondary,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: Spacing.md),
            ConduitButton(
              text: message == AppLocalizations.of(context)!.noNotesYet
                  ? AppLocalizations.of(context)!.createNote
                  : refreshLabel,
              icon: message == AppLocalizations.of(context)!.noNotesYet
                  ? (Platform.isIOS ? CupertinoIcons.add : Icons.add)
                  : (Platform.isIOS ? CupertinoIcons.refresh : Icons.refresh),
              onPressed: message == AppLocalizations.of(context)!.noNotesYet
                  ? () => unawaited(noteSidebarCreateAction.run(context, ref))
                  : () => unawaited(_refreshEmptyStateNotes()),
              isSecondary: true,
              isCompact: true,
              isLoading: _isRefreshingEmptyState,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNoteTile(Note note) {
    final accountId = ref.watch(
      currentUserProvider2.select((user) => user?.id),
    );
    return _NoteListTile(
      note: note,
      selected: note.id == _activeNoteId,
      onTap: () => _onNoteTap(note),
      actions: _buildNoteActions(note),
      ownerName: noteSharedOwner(note, accountId: accountId)?.name?.trim(),
      readOnly:
          noteWriteAccess(note, accountId: accountId) ==
          NoteWriteAccess.denied,
    );
  }

  List<ConduitContextMenuAction> _buildNoteActions(Note note) {
    return buildNoteContextMenuActions(
      context: context,
      ref: ref,
      note: note,
      onEdit: _onNoteTap,
      onTogglePin: _togglePin,
      onDelete: _deleteNote,
    );
  }

  /// The rows the list shows, in order: Pinned, then Recent, each under a
  /// header that collapses it, as the Chats tab lists chats. Builders keep
  /// row construction lazy.
  List<Widget Function()> _listEntries({
    required AppLocalizations l10n,
    required List<Note> pinnedNotes,
    required List<Note> otherNotes,
  }) {
    final entries = <Widget Function()>[];
    var isFirst = true;
    bool nextIsFirst() {
      final first = isFirst;
      isFirst = false;
      return first;
    }

    if (pinnedNotes.isNotEmpty) {
      final showPinned = ref.watch(notesShowPinnedProvider);
      final first = nextIsFirst();
      entries.add(
        () => SidebarSectionHeader(
          key: const ValueKey<String>('notes-section-pinned'),
          title: l10n.pinned,
          isFirst: first,
          isExpanded: showPinned,
          onToggle: () => ref.read(notesShowPinnedProvider.notifier).toggle(),
        ),
      );
      if (showPinned) {
        for (final note in pinnedNotes) {
          entries.add(() => _buildNoteTile(note));
        }
      }
    }

    if (otherNotes.isNotEmpty) {
      final showRecent = ref.watch(notesShowRecentProvider);
      final first = nextIsFirst();
      entries.add(
        () => SidebarSectionHeader(
          key: const ValueKey<String>('notes-section-recent'),
          title: l10n.recent,
          isFirst: first,
          isExpanded: showRecent,
          onToggle: () => ref.read(notesShowRecentProvider.notifier).toggle(),
        ),
      );
      if (showRecent) {
        for (final note in otherNotes) {
          entries.add(() => _buildNoteTile(note));
        }
      }
    }
    return entries;
  }

  /// [list], which scrolls by [_scrollController], pulled down to refresh.
  Widget _refreshable(Widget list) {
    final primary = PrimaryScrollController(
      controller: _scrollController,
      child: RefreshIndicator.adaptive(
        edgeOffset: sidebarRefreshIndicatorEdgeOffset(context),
        onRefresh: () => _refreshNotes(includeHaptic: true),
        child: list,
      ),
    );
    return context.usesCupertinoChrome
        ? CupertinoScrollbar(controller: _scrollController, child: primary)
        : Scrollbar(controller: _scrollController, child: primary);
  }

  /// [child] over the whole page, which can still be pulled.
  Widget _filling(Widget child) => CustomScrollView(
    controller: _scrollController,
    primary: false,
    physics: platformAlwaysScrollablePhysics(context),
    slivers: [SliverFillRemaining(child: child)],
  );

  @override
  Widget build(BuildContext context) {
    super.build(context);
    // The Share action depends on this; watching rebuilds the menu when the
    // account's permissions arrive or change.
    ref.watch(workspaceCapabilitiesProvider);
    final l10n = AppLocalizations.of(context)!;
    final TextEditingController searchController =
        widget.searchController ??
        ref.watch(sidebarSearchFieldControllerProvider);

    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: searchController,
      builder: (context, value, _) {
        final query = value.text.trim();
        final notes = query.isEmpty
            ? ref.watch(notesListProvider)
            : ref.watch(filteredNotesProvider(query));

        return notes.when(
          data: (noteList) {
            if (noteList.isEmpty) {
              return _refreshable(
                _filling(
                  _buildEmptyState(
                    query.isEmpty ? l10n.noNotesYet : l10n.noNotesFound,
                  ),
                ),
              );
            }
            final pinnedNotes = noteList
                .where((note) => note.isPinned)
                .toList(growable: false);
            final otherNotes = noteList
                .where((note) => !note.isPinned)
                .toList(growable: false);
            final entries = _listEntries(
              l10n: l10n,
              pinnedNotes: pinnedNotes,
              otherNotes: otherNotes,
            );

            return _refreshable(
              ListView.builder(
                controller: _scrollController,
                primary: false,
                padding: EdgeInsets.only(
                  top: sidebarTabContentTopPadding(context),
                  bottom: sidebarTabContentBottomPadding(context),
                ),
                physics: platformAlwaysScrollablePhysics(context),
                itemCount: entries.length,
                itemBuilder: (context, index) => entries[index](),
              ),
            );
          },
          loading: () => const Center(child: AdaptiveProgressIndicator()),
          error: (err, _) => _refreshable(
            _filling(Center(child: Text(l10n.failedToLoadNotes))),
          ),
        );
      },
    );
  }
}

class _NoteListTile extends StatelessWidget {
  const _NoteListTile({
    required this.note,
    required this.selected,
    required this.onTap,
    required this.actions,
    this.ownerName,
    this.readOnly = false,
  });

  final Note note;
  final bool selected;
  final VoidCallback onTap;
  final List<ConduitContextMenuAction> actions;

  /// Who shared the note, when it is someone else's.
  final String? ownerName;

  /// The account may read but not change the note.
  final bool readOnly;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final title = note.title.isEmpty ? l10n.untitled : note.title;

    return ConduitContextMenu(
      actions: actions,
      previewBuilder: buildConversationTileContextPreview,
      child: ChatStyleSidebarTile(
        key: ValueKey<String>('note-sidebar-row-${note.id}'),
        selected: selected,
        onTap: onTap,
        semanticLabel: [
          title,
          if (ownerName case final owner?) l10n.sharedFolderOwner(owner),
          if (readOnly) l10n.readOnly,
          if (note.isPinned) l10n.pinned,
        ].join('. '),
        tintKey: ValueKey<String>('note-sidebar-selected-${note.id}'),
        pressedKey: ValueKey<String>('note-sidebar-pressed-${note.id}'),
        child: SidebarListTileContent(
          title: title,
          subtitle: ownerName == null
              ? null
              : l10n.sharedFolderOwner(ownerName!),
          selected: selected,
          titleFontWeight: FontWeight.w400,
          trailing: readOnly
              ? Icon(
                  Platform.isIOS ? CupertinoIcons.lock : Icons.lock_outline,
                  key: ValueKey<String>('note-sidebar-read-only-${note.id}'),
                  size: IconSize.xs,
                  color: theme.textSecondary,
                )
              : null,
        ),
      ),
    );
  }
}
