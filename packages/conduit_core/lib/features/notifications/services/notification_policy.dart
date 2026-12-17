import 'package:meta/meta.dart';

import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart'
    show
        currentPreferenceAccountId,
        openWebUiAccountCalendarRemindersEnabled,
        openWebUiAccountScheduledTasksEnabled;
import 'package:conduit_core/services/settings_service.dart';

/// The visible surface a notification was routed to (or why it was dropped).
enum NotificationSurface {
  /// In-app banner (app in front).
  banner,

  /// OS system notification (app in the background).
  system,

  /// Passed gating but no visible surface (the relevant surface pref is off).
  silent,

  /// Suppressed by gating (pref off, duplicate, or currently viewing target).
  suppressed,
}

/// What a host does with one classified notification, as
/// [decideNotification] decides it.
@immutable
class NotificationDecision {
  const NotificationDecision({
    required this.surface,
    this.cue = false,
    this.systemSound = false,
    this.countsUnread = false,
  });

  /// Nothing to do: the notification is off, or its target is in front.
  static const suppressed = NotificationDecision(
    surface: NotificationSurface.suppressed,
  );

  final NotificationSurface surface;

  /// Play the notification cue ("Sound" with "Sound Always").
  final bool cue;

  /// A system notification makes its sound ("Sound").
  final bool systemSound;

  /// A channel message counts as unread, even when it does not alert.
  final bool countsUnread;

  @override
  bool operator ==(Object other) =>
      other is NotificationDecision &&
      other.surface == surface &&
      other.cue == cue &&
      other.systemSound == systemSound &&
      other.countsUnread == countsUnread;

  @override
  int get hashCode => Object.hash(surface, cue, systemSound, countsUnread);

  @override
  String toString() =>
      'NotificationDecision(${surface.name}, cue: $cue, '
      'systemSound: $systemSound, countsUnread: $countsUnread)';
}

/// Whether notifications of [kind] are on in [settings]. A failed reply
/// follows the chat toggle; a test push only proves delivery and is never
/// shown.
///
/// A scheduled task of an Open WebUI account follows that account's own
/// stored choice, never [settings]: during a switch they still hold the
/// previous account's. Any other follows the Hermes switch. Push subscribes
/// to `cron` by the same rule.
///
/// A calendar alert follows the Calendar Reminders switch of the account its
/// [scope] names, which [settings] hold only for the account in use.
bool notificationKindEnabled(
  NotificationKind kind,
  AppSettings settings, {
  String? scope,
}) => switch (kind) {
  NotificationKind.chatCompletion ||
  NotificationKind.replyFailed => settings.notificationChatEnabled,
  NotificationKind.channelMessage => settings.notificationChannelEnabled,
  NotificationKind.scheduledTask ||
  NotificationKind.scheduledTaskFailed => switch (NotificationScope.tryParse(
    scope,
  )) {
    OpenWebUiNotificationScope(:final accountId) =>
      openWebUiAccountScheduledTasksEnabled(accountId),
    _ => settings.notificationScheduledEnabled,
  },
  NotificationKind.calendarAlert => switch (NotificationScope.tryParse(scope)) {
    OpenWebUiNotificationScope(:final accountId)
        when accountId != currentPreferenceAccountId() =>
      openWebUiAccountCalendarRemindersEnabled(accountId),
    _ => settings.notificationCalendarEnabled,
  },
  NotificationKind.pushTest => false,
  NotificationKind.chatWaiting => settings.notificationWaitingEnabled,
};

bool notificationAlertsEnabled(
  AppSettings settings,
  NotificationKind kind, {
  bool? scopeEnabled,
  String? scope,
}) =>
    (scopeEnabled ?? settings.notificationsEnabled) &&
    notificationKindEnabled(kind, settings, scope: scope);

/// How long a prompt a run waits on the person for waits before it alerts.
/// The Hermes plugin waits as long before it pushes.
const Duration kWaitingAlertGrace = Duration(seconds: 10);

NotificationSurface notificationSurface(
  AppSettings settings, {
  required bool foreground,
}) {
  if (foreground) {
    return settings.notificationInAppBanner
        ? NotificationSurface.banner
        : NotificationSurface.silent;
  }
  return settings.notificationSystem
      ? NotificationSurface.system
      : NotificationSurface.silent;
}

/// The gating chain for a classified notification. Pure: the host supplies
/// what only it knows, whether the app is in front ([foreground]) and whether
/// the user is looking at the notification's chat or channel ([viewing]), and
/// performs what comes back.
///
/// The phone's router keeps these steps inline, between side effects of its
/// own (de-duplication, push coverage, claims) and with the master toggle of
/// the notification's account; a test of the router pins it to the answers
/// here. The phone offers no mentions-only switch, so that setting stays off
/// there.
///
/// In order:
/// 1. the master toggle, then the toggle for [kind] (a scheduled task's by
///    its [scope], see [notificationKindEnabled]): off, nothing alerts,
///    though a channel message goes on to be counted (Open WebUI counts
///    before it reads any notification setting);
/// 2. content the user is looking at, but only in the foreground (in the
///    background no view is seen, so the chat just left still notifies, as
///    Open WebUI's `(notViewingChat) || isInBackground`);
/// 3. a channel message counts as unread from here on;
/// 4. either toggle off from step 1, or [alert] false (a channel set to
///    mentions only, not mentioning the user), shows nothing, as in Open
///    WebUI; nor does a channel message that is
///    neither a mention nor [direct] while
///    [AppSettings.notificationChannelMentionsOnly] is on;
/// 5. the cue plays for every alert when "Sound" and "Sound Always" are on;
/// 6. exactly one surface by lifecycle: the in-app banner in front, the
///    system notification in the background, or silent when that surface is
///    off.
NotificationDecision decideNotification({
  required AppSettings settings,
  required NotificationKind kind,
  String? scope,
  required bool foreground,
  required bool viewing,
  bool alert = true,
  bool mention = false,
  bool direct = false,
}) {
  final countsUnread = kind == NotificationKind.channelMessage;
  final alerts = notificationAlertsEnabled(settings, kind, scope: scope);
  if (!alerts && !countsUnread) return NotificationDecision.suppressed;
  if (foreground && viewing) return NotificationDecision.suppressed;

  final mentionsOnly =
      kind == NotificationKind.channelMessage &&
      settings.notificationChannelMentionsOnly &&
      !mention &&
      !direct;
  if (!alerts || !alert || mentionsOnly) {
    return NotificationDecision(
      surface: NotificationSurface.suppressed,
      countsUnread: countsUnread,
    );
  }

  final cue = settings.notificationSound && settings.notificationSoundAlways;
  final surface = notificationSurface(settings, foreground: foreground);
  return NotificationDecision(
    surface: surface,
    cue: cue,
    systemSound:
        surface == NotificationSurface.system && settings.notificationSound,
    countsUnread: countsUnread,
  );
}
