import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/models/conversation.dart';

import '../models/app_notification.dart';
import '../models/notification_scope.dart';
import 'active_view_tracker.dart';

/// The thread [notification] is listed under: the iOS thread identifier and
/// the Android group, `<scope>|<group>`, as the push extension and receiver
/// build it (docs/push/PROTOCOL.md §2). A push and the app's own
/// notification for one chat share it, and two accounts never do.
String notificationThreadOf(AppNotification notification) {
  final group = notification.group;
  return group == null || group.isEmpty
      ? notification.scope
      : '${notification.scope}|$group';
}

/// The threads of what [view] shows, whose notifications are stale once it
/// is on screen: those [ActiveView.isViewing] counts as on screen.
Set<String> notificationThreadsOnScreen(ActiveView view) {
  final accountId = view.openWebUiAccountId;
  final account = accountId == null
      ? null
      : NotificationScope.openWebUi(accountId).value;
  final chatId = view.chatId;
  final channelId = view.channelId;
  final connectionId = view.hermesConnectionId;
  final sessionId = view.hermesSessionId;
  return {
    if (chatId != null) ...[
      if (account != null) '$account|chat:$chatId',
      '${const NotificationScope.direct().value}|chat:$chatId',
    ],
    if (account != null && channelId != null) '$account|channel:$channelId',
    if (connectionId != null && sessionId != null)
      '${NotificationScope.hermes(connectionId).value}|hermes:$sessionId',
  };
}

/// The threads of the chats [next] shows read that [previous] did not: a
/// chat read through its latest message whose read time moved on, here or
/// on another device. A chat that only came into the list, or whose read
/// time stayed, is left: its notifications may be newer than what the list
/// holds. [openWebUiAccountId] is the account the list is of.
Set<String> notificationThreadsOfReadChats(
  List<Conversation>? previous,
  List<Conversation> next, {
  required String? openWebUiAccountId,
}) {
  if (previous == null || identical(previous, next)) return const {};
  Map<String, Conversation>? before;
  final threads = <String>{};
  for (var i = 0; i < next.length; i++) {
    final chat = next[i];
    if (i < previous.length && identical(previous[i], chat)) continue;
    final read = chat.lastReadAt;
    if (read == null || isConversationUnread(chat)) continue;
    before ??= {for (final c in previous) c.id: c};
    final was = before[chat.id];
    if (was == null) continue;
    final wasRead = was.lastReadAt;
    if (wasRead != null && !read.isAfter(wasRead)) continue;
    final thread = _chatThread(chat, openWebUiAccountId);
    if (thread != null) threads.add(thread);
  }
  return threads;
}

/// A listed chat's thread. A Hermes session's or a temporary chat's
/// (`local:` ids) and a LibreChat chat's have none here.
String? _chatThread(Conversation chat, String? openWebUiAccountId) {
  if (chat.id.isEmpty || chat.id.startsWith('local:')) return null;
  final NotificationScope scope;
  switch (chatStorageFromConversation(chat)) {
    case ChatStorageKind.libreChat:
      return null;
    case ChatStorageKind.directLocal:
      scope = const NotificationScope.direct();
    case ChatStorageKind.openWebUi || null:
      if (openWebUiAccountId == null) return null;
      scope = NotificationScope.openWebUi(openWebUiAccountId);
  }
  return '${scope.value}|chat:${chat.id}';
}
