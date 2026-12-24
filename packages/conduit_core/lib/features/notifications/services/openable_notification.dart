import 'dart:async';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../models/app_notification.dart';
import '../models/notification_scope.dart';

/// [notification] as it can be shown now, or null when its chat was a
/// temporary one that was left: nothing keeps it, so there is nothing to
/// open. While the account's store can't be asked it is shown as it is.
/// One about a stored chat with a `local:` id names the id the chat
/// goes by now. Asked right before it goes to the router.
FutureOr<AppNotification?> openableNotification(
  dynamic ref,
  AppNotification notification,
) {
  if (!isTemporaryChat(notification.sourceId)) return notification;
  return switch (NotificationScope.tryParse(notification.scope)) {
    // A chat kept on the device never has a `local:` id.
    DirectNotificationScope() =>
      ref.read(activeConversationProvider)?.id == notification.sourceId
          ? notification
          : null,
    // Only the account in use has its store open to ask.
    OpenWebUiNotificationScope(:final accountId)
        when ref.read(settledActiveAccountIdProvider) == accountId =>
      _inOpenWebUi(ref, notification),
    _ => notification,
  };
}

Future<AppNotification?> _inOpenWebUi(
  dynamic ref,
  AppNotification notification,
) async {
  try {
    final (id: chatId, :gone) = await openableChatId(
      ref,
      notification.sourceId,
    );
    // Not known to be gone: a tap looks again, once the store is open.
    if (gone == ChatGone.notLoaded) return notification;
    if (chatId == null) return null;
    return chatId == notification.sourceId
        ? notification
        : notification.copyWith(sourceId: chatId, group: 'chat:$chatId');
  } catch (error, stackTrace) {
    DebugLogger.error(
      'chat lookup failed',
      error: error,
      stackTrace: stackTrace,
      scope: 'notifications/center',
    );
    return null;
  }
}
