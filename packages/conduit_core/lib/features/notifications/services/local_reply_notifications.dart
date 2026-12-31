import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart'
    show withWordsAlone;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show LibreChatTurnCompletion;
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show HermesTurnCompletion;

import '../models/app_notification.dart';
import '../models/notification_scope.dart';
import 'notification_preview_text.dart';

/// The notification for a Direct reply that finished, or null when it can't
/// be attributed.
///
/// Direct runs on this device, so no server ever pushes about it. An
/// on-device chat is scoped `direct`; one stored in an Open WebUI account's
/// database belongs to that account, which a tap switches to first. The
/// dedup key is `<scope>|direct:<conversationId>:<assistantMessageId>:<runId>`:
/// a regeneration writes into the same assistant message, and its answer
/// notifies as a new one.
AppNotification? appNotificationForDirectRun(DirectRunCompletion completion) {
  final NotificationScope scope;
  if (completion.storage == ChatStorageKind.openWebUi) {
    final accountId = completion.openWebUiAccountId;
    if (accountId == null || accountId.isEmpty) return null;
    scope = NotificationScope.openWebUi(accountId);
  } else {
    scope = const NotificationScope.direct();
  }
  final conversationId = completion.conversationId;
  final failed = completion.failed;
  return AppNotification(
    kind: failed
        ? NotificationKind.replyFailed
        : NotificationKind.chatCompletion,
    scope: scope.value,
    title: clipNotificationText(completion.title, notificationTitleLimit),
    // A failure's own text can be technical; the surface says it failed.
    body: failed
        ? ''
        : notificationPreviewText(
            withWordsAlone(completion.message, conversationId).content,
          ),
    sourceId: conversationId,
    dedupKey: scope.dedupKey(
      'direct:$conversationId:${completion.assistantMessageId}:'
      '${completion.runId}',
    ),
    group: 'chat:$conversationId',
  );
}

/// The notification for a Hermes turn this app ran that ended, or null when
/// it can't be attributed.
///
/// The app can't know the server's turn id, so its dedup key
/// (`hermes:<connectionId>|hermes:<sessionId>:<local turn key>`) never
/// matches the push for the same turn ([AppNotification.sharesPushDedupKey]
/// is false). In the foreground the shared group `hermes:<sessionId>` lets
/// the router drop whichever comes second (docs/push/PROTOCOL.md §2); in the
/// background, where the push is shown without the router, the router
/// leaves it to the push when one is sure to come: push is verified for the
/// connection, and the plugin pushes the session (a dashboard session, or
/// one this app had it watch; see `HermesPushWatches`).
///
/// One in an Open WebUI chat is that chat's, as a Direct reply there is. Its
/// server only stores it, and says nothing of its end.
AppNotification? appNotificationForHermesTurn(
  HermesTurnCompletion completion,
) {
  final connectionId = completion.connectionId;
  final sessionId = completion.sessionId;
  final chat = completion.openWebUiChat;
  if (chat == null && (connectionId.isEmpty || sessionId.isEmpty)) return null;
  final scope = chat == null
      ? NotificationScope.hermes(connectionId)
      : NotificationScope.openWebUi(chat.accountId);
  final sourceId = chat?.chatId ?? sessionId;
  final failed = completion.failed;
  return AppNotification(
    kind: failed
        ? NotificationKind.replyFailed
        : NotificationKind.chatCompletion,
    scope: scope.value,
    title: clipNotificationText(completion.title, notificationTitleLimit),
    body: failed
        ? ''
        : notificationPreviewText(
            withWordsAlone(
              completion.message,
              chat?.chatId ?? '$kHermesSessionConversationIdPrefix$sessionId',
            ).content,
          ),
    sourceId: sourceId,
    dedupKey: scope.dedupKey('hermes:$sourceId:${completion.turnKey}'),
    group: '${chat == null ? 'hermes' : 'chat'}:$sourceId',
    // No push comes for one in an Open WebUI chat, so none is left to tell it.
    sharesPushDedupKey: chat != null,
  );
}

/// The notification for a LibreChat reply this app followed that ended.
///
/// No server pushes about LibreChat, so this is the only notification for
/// it, and only while the app runs. The dedup key is
/// `librechat:<accountId>|librechat:<conversationId>:<messageId>`; the group
/// is the chat's, as for every other backend.
AppNotification appNotificationForLibreChatTurn(
  LibreChatTurnCompletion completion,
) {
  final scope = NotificationScope.libreChat(completion.accountId);
  final conversationId = completion.conversationId;
  final failed = completion.failed;
  return AppNotification(
    kind: failed
        ? NotificationKind.replyFailed
        : NotificationKind.chatCompletion,
    scope: scope.value,
    title: clipNotificationText(completion.title, notificationTitleLimit),
    body: failed ? '' : notificationPreviewText(completion.message.content),
    sourceId: conversationId,
    dedupKey: scope.dedupKey(
      'librechat:$conversationId:${completion.message.id}',
    ),
    group: 'chat:$conversationId',
  );
}
