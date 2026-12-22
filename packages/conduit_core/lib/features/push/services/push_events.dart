import 'package:conduit_core/features/notifications/models/app_notification.dart'
    show NotificationKind;
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/notifications/services/notification_policy.dart'
    show notificationKindEnabled;
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/release_notes/models/release_version.dart';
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
  // The account's Calendar Reminders choice, as its reminders follow.
  if (target.kind == PushTargetKind.openWebUi &&
      notificationKindEnabled(
        NotificationKind.calendarAlert,
        app,
        scope: target.scope,
      ))
    'calendar',
  if (target is HermesPushTarget &&
      app.notificationWaitingEnabled &&
      (pluginVersion == null || serverVersion == null
          ? waitingIfUnknown
          : hermesPluginPushesWaiting(pluginVersion) &&
                hermesFiresPromptHooks(serverVersion)))
    'waiting',
];

/// What a Hermes connection's push page asks to update so a chat waiting for
/// the user can push.
enum HermesWaitingUpdate {
  /// The plugin: older than [kHermesPluginPushesWaiting].
  plugin,

  /// Hermes: older than [kHermesFiresPromptHooks], with the plugin current.
  hermes,
}

/// What [target]'s push page asks to update so a chat waiting for the user
/// can push, if anything: only where push works and Waiting for You is on
/// ([waitingEnabled]). The plugin comes first, since updating it is the
/// first step either way; Hermes only once the plugin is new enough. A
/// version not known says nothing.
HermesWaitingUpdate? pushHermesWaitingUpdate(
  PushTargetState target, {
  required bool waitingEnabled,
}) {
  if (target.target is! HermesPushTarget ||
      !waitingEnabled ||
      (target.status != PushStatus.on &&
          target.status != PushStatus.updateAvailable)) {
    return null;
  }
  bool known(String? version) =>
      version != null && ReleaseVersion.tryParse(version) != null;
  final plugin = target.pluginVersion;
  final hermes = target.serverVersion;
  if (!known(plugin)) return null;
  if (!hermesPluginPushesWaiting(plugin)) {
    // New enough on its disk already: Hermes only has to restart.
    return hermesPluginPushesWaiting(target.installedPluginVersion)
        ? null
        : HermesWaitingUpdate.plugin;
  }
  if (!known(hermes) || hermesFiresPromptHooks(hermes)) return null;
  return HermesWaitingUpdate.hermes;
}
