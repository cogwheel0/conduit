import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show libreChatTurnCompletionsProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/local_reply_notifications.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../services/notification_router.dart';
import 'notification_socket_listener.dart';

part 'local_reply_notification_bridge.g.dart';

/// Notifies about the replies no server pushes about, through the
/// [NotificationRouter]: Direct ones, which run on this device, and
/// LibreChat ones.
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
    ref.onDispose(direct.cancel);
    ref.onDispose(libreChat.cancel);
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
