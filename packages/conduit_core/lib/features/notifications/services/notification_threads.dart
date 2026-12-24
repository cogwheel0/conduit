import 'package:conduit_core/database/chat_database_repository.dart';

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

/// The threads of chat [chatId] (a scoped id, as [ShownChats] and the chat
/// list name chats), whose notifications are stale once it is read: it
/// shows on screen, or the user marks it read. An on-device Direct or Apple
/// chat's, an Open WebUI chat's in [openWebUiAccountId], or a LibreChat
/// chat's in [libreChatAccountId]. A chat stored without a kind may be either
/// of the first two, so it has both.
///
/// A temporary or Hermes chat's (`local:` ids) has none here: a Hermes
/// session's thread follows `shownHermesSessionsProvider`.
Set<String> notificationThreadsOfChat(
  String chatId, {
  required String? openWebUiAccountId,
  String? libreChatAccountId,
}) {
  final identity = ChatStorageIdentity.parse(chatId);
  final rawId = identity.rawId;
  if (rawId.isEmpty || rawId.startsWith('local:')) return const {};
  final account = openWebUiAccountId == null
      ? null
      : notificationThreadOfOpenWebUiChat(openWebUiAccountId, rawId);
  final device = '${const NotificationScope.direct().value}|chat:$rawId';
  return switch (identity.storage) {
    ChatStorageKind.libreChat => {
      if (libreChatAccountId != null)
        '${NotificationScope.libreChat(libreChatAccountId).value}|chat:$rawId',
    },
    ChatStorageKind.directLocal => {device},
    ChatStorageKind.openWebUi => {?account},
    null => {?account, device},
  };
}

/// The thread of Open WebUI chat [chatId], as its server names it, in
/// [openWebUiAccountId].
String notificationThreadOfOpenWebUiChat(
  String openWebUiAccountId,
  String chatId,
) => '${NotificationScope.openWebUi(openWebUiAccountId).value}|chat:$chatId';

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
