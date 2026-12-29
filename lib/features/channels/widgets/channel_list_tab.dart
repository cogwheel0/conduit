import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/l10n/app_localizations.dart';

import 'package:conduit_core/features/channels/utils/channel_actions.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/read_settled.dart';

import '../utils/channel_presentation.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/services/navigation_service.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import '../../navigation/providers/sidebar_search_providers.dart';
import '../../navigation/providers/sidebar_tab_scroll_registry.dart';

import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';

import '../../navigation/widgets/conversation_tile.dart';
import '../../navigation/utils/sidebar_create_action.dart';

import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../utils/channel_request_owner.dart';
import 'channel_form_dialog.dart';

/// Sidebar tab that lists all channels with search and create support.
class ChannelListTab extends ConsumerStatefulWidget {
  const ChannelListTab({super.key, this.searchController});

  final TextEditingController? searchController;

  @override
  ConsumerState<ChannelListTab> createState() => _ChannelListTabState();
}

class _ChannelListTabState extends ConsumerState<ChannelListTab>
    with
        AutomaticKeepAliveClientMixin,
        SidebarTabScrollRegistration<ChannelListTab> {
  static final _channelRoutePattern = RegExp(r'^/channel/(.+)$');

  String? _activeChannelId;
  final ScrollController _scrollController = ScrollController();

  /// Retry was pressed, and is not answered yet.
  bool _retrying = false;

  @override
  SidebarTabId get sidebarTabId => SidebarTabId.channels;

  @override
  ScrollController get sidebarScrollController => _scrollController;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _activeChannelId = _parseChannelId(_currentPath);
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

  static String? _parseChannelId(String location) =>
      _channelRoutePattern.firstMatch(location)?.group(1);

  void _onRouteChanged() {
    final newId = _parseChannelId(_currentPath);
    if (newId != _activeChannelId) {
      setState(() => _activeChannelId = newId);
    }
  }

  void _onChannelTap(Channel channel) {
    closeSidebarDrawerIfOverlay(context);
    NavigationService.router.go('/channel/${channel.id}');
  }

  /// The notification setting of [channel], as in Open WebUI's ChannelMenu:
  /// every message, or mentions only. The current choice carries a check.
  List<ConduitContextMenuAction> _buildNotificationActions(
    Channel channel,
    AppLocalizations l10n,
  ) {
    final muted = channel.isChannelMuted;
    return [
      ConduitContextMenuAction(
        cupertinoIcon: muted ? CupertinoIcons.bell : CupertinoIcons.checkmark,
        sfSymbol: muted ? 'bell' : 'checkmark',
        materialIcon: muted
            ? Icons.notifications_none_rounded
            : Icons.check_rounded,
        label: l10n.channelNotifyAllMessages,
        onSelected: () async => _setChannelMuted(channel, false),
      ),
      ConduitContextMenuAction(
        cupertinoIcon: muted
            ? CupertinoIcons.checkmark
            : CupertinoIcons.bell_slash,
        sfSymbol: muted ? 'checkmark' : 'bell.slash',
        materialIcon: muted
            ? Icons.check_rounded
            : Icons.notifications_off_outlined,
        label: l10n.channelNotifyMentionsOnly,
        onSelected: () async => _setChannelMuted(channel, true),
      ),
    ];
  }

  List<ConduitContextMenuAction> _buildChannelActions(Channel channel) {
    final l10n = AppLocalizations.of(context)!;
    final notificationActions = _buildNotificationActions(channel, l10n);
    if (channel.isDm) {
      return [
        ...notificationActions,
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.xmark,
          sfSymbol: 'xmark',
          materialIcon: Icons.close_rounded,
          label: l10n.channelLeave,
          onSelected: () async => _leaveChannel(channel),
        ),
      ];
    }

    final user = ref.read(currentUserProvider2);
    final actions = channelActions(
      channel,
      userId: user?.id,
      admin: user?.role == 'admin',
    );
    if (!actions.edit) {
      return notificationActions;
    }

    return [
      ...notificationActions,
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.gear,
        sfSymbol: 'gearshape',
        materialIcon: Icons.settings_rounded,
        label: l10n.channelEdit,
        onSelected: () async => _editChannel(channel),
      ),
    ];
  }

  Future<void> _setChannelMuted(Channel channel, bool muted) async {
    if (channel.isChannelMuted == muted) return;
    final l10n = AppLocalizations.of(context)!;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    try {
      await ref
          .read(channelsListProvider.notifier)
          .updateMuted(channel.id, muted);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'mute-channel-failed',
        scope: 'channels/list-tab',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted ||
          !isChannelRequestOwnerCurrent(
            ref: ref,
            api: api,
            authSessionEpoch: authSessionEpoch,
          )) {
        return;
      }
      _showChannelActionError(l10n.errorMessage);
    }
  }

  Future<void> _leaveChannel(Channel channel) async {
    final l10n = AppLocalizations.of(context)!;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n.channelLeave,
      message: l10n.channelLeaveConfirm,
    );
    if (!confirmed ||
        !mounted ||
        !isChannelRequestOwnerCurrent(
          ref: ref,
          api: api,
          authSessionEpoch: authSessionEpoch,
        )) {
      return;
    }
    try {
      await api.updateMemberActiveStatus(channel.id, isActive: false);
      if (!mounted ||
          !isChannelRequestOwnerCurrent(
            ref: ref,
            api: api,
            authSessionEpoch: authSessionEpoch,
          )) {
        return;
      }
      ref.read(channelsListProvider.notifier).removeChannel(channel.id);
      if (_activeChannelId == channel.id) {
        ref.read(activeChannelProvider.notifier).clear();
        NavigationService.router.go(Routes.chat);
      }
    } catch (error, stackTrace) {
      DebugLogger.error(
        'leave-channel-failed',
        scope: 'channels/list-tab',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted ||
          !isChannelRequestOwnerCurrent(
            ref: ref,
            api: api,
            authSessionEpoch: authSessionEpoch,
          )) {
        return;
      }
      _showChannelActionError(l10n.errorMessage);
    }
  }

  Future<void> _editChannel(Channel channel) async {
    final l10n = AppLocalizations.of(context)!;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final result = await showEditChannelFormDialog(context, channel: channel);
    if (result == null ||
        !mounted ||
        !isChannelRequestOwnerCurrent(
          ref: ref,
          api: api,
          authSessionEpoch: authSessionEpoch,
        )) {
      return;
    }
    try {
      final json = await editChannel(
        api,
        channel.id,
        shown: channel,
        name: result.name,
        description: result.description,
        isPrivate: result.isPrivate,
      );
      final updated = Channel.fromJson(json);
      if (!mounted ||
          !isChannelRequestOwnerCurrent(
            ref: ref,
            api: api,
            authSessionEpoch: authSessionEpoch,
          )) {
        return;
      }
      ref.read(channelsListProvider.notifier).applyEditResponse(updated);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'edit-channel-failed',
        scope: 'channels/list-tab',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted ||
          !isChannelRequestOwnerCurrent(
            ref: ref,
            api: api,
            authSessionEpoch: authSessionEpoch,
          )) {
        return;
      }
      _showChannelActionError(l10n.errorMessage);
    }
  }

  /// Says [message] while the list is on screen: another page, sidebar tab
  /// or a closed sidebar keeps it mounted out of sight.
  void _showChannelActionError(String message) {
    if (!NavigationService.isShowing(context) ||
        !DrawerChromeCompositionScope.isOpenAround(context)) {
      return;
    }
    AdaptiveSnackBar.show(context, message: message);
  }

  Future<void> _retry() async {
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() => _retrying = true);
    try {
      // A read that began meanwhile may answer in place of this one.
      await readFirstAnswer(
        container,
        channelsListProvider,
        ask: container.read(channelsListProvider.notifier).refresh,
      );
    } on Object {
      // The tab says so.
    }
    if (mounted) setState(() => _retrying = false);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l10n = AppLocalizations.of(context)!;
    final channelsAsync = ref.watch(channelsListProvider);
    final TextEditingController searchController =
        widget.searchController ??
        ref.watch(sidebarSearchFieldControllerProvider);

    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: searchController,
      builder: (context, value, _) {
        final queryLower = value.text.trim().toLowerCase();

        return channelsAsync.whenRead(
          retryPressed: _retrying,
          data: (channels) {
            final filtered = queryLower.isEmpty
                ? channels
                : channels
                      .where(
                        (c) => channelMatchesQuery(
                          c,
                          queryLower,
                          fallback: l10n.channelUnknownMember,
                        ),
                      )
                      .toList();

            if (filtered.isEmpty) {
              return ConduitEmptyState(
                icon: queryLower.isEmpty ? Icons.tag : Icons.search_off,
                title: l10n.channelEmptyState,
                message: queryLower.isEmpty
                    ? l10n.channelEmptyHint
                    : l10n.tryDifferentSearch,
                isCompact: true,
                action: queryLower.isEmpty
                    ? ConduitButton(
                        text: l10n.channelCreateTitle,
                        icon: Icons.add,
                        isCompact: true,
                        onPressed: () =>
                            channelSidebarCreateAction.run(context, ref),
                      )
                    : null,
              );
            }

            final list = ListView.builder(
              controller: _scrollController,
              primary: false,
              itemCount: filtered.length,
              padding: EdgeInsets.only(
                top: sidebarTabContentTopPadding(context),
                bottom: sidebarTabContentBottomPadding(context),
              ),
              itemBuilder: (context, index) {
                final ch = filtered[index];
                return _ChannelTile(
                  channel: ch,
                  selected: ch.id == _activeChannelId,
                  onTap: () => _onChannelTap(ch),
                  actions: _buildChannelActions(ch),
                );
              },
            );
            final refreshable = RefreshIndicator.adaptive(
              edgeOffset: sidebarRefreshIndicatorEdgeOffset(context),
              onRefresh: () async {
                ConduitHaptics.lightImpact();
                await ref.read(channelsListProvider.notifier).refresh();
              },
              child: list,
            );
            final primary = PrimaryScrollController(
              controller: _scrollController,
              child: refreshable,
            );
            return context.usesCupertinoChrome
                ? CupertinoScrollbar(
                    controller: _scrollController,
                    child: primary,
                  )
                : Scrollbar(controller: _scrollController, child: primary);
          },
          loading: () => const Center(child: AdaptiveProgressIndicator()),
          error: (err, _) => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(l10n.channelLoadError),
                const SizedBox(height: 8),
                ConduitTextButton(
                  onPressed: _retry,
                  text: l10n.retry,
                  isPrimary: true,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ChannelTile extends ConsumerWidget {
  const _ChannelTile({
    required this.channel,
    required this.selected,
    required this.onTap,
    required this.actions,
  });

  final Channel channel;
  final bool selected;
  final VoidCallback onTap;
  final List<ConduitContextMenuAction> actions;

  IconData _channelIcon() => channelIcon(channel);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final muted = channel.isChannelMuted;
    // A channel set to mentions only shows no unread badge, as in Open WebUI.
    final unread = muted ? 0 : channel.unreadCount;

    final displayName = channelDisplayName(
      channel,
      fallback: l10n.channelUnknownMember,
    );
    final description = channel.description.isEmpty
        ? null
        : channel.description;
    final semanticLabel = [
      displayName,
      ?description,
      if (muted) l10n.channelNotifyMentionsOnly,
      if (unread > 0) l10n.channelUnreadCount(unread),
    ].join('. ');

    final tile = ChatStyleSidebarTile(
      key: ValueKey<String>('channel-sidebar-row-${channel.id}'),
      selected: selected,
      onTap: onTap,
      semanticLabel: semanticLabel,
      tintKey: ValueKey<String>('channel-sidebar-selected-${channel.id}'),
      pressedKey: ValueKey<String>('channel-sidebar-pressed-${channel.id}'),
      child: SidebarListTileContent(
        leading: Icon(
          _channelIcon(),
          color: selected ? theme.textPrimary : theme.textSecondary,
          size: IconSize.listItem,
        ),
        title: displayName,
        selected: selected,
        subtitle: description,
        trailing: unread <= 0
            ? null
            : Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.primary,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  unread > 99
                      ? '99+'
                      : LocaleDisplayFormatters.integer(context, unread),
                  style: AppTypography.sidebarBadgeStyle.copyWith(
                    color: Theme.of(context).colorScheme.onPrimary,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
      ),
    );

    return ConduitContextMenu(
      actions: actions,
      previewBuilder: buildConversationTileContextPreview,
      // A muted channel is dimmed, as in Open WebUI's sidebar.
      child: Opacity(opacity: muted ? 0.6 : 1, child: tile),
    );
  }
}
