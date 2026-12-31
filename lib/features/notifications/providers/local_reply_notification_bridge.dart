import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show libreChatTurnCompletionsProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/features/notifications/services/missed_answer_ends.dart';
import 'package:conduit_core/features/notifications/services/openable_notification.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../services/notification_router.dart';
import 'notification_socket_listener.dart';

part 'local_reply_notification_bridge.g.dart';

/// Notifies about the replies no server pushes about, through the
/// [NotificationRouter]: Direct ones, which run on this device, and
/// LibreChat ones, and Open WebUI's whose last event the app missed. It also raises the alerts for a chat waiting for the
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
    final missed = ref
        .watch(missedAnswerEndsProvider)
        .stream
        .listen(_route);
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
    ref.listen(openWebUiWaitingPromptsProvider, (_, _) {});
    ref.listen(libreChatWaitingPromptsProvider, (_, _) {});
    ref.onDispose(direct.cancel);
    ref.onDispose(libreChat.cancel);
    ref.onDispose(missed.cancel);
    ref.onDispose(prompts.cancel);
    ref.onDispose(waiting.dispose);
  }

  /// Routes [notification], unless its chat was a temporary one that was
  /// left. Asked here, as it goes out: a waiting alert comes a while after
  /// its question opened.
  void _route(AppNotification? notification) {
    if (notification == null) return;
    final signOuts = ref
        .read(notificationRouterProvider)
        .signOutMark(notification.scope);
    switch (openableNotification(ref, notification)) {
      case final Future<AppNotification?> openable:
        unawaited(openable.then((found) => _send(found, signOuts)));
      case final AppNotification? openable:
        _send(openable, signOuts);
    }
  }

  void _send(AppNotification? notification, (int, int) signOuts) {
    if (notification == null || !ref.mounted) return;
    unawaited(
      ref
          .read(notificationRouterProvider)
          .route(notification, signOuts: signOuts)
          .catchError((Object e, StackTrace st) {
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
