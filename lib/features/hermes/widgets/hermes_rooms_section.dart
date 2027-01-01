import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/providers/hermes_failed_lists.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_lists_return.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_read_state.dart'
    show hermesMarkAllReadProvider;
import 'package:conduit_core/features/hermes/providers/hermes_room_names.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_seen.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show hermesSignedOut;
import 'package:conduit_core/features/hermes/services/hermes_room_projection.dart';

import '../../../core/services/haptic_service.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/on_screen_scope.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../navigation/widgets/sidebar_disclosure.dart';
import '../../navigation/widgets/conversation_tile.dart';
import 'hermes_list_load_error.dart';
import 'hermes_room_avatars.dart';
import 'hermes_room_create_sheet.dart';

/// Opens [roomId] in the main pane, like a chat.
void openHermesRoom(BuildContext context, String roomId) {
  closeSidebarDrawerIfOverlay(context);
  NavigationService.router.go(Routes.hermesRoomPath(roomId));
}

/// The Hermes tab's Rooms section: the gateway's Group Chats, and "+" to
/// seat bots in a new one. Absent where Hermes has no rooms to offer.
class HermesRoomsSection extends ConsumerWidget {
  const HermesRoomsSection({super.key, this.tellFailure = true, this.menu});

  /// Whether to say that the rooms could not be read.
  final bool tellFailure;

  /// Stands at the header's end.
  final Widget? menu;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.watch(hermesApiServiceProvider);
    final capabilitiesAsync = ref.watch(hermesRoomCapabilitiesProvider);
    final capabilities = hermesStillRead(service, capabilitiesAsync);
    if (capabilities == null && !capabilitiesAsync.hasError) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }
    final roomsAsync = ref.watch(hermesRoomsProvider);
    if (OnScreenScope.of(context)) ref.watch(hermesRoomsOnScreenProvider);
    final names = ref.watch(hermesRoomNamesProvider);
    final leaving = ref.watch(hermesRoomsLeavingProvider);
    final rooms = [
      for (final HermesRoom room
          in hermesStillRead(service, roomsAsync) ?? const [])
        if (!leaving.contains(room.id)) hermesRoomNamed(room, names),
    ];
    final bots =
        hermesStillRead(service, ref.watch(hermesBotsProvider)) ??
        const <HermesBot>[];
    final canCreate =
        capabilities != null && hermesRoomsCanCreate(capabilities, bots);
    final returning = ref.watch(hermesListsReturningProvider);
    final failed =
        tellFailure &&
        (capabilitiesAsync.hasError &&
                !returning.contains(hermesRoomCapabilitiesProvider) ||
            roomsAsync.hasError && !returning.contains(hermesRoomsProvider));
    if (rooms.isEmpty && !canCreate && !failed) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }
    final expanded = ref.watch(hermesShowRoomsProvider);
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: _RoomsHeader(
            count: rooms.length,
            expanded: expanded,
            onToggle: () {
              ConduitHaptics.selectionClick();
              ref.read(hermesShowRoomsProvider.notifier).toggle();
            },
            onCreate: canCreate
                ? () => showHermesRoomCreateSheet(context)
                : null,
            menu: menu,
          ),
        ),
        if (failed)
          SliverToBoxAdapter(
            child: HermesListLoadError(
              key: const ValueKey<String>('hermes-rooms-error'),
              error: hermesSignedOut(roomsAsync.error)
                  ? roomsAsync.error
                  : capabilitiesAsync.error ?? roomsAsync.error,
              message: AppLocalizations.of(context)!.hermesRoomsLoadError,
              onRetry: () => readFailedHermesListsAgain(
                ProviderScope.containerOf(context),
                [hermesRoomCapabilitiesProvider, hermesRoomsProvider],
              ),
            ),
          ),
        if (expanded)
          SliverPadding(
            padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
            sliver: SliverList.builder(
              itemCount: rooms.length,
              itemBuilder: (context, index) =>
                  HermesRoomTile(room: rooms[index]),
            ),
          ),
      ],
    );
  }
}

class _RoomsHeader extends StatelessWidget {
  const _RoomsHeader({
    required this.count,
    required this.expanded,
    required this.onToggle,
    this.onCreate,
    this.menu,
  });

  final int count;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback? onCreate;
  final Widget? menu;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.md,
        Spacing.md,
        Spacing.sm,
        Spacing.xs,
      ),
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              key: const ValueKey<String>('hermes-rooms-header'),
              behavior: HitTestBehavior.opaque,
              onTap: onToggle,
              child: Row(
                children: [
                  Icon(
                    sidebarSectionDisclosureIcon(expanded),
                    color: theme.iconSecondary,
                    size: IconSize.listItem,
                  ),
                  const SizedBox(width: Spacing.xxs),
                  Text(
                    l10n.hermesRoomsTitle,
                    style: AppTypography.labelStyle.copyWith(
                      color: theme.textSecondary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (count > 0) ...[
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
          ),
          if (onCreate != null)
            ConduitIconButton(
              key: const ValueKey<String>('hermes-rooms-create'),
              icon: Icons.add_rounded,
              tooltip: l10n.hermesRoomNew,
              iconColor: theme.iconSecondary,
              isCompact: true,
              onPressed: onCreate,
            ),
          ?menu,
        ],
      ),
    );
  }
}

/// One room in the sidebar: its bots' faces, name, and when it was last
/// active.
class HermesRoomTile extends ConsumerWidget {
  const HermesRoomTile({super.key, required this.room});

  final HermesRoom room;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final selected = ref.watch(hermesOpenRoomProvider) == room.id;
    final unread =
        !ref.watch(hermesMarkAllReadProvider) &&
        hermesRoomShowsUnread(
          room,
          ref.watch(hermesRoomSeenProvider),
          shown: selected,
        );
    final updated = room.updatedAt;
    final subtitle = [
      l10n.hermesRoomBotCount(room.members.length),
      if (updated != null)
        hermesRoomActivityLabel(updated, context: context),
    ].join(' · ');
    return ChatStyleSidebarTile(
      key: ValueKey<String>('hermes-room-tile-${room.id}'),
      selected: selected,
      semanticLabel: [
        room.name,
        if (unread) l10n.chatUnreadState,
        subtitle,
      ].join('. '),
      onTap: () => openHermesRoom(context, room.id),
      child: SidebarListTileContent(
        title: room.name,
        subtitle: subtitle,
        selected: selected,
        unread: unread,
        leading: HermesRoomAvatarStack(members: room.members),
      ),
    );
  }
}

/// When a room was last active, by the core's rule
/// ([formatHermesRoomActivity]), in the app's language.
String hermesRoomActivityLabel(
  DateTime at, {
  required BuildContext context,
  DateTime? now,
}) => formatHermesRoomActivity(
  at,
  yesterday: AppLocalizations.of(context)!.yesterday,
  locale: Localizations.localeOf(context).toLanguageTag(),
  now: now,
);
