import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_socket_handler.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'notification_threads.dart';

/// The host's [DeliveredNotificationsPort]. Tests override it with a fake.
final deliveredNotificationsPortProvider = Provider<DeliveredNotificationsPort>(
  (ref) => DeliveredNotificationsPort.hostDefault,
);

DeliveredNotificationsPort _port(dynamic ref) =>
    ref.read(deliveredNotificationsPortProvider) as DeliveredNotificationsPort;

/// What the system shows now. A read that waits on a server takes it as it
/// begins and hands it to its clear, so a notification that arrives during
/// the wait stays. Empty when it can't be listed: then nothing is known to
/// have been there, and nothing is removed. [ref] is a `Ref` or a
/// `ProviderContainer`.
Future<List<DeliveredNotification>> notificationsDeliveredNow(
  dynamic ref,
) async {
  try {
    return await _port(ref).delivered();
  } catch (error) {
    DebugLogger.warning(
      'list-delivered-failed',
      scope: 'notifications/system',
      data: {'errorType': error.runtimeType.toString()},
    );
    return const [];
  }
}

/// Removes what is listed under [threads]: of [among] only, when given.
/// [ref] is a `Ref` or a `ProviderContainer`.
void _clear(
  dynamic ref,
  Set<String> threads, {
  List<DeliveredNotification>? among,
}) {
  if (threads.isEmpty) return;
  final ids = among == null
      ? null
      : [
          for (final shown in among)
            if (threads.contains(shown.thread)) shown.id,
        ];
  if (ids != null && ids.isEmpty) return;
  final port = _port(ref);
  final cleared = ids == null
      ? port.cancelThreads(threads.toList())
      : port.cancel(ids);
  unawaited(
    cleared.catchError((Object error) {
      DebugLogger.warning(
        'clear-threads-failed',
        scope: 'notifications/system',
        data: {'errorType': error.runtimeType.toString()},
      );
    }),
  );
}

/// Removes those of [among] that are of Hermes session [sessionId] of
/// [service]'s connection, once the gateway has marked it read. [among] was
/// taken before it was asked ([notificationsDeliveredNow]).
void clearHermesSessionThread(
  Ref ref,
  HermesBackendService service,
  String sessionId,
  List<DeliveredNotification> among,
) {
  final connectionId = service.config.connectionId;
  if (connectionId == null) return;
  _clear(ref, {
    notificationThreadOfHermesSession(connectionId, sessionId),
  }, among: among);
}

/// Removes the delivered notifications of chats [chatIds] (scoped ids) of
/// Open WebUI account [openWebUiAccountId], once the user's own Mark as
/// Read or Mark All as Read of them is stored. The account is the one the
/// read was made for, taken before it was stored: a switch meanwhile does
/// not move the clear to another account. A read that waited on the server
/// passes [among], taken before it asked ([notificationsDeliveredNow]).
/// [ref] is a `Ref` or a `ProviderContainer`.
void clearReadChatThreads(
  dynamic ref,
  Iterable<String> chatIds,
  String? openWebUiAccountId, {
  List<DeliveredNotification>? among,
}) {
  _clear(ref, {
    for (final id in chatIds)
      ...notificationThreadsOfChat(id, openWebUiAccountId: openWebUiAccountId),
  }, among: among);
}

/// Removes the delivered notifications of what is read here: a chat, a
/// Hermes session or a channel as it comes to show ([ShownChats],
/// `shownHermesSessionsProvider`, `shownChannelsProvider`: on screen, the
/// app in front, nothing over it). A selected channel that comes to show
/// again is read too, as its page's load reads it. The user's own Mark as Read and Mark All
/// as Read clear once they are stored ([clearReadChatThreads],
/// [clearHermesSessionThread]). A read made on another device clears
/// nothing: nothing says which deliveries it covered. The host keeps it
/// alive from startup.
final notificationThreadClearerProvider = Provider<void>((ref) {
  /// The ids [next] shows that [previous] did not.
  Set<String> cameToShow(
    Map<String, String>? previous,
    Map<String, String> next,
  ) => next.values.toSet().difference(previous?.values.toSet() ?? const {});

  ref.listen<Map<String, String>>(shownChatsProvider, (previous, next) {
    clearReadChatThreads(
      ref,
      cameToShow(previous, next),
      ref.read(settledActiveAccountIdProvider),
    );
  }, fireImmediately: true);

  ref.listen<Map<String, String>>(shownHermesSessionsProvider, (
    previous,
    next,
  ) {
    final connectionId = ref.read(hermesActiveConnectionIdProvider);
    if (connectionId == null) return;
    _clear(ref, {
      for (final session in cameToShow(previous, next))
        notificationThreadOfHermesSession(connectionId, session),
    });
  }, fireImmediately: true);

  ref.listen<Map<String, String>>(shownChannelsProvider, (previous, next) {
    final shown = cameToShow(previous, next);
    for (final channel in shown) {
      _readChannelShownAgain(ref, channel);
    }
    final accountId = ref.read(settledActiveAccountIdProvider);
    if (accountId == null) return;
    _clear(ref, {
      for (final channel in shown)
        notificationThreadOfChannel(accountId, channel),
    });
  }, fireImmediately: true);
});

/// Reads [channelId] as its page's load does, here and on the server, when
/// its page comes to show again with messages counted unread while it was
/// covered or the app was away. The page is not loaded again then. A channel
/// not yet selected is still loading, and its load reads it.
void _readChannelShownAgain(Ref ref, String channelId) {
  if (ref.read(activeChannelProvider)?.id != channelId) return;
  final listed = ref.read(channelsListProvider).value ?? const [];
  if (!listed.any((c) => c.id == channelId && c.unreadCount > 0)) return;
  ref.read(channelSocketHandlerProvider.notifier).emitLastReadAt(channelId);
  ref.read(channelsListProvider.notifier).markRead(channelId);
}
