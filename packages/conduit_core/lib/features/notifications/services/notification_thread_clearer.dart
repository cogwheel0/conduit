import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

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

/// Removes the delivered notifications of Open WebUI channel [channelId] in
/// the account in use, as it is visited.
void clearChannelThread(Ref ref, String channelId) {
  final accountId = ref.read(settledActiveAccountIdProvider);
  if (accountId == null) return;
  _clear(ref, {notificationThreadOfChannel(accountId, channelId)});
}

/// Removes the delivered notifications of what was read: a chat or a Hermes
/// session as it comes to show ([ShownChats], [ShownHermesSessions]: on
/// screen, the app in front, nothing over it), and a chat the chat list
/// shows read, here or on another device. A channel clears as it is visited
/// ([clearChannelThread]), a Hermes session also as it is marked read
/// ([clearHermesSessionThread]). The host keeps it alive from startup.
final notificationThreadClearerProvider = Provider<void>((ref) {
  ref.listen<Map<String, String>>(shownChatsProvider, (previous, next) {
    final before = previous?.values.toSet() ?? const <String>{};
    final threads = <String>{};
    for (final id in next.values.toSet().difference(before)) {
      threads.addAll(
        notificationThreadsOfShownChat(
          id,
          openWebUiAccountId: ref.read(settledActiveAccountIdProvider),
        ),
      );
    }
    _clear(ref, threads);
  }, fireImmediately: true);

  ref.listen<Map<String, String>>(shownHermesSessionsProvider, (
    previous,
    next,
  ) {
    final connectionId = ref.read(hermesActiveConnectionIdProvider);
    if (connectionId == null) return;
    final before = previous?.values.toSet() ?? const <String>{};
    _clear(ref, {
      for (final session in next.values.toSet().difference(before))
        notificationThreadOfHermesSession(connectionId, session),
    });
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
