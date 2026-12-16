import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'active_view_tracker.dart';
import 'notification_threads.dart';

/// The host's [DeliveredNotificationsPort]. Tests override it with a fake.
final deliveredNotificationsPortProvider = Provider<DeliveredNotificationsPort>(
  (ref) => DeliveredNotificationsPort.hostDefault,
);

void _clear(Ref ref, Set<String> threads) {
  if (threads.isEmpty) return;
  unawaited(
    ref
        .read(deliveredNotificationsPortProvider)
        .cancelThreads(threads.toList())
        .catchError((Object error) {
          DebugLogger.warning(
            'clear-threads-failed',
            scope: 'notifications/system',
            data: {'errorType': error.runtimeType.toString()},
          );
        }),
  );
}

/// Removes the delivered notifications of Hermes session [sessionId] of
/// [service]'s connection, once it is marked read.
void clearHermesSessionThread(
  Ref ref,
  HermesBackendService service,
  String sessionId,
) {
  final connectionId = service.config.connectionId;
  if (connectionId == null) return;
  _clear(ref, {notificationThreadOfHermesSession(connectionId, sessionId)});
}

/// Removes the delivered notifications of what was read: a chat or Hermes
/// session as it comes to show ([ShownChats]: on screen, the app in front,
/// nothing over it), a channel as it is opened, and a chat the chat list
/// shows read, here or on another device. The host keeps it alive from
/// startup.
final notificationThreadClearerProvider = Provider<void>((ref) {
  ref.listen<Map<String, String>>(shownChatsProvider, (previous, next) {
    final before = previous?.values.toSet() ?? const <String>{};
    final view = ref.read(activeViewProvider);
    final threads = <String>{};
    for (final id in next.values.toSet().difference(before)) {
      final open = ChatStorageIdentity.parse(id).rawId == view.chatId;
      threads.addAll(
        notificationThreadsOfShownChat(
          id,
          openWebUiAccountId: ref.read(settledActiveAccountIdProvider),
          hermesConnectionId: ref.read(hermesActiveConnectionIdProvider),
          hermesSessionId: open ? view.hermesSessionId : null,
        ),
      );
    }
    _clear(ref, threads);
  }, fireImmediately: true);

  ref.listen<Channel?>(activeChannelProvider, (previous, next) {
    final accountId = ref.read(settledActiveAccountIdProvider);
    if (next == null || next.id == previous?.id || accountId == null) return;
    _clear(ref, {notificationThreadOfChannel(accountId, next.id)});
  }, fireImmediately: true);

  ref.listen<AsyncValue<List<Conversation>>>(conversationsProvider, (
    previous,
    next,
  ) {
    final chats = next.asData?.value;
    if (chats == null) return;
    _clear(
      ref,
      notificationThreadsOfReadChats(
        // A reload shows the list it had meanwhile.
        previous?.value,
        chats,
        openWebUiAccountId: ref.read(settledActiveAccountIdProvider),
      ),
    );
  });
});
