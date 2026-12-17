import 'package:conduit_core/features/notifications/models/app_notification.dart'
    show NotificationKind;
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/notifications/services/notification_policy.dart'
    show notificationKindEnabled;
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/services/settings_service.dart';

/// The kinds a push subscription for [target] asks its server for, from the
/// notification switches in [app].
///
/// A Hermes connection asks for `waiting` only when its plugin
/// ([pluginVersion]) pushes it and its Hermes ([serverVersion]) fires the
/// hooks it pushes from: an older plugin drops a kind it doesn't know, an
/// older Hermes never prompts it, and the app keeps alerting by itself
/// there. With either version not known yet, [waitingIfUnknown] answers
/// instead. Open WebUI has no waiting push,
/// so its chats always alert from the app.
List<String> pushSubscriptionEvents(
  PushTarget target,
  AppSettings app, {
  String? pluginVersion,
  String? serverVersion,
  bool waitingIfUnknown = false,
}) => [
  if (app.notificationChatEnabled) ...['reply', 'reply_failed'],
  if (target.kind == PushTargetKind.openWebUi && app.notificationChannelEnabled)
    'channel',
  if (notificationKindEnabled(
    NotificationKind.scheduledTask,
    app,
    scope: target.scope,
  )) ...[
    'cron',
    'cron_failed',
  ],
  if (target is HermesPushTarget &&
      app.notificationWaitingEnabled &&
      (pluginVersion == null || serverVersion == null
          ? waitingIfUnknown
          : hermesPluginPushesWaiting(pluginVersion) &&
                hermesFiresPromptHooks(serverVersion)))
    'waiting',
];

/// Whether [target]'s push page says its Hermes plugin needs an update to
/// push a chat waiting for the user: push works there, Waiting for You is
/// on ([waitingEnabled]), and the plugin reported a version from before
/// [kHermesPluginPushesWaiting]. An unknown version says nothing.
bool pushHermesPluginNeedsWaitingUpdate(
  PushTargetState target, {
  required bool waitingEnabled,
}) =>
    target.target is HermesPushTarget &&
    waitingEnabled &&
    (target.status == PushStatus.on ||
        target.status == PushStatus.updateAvailable) &&
    target.pluginVersion != null &&
    !hermesPluginPushesWaiting(target.pluginVersion);
