import 'dart:async';

import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart'
    show withWordsAlone;
import 'package:conduit_core/models/chat_message.dart';
import 'package:riverpod/riverpod.dart';

import '../models/app_notification.dart';
import '../models/notification_scope.dart';
import 'notification_preview_text.dart';

/// The answers of Open WebUI chats whose last event this app missed, and which it
/// found finished by asking the server. In the background the connection goes with
/// the answer, so that event, which the app's notification hangs on, does not come
/// any more.
final missedAnswerEndsProvider = Provider<StreamController<AppNotification>>((
  ref,
) {
  final ends = StreamController<AppNotification>.broadcast();
  ref.onDispose(ends.close);
  return ends;
});

/// The notification for [answer] in chat [chatId] of [accountId], known to the
/// server as [messageId]. Its key is the missed event's, and a push's for the
/// same answer: whichever comes second shows nothing.
AppNotification appNotificationForMissedEnd(
  ChatMessage answer, {
  required String accountId,
  required String chatId,
  required String messageId,
  required String? title,
}) {
  final scope = NotificationScope.openWebUi(accountId);
  final failed = answer.error != null;
  return AppNotification(
    kind: failed
        ? NotificationKind.replyFailed
        : NotificationKind.chatCompletion,
    scope: scope.value,
    title: clipNotificationText(title, notificationTitleLimit),
    body: failed
        ? ''
        : notificationPreviewText(withWordsAlone(answer, chatId).content),
    sourceId: chatId,
    dedupKey: scope.dedupKey('chat:$chatId:$messageId'),
    group: 'chat:$chatId',
  );
}
