import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/features/navigation/providers/handed_back_chat.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAccountProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/chat/widgets/chat_share_sheet.dart';
import '../features/navigation/providers/conversation_selection_provider.dart';
import '../features/navigation/widgets/chats_drawer.dart'
    show openSidebarConversation;
import '../shared/services/navigation_service.dart';
import '../shared/utils/ui_utils.dart';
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
  // Another chat picked, a page gone to, New Chat (which, in the tabbed
  // layout, changes neither the route nor the selection), or another account
  // in charge, while a chat is read.
  whereShown: () => context.mounted
      ? (
          NavigationService.currentRoute,
          NavigationService.currentRouteRevision,
          ref.read(conversationSelectionProvider).generation,
          ref.read(activeConversationProvider)?.id,
          ref.read(primaryAccountProvider),
        )
      : null,
  openChat: (chat) async {
    if (!context.mounted) return;
    await openSidebarConversation(context, ref, chat);
  },
  shareChat: (chat) async {
    if (!context.mounted) return;
    await showChatShareSheet(context: context, conversation: chat);
  },
  cannotOpen: () {
    if (!context.mounted) return;
    UiUtils.showMessage(
      context,
      AppLocalizations.of(context)!.errorMessage,
      isError: true,
    );
  },
  orElse: orElse,
);
