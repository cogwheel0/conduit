import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show libreChatTurnCompletionsProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../services/notification_router.dart';
import 'notification_socket_listener.dart';

part 'local_reply_notification_bridge.g.dart';

/// Notifies about the replies no server pushes about, through the
/// [NotificationRouter]: Direct ones, which run on this device, and
/// LibreChat ones. It also raises the alerts for a chat waiting for the
/// user ([WaitingAlerts]): Hermes, Open WebUI, LibreChat and Direct prompts this app
/// sees open, still open after their grace, and takes them back once
/// answered.
///
/// When a reply finishes while the app is in the background, this is what
/// posts the system notification. In the foreground the router shows a
/// banner, unless that chat is on screen. Alive from app start, with or
/// without an Open WebUI session; it follows the Direct run registry across
/// sign-outs.
@Riverpod(keepAlive: true)
class LocalReplyNotificationBridge extends _$LocalReplyNotificationBridge {
  @override
  void build() {
    final direct = ref
        .watch(directRunRegistryProvider)
        .completions
        .listen(
          (completion) => _route(appNotificationForDirectRun(completion)),
        );
    final libreChat = ref
        .watch(libreChatTurnCompletionsProvider)
        .listen(
          (completion) => _route(appNotificationForLibreChatTurn(completion)),
        );
    final waiting = WaitingAlerts(
      raise: _route,
      withdraw: (dedupKey) => unawaited(
        ref.read(notificationRouterProvider).withdrawWaiting(dedupKey),
      ),
      settledIn: (scope, group) =>
          ref.read(notificationRouterProvider).waitingSettled(scope, group),
    );
    final prompts = ref
        .watch(waitingPromptChangesProvider)
        .stream
        .listen(waiting.onChange);
    // An alert an earlier run of the app left goes once its chat is known not
    // to wait. A Direct chat's run ended with that run of the app.
    void left(String scope, bool Function(String group) settled) => unawaited(
      ref.read(notificationRouterProvider).withdrawLeftWaiting(scope, settled),
    );
    final reads = ref
        .watch(waitingChatsReadProvider)
        .stream
        .listen((read) => left(read.scope.value, read.settled));
    left(const NotificationScope.direct().value, (_) => true);
    final lifecycle = ref.watch(appLifecycleProvider).changes.listen((phase) {
      if (phase == AppLifecyclePhase.resumed) {
        ref.read(notificationRouterProvider).appInFront();
      }
    });
    ref.listen(openWebUiWaitingPromptsProvider, (_, _) {});
    ref.listen(libreChatWaitingPromptsProvider, (_, _) {});
    ref.onDispose(direct.cancel);
    ref.onDispose(libreChat.cancel);
    ref.onDispose(prompts.cancel);
    ref.onDispose(reads.cancel);
    ref.onDispose(lifecycle.cancel);
    ref.onDispose(waiting.dispose);
  }

  void _route(AppNotification? notification) {
    if (notification == null) return;
    unawaited(
      ref.read(notificationRouterProvider).route(notification).catchError((
        Object e,
        StackTrace st,
      ) {
        DebugLogger.error(
          'local reply notification routing failed',
          error: e,
          stackTrace: st,
          scope: 'notifications/center',
        );
        return NotificationSurface.suppressed;
      }),
    );
  }
}
