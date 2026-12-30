import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/features/navigation/providers/handed_back_chat.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show personInChargeProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/chat/widgets/chat_share_sheet.dart';
import '../features/navigation/providers/conversation_selection_provider.dart';
import '../features/hermes/widgets/hermes_bot_tile.dart' show openHermesBot;
import '../features/hermes/widgets/hermes_jobs_sheet.dart'
    show showHermesJobsSheet;
import '../features/hermes/widgets/hermes_room_create_sheet.dart'
    show showHermesRoomCreateSheet;
import '../features/hermes/widgets/hermes_rooms_section.dart'
    show openHermesRoom;
import '../features/hermes/widgets/hermes_session_tile.dart'
    show HermesSessionOpenOutcome, openHermesSessionById;
import '../features/navigation/utils/sidebar_create_action.dart'
    show
        NewChatStart,
        startNewChatFromNativeDrawer,
        startNewHermesChatFromNativeDrawer;
import '../features/navigation/providers/sidebar_providers.dart'
    show
        closeSidebarSearch,
        sidebarHistoryTabProvider,
        sidebarNavigationSnapshotProvider;
import '../features/navigation/utils/open_listed_chat.dart';
import '../features/navigation/widgets/chats_drawer.dart'
    show showSidebarFolderPage;
import '../features/navigation/widgets/drawer_shell_page.dart'
    show openAppSettings;
import '../features/navigation/widgets/sidebar_page.dart'
    show openSidebarDestinationPage;
import '../shared/services/navigation_service.dart';
import '../shared/utils/ui_utils.dart';
import 'conduit_platform_apis.g.dart' show PlatformNativeDrawerHandOffOutcome;
import 'native_drawer.dart';
import 'native_screens.dart';

/// Opens the screen [entry] stands for: natively where the core's rule says
/// so (a build with native screens, an iPhone, the person's choice), and
/// otherwise, or when the native one cannot show, through [openFlutter].
Future<void> openSwitchableScreen(
  BuildContext context,
  WidgetRef ref,
  NativeScreenEntry entry, {
  required Future<void> Function() openFlutter,
}) async {
  final screen = NativeScreen.forEntry(entry);
  if (!kNativeScreensBuilt || screen == null) return openFlutter();
  final offered = await NativeScreens.instance.offered();
  if (!context.mounted) return;
  if (!opensNatively(entry, offered: offered)) return openFlutter();
  await presentNativeScreen(context, ref, screen, orElse: openFlutter);
}

/// Shows [screen] over Flutter. A chat it hands back opens as a tap in the
/// sidebar's Chats list opens one, or is shared as the list's menu shares
/// it, once the screen has gone; one that cannot open here (the core's
/// `resolveHandedBackChat`) says so.
Future<NativeScreenOutcome> presentNativeScreen(
  BuildContext context,
  WidgetRef ref,
  NativeScreen screen, {
  Future<void> Function()? orElse,
}) => NativeScreens.instance.present(
  screen,
  resolveChat: (chatId, {required sharing}) => context.mounted
      ? resolveHandedBackChat(ref, chatId, sharing: sharing)
      : null,
  whereShown: () => whereFlutterShows(context, ref),
  openChat: (chat) async {
    if (!context.mounted) return;
    await openSidebarConversation(context, ref, chat, page: false);
  },
  shareChat: (chat) async {
    if (!context.mounted) return;
    await showChatShareSheet(context: context, conversation: chat);
  },
  cannotOpen: () => _sayCannotOpen(context),
  orElse: orElse,
);

/// What the native drawer hands off goes where the sidebar's own controls
/// take it: a chat opens as a tap in its Chats list opens one, New Chat as
/// the button of the history the drawer shows does, Settings as its button
/// does, a folder as its row does, Notes, Terminal and Channels as the
/// sliding sidebar's rows open their full pages, in either layout, a Hermes
/// session as its row in the Hermes history does, and the switcher's choice
/// as the sliding sidebar's switcher sets it.
NativeDrawerHandOffs nativeDrawerHandOffs(
  BuildContext context,
  WidgetRef ref,
) => NativeDrawerHandOffs(
  resolveChat: (chatId) =>
      context.mounted ? resolveHandedBackChat(ref, chatId) : null,
  openChat: (chat) async {
    if (!context.mounted) return PlatformNativeDrawerHandOffOutcome.cancelled;
    return switch (await openSidebarConversation(
      context,
      ref,
      chat,
      page: false,
    )) {
      ConversationSelectionDisposition.committed =>
        PlatformNativeDrawerHandOffOutcome.committed,
      ConversationSelectionDisposition.canceled =>
        PlatformNativeDrawerHandOffOutcome.cancelled,
      ConversationSelectionDisposition.failed =>
        PlatformNativeDrawerHandOffOutcome.failed,
    };
  },
  cannotOpen: () => _sayCannotOpen(context),
  newChat: () async {
    if (!context.mounted) return PlatformNativeDrawerHandOffOutcome.cancelled;
    return switch (await startNewChatFromNativeDrawer(context, ref)) {
      NewChatStart.started => PlatformNativeDrawerHandOffOutcome.committed,
      NewChatStart.overtaken => PlatformNativeDrawerHandOffOutcome.cancelled,
      NewChatStart.failed => PlatformNativeDrawerHandOffOutcome.failed,
    };
  },
  openSettings: () => openAppSettings(ref),
  openFolder: (folderId) {
    if (!context.mounted) return PlatformNativeDrawerHandOffOutcome.cancelled;
    showSidebarFolderPage(ref, folderId);
    return PlatformNativeDrawerHandOffOutcome.committed;
  },
  openDestination: (destination) {
    if (!context.mounted) return PlatformNativeDrawerHandOffOutcome.cancelled;
    if (!ref
        .read(sidebarNavigationSnapshotProvider)
        .tabs
        .contains(destination)) {
      _sayCannotOpen(context);
      return PlatformNativeDrawerHandOffOutcome.failed;
    }
    openSidebarDestinationPage(context, ref, destination, selectTab: false);
    return PlatformNativeDrawerHandOffOutcome.committed;
  },
  resolveSharedChat: (chatId) => context.mounted
      ? resolveHandedBackChat(ref, chatId, sharing: true)
      : null,
  shareChat: (chat) {
    if (!context.mounted) return;
    unawaited(showChatShareSheet(context: context, conversation: chat));
  },
  openHermesSession: (sessionId) async {
    if (!context.mounted) return PlatformNativeDrawerHandOffOutcome.cancelled;
    // As a chat's lookup: dropped when the person went elsewhere meanwhile.
    final shownAsked = whereFlutterShows(context, ref);
    final opened = await openHermesSessionById(
      context,
      ref,
      sessionId,
      stillWanted: () => whereFlutterShows(context, ref) == shownAsked,
    );
    return switch (opened) {
      HermesSessionOpenOutcome.opened =>
        PlatformNativeDrawerHandOffOutcome.committed,
      HermesSessionOpenOutcome.overtaken =>
        PlatformNativeDrawerHandOffOutcome.cancelled,
      HermesSessionOpenOutcome.failed =>
        PlatformNativeDrawerHandOffOutcome.failed,
    };
  },
  newHermesChat: () async {
    if (!context.mounted) return PlatformNativeDrawerHandOffOutcome.cancelled;
    await startNewHermesChatFromNativeDrawer(context, ref);
    return PlatformNativeDrawerHandOffOutcome.committed;
  },
  selectHistory: (history) {
    if (!context.mounted) return;
    closeSidebarSearch(ref);
    ref.read(sidebarHistoryTabProvider.notifier).select(history);
  },
  openScheduledAgents: () {
    if (!context.mounted) return;
    unawaited(showHermesJobsSheet(context));
  },
  openHermesBot: (name) async {
    if (!context.mounted) return PlatformNativeDrawerHandOffOutcome.cancelled;
    // As a chat's lookup: dropped when the person went elsewhere meanwhile.
    final shownAsked = whereFlutterShows(context, ref);
    final opened = await openHermesBot(
      context,
      ref,
      name,
      stillWanted: () => whereFlutterShows(context, ref) == shownAsked,
    );
    if (opened == null) {
      // The bot's row was there when the drawer read the roster: say what
      // its row says when its chat cannot open.
      if (context.mounted) {
        UiUtils.showMessage(
          context,
          AppLocalizations.of(context)!.hermesSessionLoadFailed,
          isError: true,
        );
      }
      return PlatformNativeDrawerHandOffOutcome.failed;
    }
    return switch (opened) {
      HermesSessionOpenOutcome.opened =>
        PlatformNativeDrawerHandOffOutcome.committed,
      HermesSessionOpenOutcome.overtaken =>
        PlatformNativeDrawerHandOffOutcome.cancelled,
      HermesSessionOpenOutcome.failed =>
        PlatformNativeDrawerHandOffOutcome.failed,
    };
  },
  openHermesRoom: (roomId) {
    if (!context.mounted) return PlatformNativeDrawerHandOffOutcome.cancelled;
    openHermesRoom(context, roomId);
    return PlatformNativeDrawerHandOffOutcome.committed;
  },
  newHermesRoom: () {
    if (!context.mounted) return;
    unawaited(showHermesRoomCreateSheet(context));
  },
  whereShown: () => whereFlutterShows(context, ref),
);

/// What Flutter shows, to drop a chat looked up for too long: another chat
/// picked, a page gone to, New Chat (which, in the tabbed layout, changes
/// neither the route nor the selection), or another account in charge,
/// while a chat is read.
Object? whereFlutterShows(BuildContext context, WidgetRef ref) =>
    context.mounted
    ? (
        NavigationService.currentRoute,
        NavigationService.currentRouteRevision,
        ref.read(conversationSelectionProvider).generation,
        ref.read(activeConversationProvider)?.id,
        ref.read(personInChargeProvider),
      )
    : null;

void _sayCannotOpen(BuildContext context) {
  if (!context.mounted) return;
  UiUtils.showMessage(
    context,
    AppLocalizations.of(context)!.errorMessage,
    isError: true,
  );
}
