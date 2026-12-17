import 'dart:async';

import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/features/chat/utils/unlisted_chat_navigation.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/unlisted_chat.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../navigation/widgets/chats_drawer.dart'
    show openSidebarConversation;

/// Opens a sub-agent report's own chat on the chat page, as a chat from the
/// list opens: a read that fails (offline) is said and offered again, and
/// the chat on screen stays.
Future<void> openSubAgentChat(
  BuildContext context,
  WidgetRef ref,
  ServerWrittenRow row,
) => openSidebarConversation(
  context,
  ref,
  subAgentChatToOpen(row.chatId!, title: row.title),
);

/// Back on an unlisted chat's page: opens the chat it was started from,
/// which keeps its place. False when the chat on screen is not one.
bool returnFromUnlistedChat(BuildContext context, WidgetRef ref) {
  final parent = unlistedChatParentToOpen(
    ref.read(activeConversationProvider),
    ref.read(conversationsProvider).asData?.value ?? const <Conversation>[],
  );
  if (parent == null) return false;
  unawaited(openSidebarConversation(context, ref, parent));
  return true;
}

/// The top bar's way back from an unlisted chat, in place of the sidebar
/// button; null on any other chat.
Widget? unlistedChatBackButton(
  BuildContext context,
  WidgetRef ref, {
  Color? iconColor,
}) {
  if (unlistedChatParentId(ref.watch(activeConversationProvider)) == null) {
    return null;
  }
  return ConduitAdaptiveAppBarIconButton(
    key: const ValueKey<String>('unlisted-chat-back'),
    icon: UiUtils.backIcon,
    iosSymbol: 'chevron.left',
    semanticLabel: AppLocalizations.of(context)!.back,
    iconColor: iconColor,
    onPressed: () => returnFromUnlistedChat(context, ref),
  );
}

/// What stands in for the composer on a chat this person cannot write to.
String readOnlyChatNotice(AppLocalizations l10n, Conversation? chat) =>
    isUnlistedChat(chat) ? l10n.readOnly : l10n.readOnlySharedChat;
