import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'active_view_tracker.dart';
import 'notification_threads.dart';

/// The host's [DeliveredNotificationsPort]. Tests override it with a fake.
final deliveredNotificationsPortProvider = Provider<DeliveredNotificationsPort>(
  (ref) => DeliveredNotificationsPort.hostDefault,
);

/// Removes the delivered notifications of what was read: the chat, channel
/// or Hermes session on screen while the app is in the foreground (on
/// coming back too), and a chat the chat list shows read, here or on
/// another device. The host keeps it alive from startup.
final notificationThreadClearerProvider = Provider<void>((ref) {
  final port = ref.watch(deliveredNotificationsPortProvider);
  final lifecycle = ref.watch(appLifecycleProvider);

  void clear(Set<String> threads) {
    if (threads.isEmpty) return;
    unawaited(
      port.cancelThreads(threads.toList()).catchError((Object error) {
        DebugLogger.warning(
          'clear-threads-failed',
          scope: 'notifications/system',
          data: {'errorType': error.runtimeType.toString()},
        );
      }),
    );
  }

  bool foreground() => lifecycle.current?.isForeground ?? true;

  // The active view is rebuilt as its chat changes; only a new set of
  // threads clears again, and so does coming back to the app.
  var onScreen = const <String>{};
  void clearOnScreen({bool again = false}) {
    if (!foreground()) return;
    final threads = notificationThreadsOnScreen(ref.read(activeViewProvider));
    final changed =
        threads.length != onScreen.length || !threads.containsAll(onScreen);
    onScreen = threads;
    if (changed || again) clear(threads);
  }

  ref.listen<ActiveView>(
    activeViewProvider,
    (_, _) => clearOnScreen(),
    fireImmediately: true,
  );
  final phases = lifecycle.changes.listen((phase) {
    if (phase == AppLifecyclePhase.resumed) clearOnScreen(again: true);
  });
  ref.onDispose(phases.cancel);

  ref.listen<AsyncValue<List<Conversation>>>(conversationsProvider, (
    previous,
    next,
  ) {
    final chats = next.asData?.value;
    if (chats == null) return;
    clear(
      notificationThreadsOfReadChats(
        // A reload shows the list it had meanwhile.
        previous?.value,
        chats,
        openWebUiAccountId: ref.read(settledActiveAccountIdProvider),
      ),
    );
  });
});
