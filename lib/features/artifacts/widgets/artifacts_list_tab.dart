import 'dart:async';

import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifacts.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/haptic_service.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/utils/platform_scroll_physics.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/conduit_loading.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../navigation/providers/sidebar_providers.dart';
import '../../navigation/providers/sidebar_tab_scroll_registry.dart';
import '../../navigation/widgets/conversation_tile.dart';
import '../services/artifact_page_opener.dart';

/// The pages models made for the account, as its Open WebUI server keeps them,
/// and those others share with it.
class ArtifactsListTab extends ConsumerStatefulWidget {
  const ArtifactsListTab({super.key, this.searchController});

  final TextEditingController? searchController;

  @override
  ConsumerState<ArtifactsListTab> createState() => _ArtifactsListTabState();
}

class _ArtifactsListTabState extends ConsumerState<ArtifactsListTab>
    with SidebarTabScrollRegistration<ArtifactsListTab> {
  final _scrollController = ScrollController();
  late final TextEditingController _search;
  Timer? _typed;

  /// Deleted with the press. One whose delete is refused is back in its place.
  final Set<String> _going = {};

  /// Not while another tab is shown: this one is kept under it.
  bool _onScreen = true;

  @override
  SidebarTabId get sidebarTabId => SidebarTabId.notes;

  @override
  ScrollController get sidebarScrollController => _scrollController;

  SavedArtifacts get _list => ref.read(savedArtifactsProvider.notifier);

  @override
  void initState() {
    super.initState();
    _search =
        widget.searchController ??
        ref.read(sidebarSearchFieldControllerProvider);
    _search.addListener(_searched);
    final known = ref.read(savedArtifactsProvider).hasValue;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_list.show(query: _search.text));
      // Kept from an earlier look: nothing tells of what was made since.
      if (known) unawaited(_list.refresh());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final shown = TickerMode.valuesOf(context).enabled;
    if (shown && !_onScreen) {
      // Nothing tells of what was made meanwhile.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _onScreen) unawaited(_list.refresh());
      });
    }
    _onScreen = shown;
  }

  @override
  void dispose() {
    _typed?.cancel();
    _search.removeListener(_searched);
    _scrollController.dispose();
    super.dispose();
  }

  void _searched() {
    _typed?.cancel();
    _typed = Timer(const Duration(milliseconds: 300), () {
      if (mounted) unawaited(_list.show(query: _search.text));
    });
  }

  Future<void> _refresh() async {
    ConduitHaptics.lightImpact();
    await _list.refresh();
  }

  void _open(SavedArtifact artifact) => unawaited(
    openArtifactPage(
      this,
      ref,
      MadeArtifact(id: artifact.id, title: artifact.title),
      shows: () => _onScreen && !_going.contains(artifact.id),
    ),
  );

  Future<void> _delete(SavedArtifact artifact) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n.artifactDeleteTitle(artifactName(artifact.title, l10n)),
      message: l10n.artifactDeleteMessage,
      confirmText: l10n.delete,
      isDestructive: true,
    );
    if (!confirmed || !mounted || _going.contains(artifact.id)) return;
    ConduitHaptics.mediumImpact();
    setState(() => _going.add(artifact.id));
    String? refused;
    try {
      await _list.delete(artifact.id);
    } on ArtifactRefusedException catch (error) {
      refused = error.reason == ArtifactRefusal.offline
          ? l10n.artifactDeleteOffline
          : l10n.artifactNotDeleted;
      // With another account by now, nobody is left to tell.
      if (error.reason == ArtifactRefusal.signedOut) refused = null;
    } on ArtifactNotOwnedException {
      refused = l10n.artifactNotDeleted;
    }
    if (!mounted) return;
    setState(() => _going.remove(artifact.id));
    if (refused != null) {
      AdaptiveSnackBar.show(
        context,
        message: refused,
        type: AdaptiveSnackBarType.error,
      );
    }
  }

  static String _whyUnread(ArtifactRefusal reason, AppLocalizations l10n) =>
      switch (reason) {
        ArtifactRefusal.offline => l10n.artifactsOffline,
        ArtifactRefusal.signedOut => l10n.artifactsSignedOut,
        ArtifactRefusal.notAllowed => l10n.artifactsNotAllowed,
        ArtifactRefusal.gone ||
        ArtifactRefusal.tooLarge ||
        ArtifactRefusal.failed => l10n.artifactsLoadFailed,
      };

  Widget _filter(SavedArtifactsShown shown, AppLocalizations l10n) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: Spacing.md,
      vertical: Spacing.xs,
    ),
    child: Wrap(
      spacing: Spacing.xs,
      runSpacing: Spacing.xs,
      children: [
        for (final (value, label) in [
          (SavedArtifactsShown.all, l10n.artifactsAll),
          (SavedArtifactsShown.mine, l10n.artifactsMine),
          (SavedArtifactsShown.shared, l10n.artifactsShared),
        ])
          AdaptiveChip.choice(
            label: Text(label),
            selected: shown == value,
            onSelected: (_) {
              ConduitHaptics.selectionClick();
              unawaited(_list.show(shown: value));
            },
          ),
      ],
    ),
  );

  Widget _row(
    SavedArtifact artifact, {
    required String? user,
    required bool opening,
    required AppLocalizations l10n,
  }) {
    final own = artifact.ownedBy(user);
    final title = artifactName(artifact.title, l10n);
    final about = [
      if (!own && artifact.ownerName.isNotEmpty)
        l10n.sharedFolderOwner(artifact.ownerName),
      if (artifact.updatedAt case final changed?)
        LocaleDisplayFormatters.date(l10n, changed.toLocal()),
    ].join(' · ');
    return ConduitContextMenu(
      actions: [
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.macwindow,
          sfSymbol: 'macwindow',
          materialIcon: Icons.web_asset_rounded,
          label: l10n.artifactOpen,
          onSelected: () async => _open(artifact),
        ),
        if (own)
          ConduitContextMenuAction(
            cupertinoIcon: CupertinoIcons.delete,
            sfSymbol: 'trash',
            materialIcon: Icons.delete_outline,
            label: l10n.delete,
            destructive: true,
            onSelected: () => _delete(artifact),
          ),
      ],
      previewBuilder: buildConversationTileContextPreview,
      child: ChatStyleSidebarTile(
        key: ValueKey<String>('artifact-row-${artifact.id}'),
        selected: false,
        onTap: () => _open(artifact),
        semanticLabel: [title, if (about.isNotEmpty) about].join('. '),
        child: SidebarListTileContent(
          title: title,
          subtitle: about.isEmpty ? null : about,
          selected: false,
          titleFontWeight: FontWeight.w400,
          trailing: opening
              ? const SizedBox.square(
                  dimension: IconSize.sm,
                  child: AdaptiveProgressIndicator(strokeWidth: 2),
                )
              : null,
        ),
      ),
    );
  }

  /// Words in the place of the list, with what can be done about it.
  Widget _state(
    String words, {
    String? hint,
    String? action,
    VoidCallback? onAction,
  }) {
    final theme = context.conduitTheme;
    return Padding(
      padding: const EdgeInsets.all(Spacing.lg),
      child: Column(
        children: [
          Text(
            words,
            style: AppTypography.sidebarSupportingStyle.copyWith(
              color: theme.textSecondary,
            ),
            textAlign: TextAlign.center,
          ),
          if (hint != null) ...[
            const SizedBox(height: Spacing.sm),
            Text(
              hint,
              style: AppTypography.sidebarSupportingStyle.copyWith(
                color: theme.textSecondary,
              ),
              textAlign: TextAlign.center,
            ),
          ],
          if (action != null) ...[
            const SizedBox(height: Spacing.md),
            ConduitButton(
              text: action,
              onPressed: onAction,
              isSecondary: true,
              isCompact: true,
            ),
          ],
        ],
      ),
    );
  }

  /// Under the rows: more to come, or why there isn't.
  /// It is built as it comes near the screen, and the next page read then.
  Widget _foot(SavedArtifactsData data, AppLocalizations l10n) {
    if (data.refusal case final reason?) {
      return _state(
        _whyUnread(reason, l10n),
        action: l10n.retry,
        onAction: () => unawaited(_list.refresh()),
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_list.loadMore());
    });
    return const Padding(
      padding: EdgeInsets.all(Spacing.md),
      child: Center(child: AdaptiveProgressIndicator()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final read = ref.watch(savedArtifactsProvider);
    final user = ref.watch(currentUserProvider2.select((user) => user?.id));
    final opening = ref.watch(artifactOpeningProvider);
    final data = read.value;
    final rows = [
      for (final item in data?.items ?? const <SavedArtifact>[])
        if (!_going.contains(item.id)) item,
    ];
    final hasFoot = data != null && (data.hasMore || data.refusal != null);

    final Widget? instead = switch (read) {
      AsyncError(:final error) => _state(
        _whyUnread(
          error is ArtifactRefusedException
              ? error.reason
              : ArtifactRefusal.failed,
          l10n,
        ),
        action: l10n.retry,
        onAction: () => unawaited(_list.refresh()),
      ),
      AsyncData(:final value) when rows.isEmpty => switch (value) {
        SavedArtifactsData(refusal: final reason?) => _state(
          _whyUnread(reason, l10n),
          action: l10n.retry,
          onAction: () => unawaited(_list.refresh()),
        ),
        _
            when value.query.isNotEmpty ||
                value.shown != SavedArtifactsShown.all =>
          _state(
            l10n.artifactsNoMatch,
            action: l10n.artifactsShowAll,
            onAction: () {
              _search.clear();
              unawaited(_list.show(query: '', shown: SavedArtifactsShown.all));
            },
          ),
        _ => _state(l10n.artifactsEmpty, hint: l10n.artifactsEmptyHint),
      },
      AsyncLoading() => const Center(child: AdaptiveProgressIndicator()),
      _ => null,
    };
    // What was chosen stays there while its list is read.
    final shown = data?.shown ?? _list.shown;
    // Nothing to choose from where there is none at all.
    final filters =
        rows.isNotEmpty || shown != SavedArtifactsShown.all || read.isLoading;

    final list = CustomScrollView(
      controller: _scrollController,
      primary: false,
      physics: platformAlwaysScrollablePhysics(context),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.only(top: sidebarTabContentTopPadding(context)),
          sliver: SliverToBoxAdapter(
            child: filters ? _filter(shown, l10n) : null,
          ),
        ),
        if (instead != null)
          SliverPadding(
            padding: const EdgeInsets.only(top: Spacing.xl),
            sliver: SliverToBoxAdapter(child: instead),
          )
        else
          SliverList.builder(
            itemCount: rows.length + (hasFoot ? 1 : 0),
            itemBuilder: (context, index) => index == rows.length
                ? _foot(data!, l10n)
                : _row(
                    rows[index],
                    user: user,
                    opening:
                        identical(opening?.place, this) &&
                        opening?.artifact.id == rows[index].id,
                    l10n: l10n,
                  ),
          ),
        SliverPadding(
          padding: EdgeInsets.only(
            bottom: sidebarTabContentBottomPadding(context),
          ),
        ),
      ],
    );
    return SidebarTabScrollbar(
      builder: (child) => RawScrollbar(
        controller: _scrollController,
        thickness: 3,
        radius: const Radius.circular(1.5),
        thumbColor: context.conduitTheme.textSecondary.withValues(alpha: 0.4),
        child: child,
      ),
      child: PrimaryScrollController(
        controller: _scrollController,
        child: ConduitRefreshIndicator(
          edgeOffset: sidebarRefreshIndicatorEdgeOffset(context),
          onRefresh: _refresh,
          child: list,
        ),
      ),
    );
  }
}
