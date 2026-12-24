import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/notification_socket_listener.dart'
    show notificationRouterProvider;
import 'local_notification_service.dart';

/// A deleted Hermes connection takes its push subscription and its posted
/// notifications with it. Push goes first, while the connection's key still
/// works.
Future<void> clearRemovedHermesConnection(Ref ref, String connectionId) async {
  final scope = NotificationScope.hermes(connectionId).value;
  // One still on its way, or held back, shows nothing either. Again after
  // push, which takes a moment: another may have started meanwhile.
  void tellRouter() {
    if (ref.exists(notificationRouterProvider)) {
      ref.read(notificationRouterProvider).signedOut(scope);
    }
  }

  tellRouter();
  await ref
      .read(pushSignOutHookProvider)
      .beforeHermesConnectionRemoved(connectionId);
  tellRouter();
  try {
    await ref.read(localNotificationServiceProvider).cancelScope(scope);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'hermes-removal-notification-clear-failed',
      scope: 'notifications/system',
      error: error,
      stackTrace: stackTrace,
    );
  }
}
