import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;
import 'package:conduit_core/models/conversation.dart';

import '../models/app_notification.dart';
import '../models/notification_scope.dart';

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

/// The threads of the chat [shownId] names (a [ShownChats] id), whose
/// notifications are stale once it is being read on screen:
/// - a Hermes session's in [hermesConnectionId], by [hermesSessionId] or the
///   session its `local:hermes_` id names;
/// - an on-device Direct or Apple chat's;
/// - an Open WebUI chat's in [openWebUiAccountId]. A chat stored without a
///   kind may be either of those two, so it has both.
///
/// A LibreChat chat's and a temporary chat's have none here.
Set<String> notificationThreadsOfShownChat(
  String shownId, {
  required String? openWebUiAccountId,
  required String? hermesConnectionId,
  String? hermesSessionId,
}) {
  final identity = ChatStorageIdentity.parse(shownId);
  final rawId = identity.rawId;
  final session =
      hermesSessionId ??
      (rawId.startsWith(kHermesSessionConversationIdPrefix)
          ? rawId.substring(kHermesSessionConversationIdPrefix.length)
          : null);
  if (session != null && session.isNotEmpty) {
    return {
      if (hermesConnectionId != null)
        notificationThreadOfHermesSession(hermesConnectionId, session),
    };
  }
  if (rawId.isEmpty || rawId.startsWith('local:')) return const {};
  final account = openWebUiAccountId == null
      ? null
      : '${NotificationScope.openWebUi(openWebUiAccountId).value}|chat:$rawId';
  final device = '${const NotificationScope.direct().value}|chat:$rawId';
  return switch (identity.storage) {
    ChatStorageKind.libreChat => const {},
    ChatStorageKind.directLocal => {device},
    ChatStorageKind.openWebUi => {?account},
    null => {?account, device},
  };
}

/// The thread of Open WebUI channel [channelId] in [openWebUiAccountId].
String notificationThreadOfChannel(
  String openWebUiAccountId,
  String channelId,
) =>
    '${NotificationScope.openWebUi(openWebUiAccountId).value}|'
    'channel:$channelId';

/// The thread of Hermes session [sessionId] of connection [connectionId].
String notificationThreadOfHermesSession(
  String connectionId,
  String sessionId,
) => '${NotificationScope.hermes(connectionId).value}|hermes:$sessionId';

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
