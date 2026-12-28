import 'dart:async';

import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/services/notification_policy.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/notification_permission_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

export 'package:conduit_core/ports/notification_permission_port.dart'
    show NotificationPermission;

/// What the device says to this app's notifications; null while that is not
/// known. The app's own switch comes from the account, which a new phone signs
/// in to before anybody was asked there.
final notificationPermissionProvider =
    NotifierProvider<NotificationPermissionAsker, NotificationPermission?>(
      NotificationPermissionAsker.new,
    );

/// The person sent a message, whose answer may be announced. Never changes how
/// the send ends, also where its [ref] is gone by then.
void noteMessageSent(dynamic ref) {
  try {
    (ref.read(
      notificationPermissionProvider.notifier,
    ) as NotificationPermissionAsker).messageSent();
  } catch (error) {
    NotificationPermissionAsker._failed('notification-ask-failed', error);
  }
}

class NotificationPermissionAsker extends Notifier<NotificationPermission?> {
  Future<void>? _request;
  bool _waiting = false;

  NotificationPermissionPort get _port =>
      ref.read(notificationPermissionPortProvider);

  @override
  NotificationPermission? build() {
    final changes = ref.read(appLifecycleProvider).changes.listen((phase) {
      // It can have been changed in the system's settings.
      if (phase == AppLifecyclePhase.resumed && state != null) {
        unawaited(refresh());
      }
    });
    ref.onDispose(changes.cancel);
    return null;
  }

  Future<NotificationPermission?> refresh() async {
    try {
      final now = await _port.current();
      if (ref.mounted) state = now;
      return now;
    } catch (error) {
      _failed('notification-permission-read-failed', error);
      return null;
    }
  }

  /// Asks now, for a person who just turned notifications on or looks at their
  /// page, and gives the answer.
  Future<NotificationPermission?> request() async {
    try {
      await (_request ??= _port.request().whenComplete(() => _request = null));
    } catch (error) {
      _failed('notification-permission-request-failed', error);
    }
    return ref.mounted ? refresh() : null;
  }

  /// The Notifications page came up.
  Future<void> pageOpened() async {
    final now = await refresh();
    if (!ref.mounted || now != NotificationPermission.notAsked) return;
    if (ref.read(appSettingsProvider).notificationsEnabled) await request();
  }

  /// [noteMessageSent].
  void messageSent() => unawaited(
    _askOnce(
      (settings) =>
          settings.notificationSystem &&
          notificationAlertsEnabled(settings, NotificationKind.chatCompletion),
      keyboardDown: false,
    ),
  );

  /// A calendar reminder is planned, for what the person sees or just did.
  void reminderPlanned() => unawaited(
    _askOnce((settings) => settings.notificationSystem, keyboardDown: true),
  );

  Future<void> _askOnce(
    bool Function(AppSettings settings) wanted, {
    required bool keyboardDown,
  }) async {
    bool stillWanted() => ref.mounted && wanted(ref.read(appSettingsProvider));
    if (_waiting || !stillWanted()) return;
    if (state case final known? when known != NotificationPermission.notAsked) {
      return;
    }
    _waiting = true;
    try {
      if (await refresh() != NotificationPermission.notAsked || !ref.mounted) {
        return;
      }
      if (!await _port.calm(keyboardDown: keyboardDown) || !ref.mounted) return;
      if (await refresh() != NotificationPermission.notAsked) return;
      if (stillWanted()) await request();
    } catch (error) {
      _failed('notification-ask-failed', error);
    } finally {
      _waiting = false;
    }
  }

  static void _failed(String event, Object error) => DebugLogger.warning(
    event,
    scope: 'notifications/permission',
    data: {'errorType': error.runtimeType.toString()},
  );
}
