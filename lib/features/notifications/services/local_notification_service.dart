import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../../core/utils/current_localizations.dart';
import '../../../l10n/app_localizations.dart';

import 'package:conduit/shared/utils/chat_title_text.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/calendar/calendar_reminder_scheduler.dart';
import 'package:conduit_core/features/calendar/calendar_reminders.dart';
import 'package:conduit_core/features/calendar/calendar_time.dart'
    show instantFromNanoseconds;
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';

import 'package:conduit_core/features/notifications/models/notification_tap.dart';
import 'package:conduit_core/features/notifications/services/notification_threads.dart';
import 'package:conduit_core/features/notifications/services/notification_router.dart';

export 'package:conduit_core/features/notifications/models/notification_tap.dart';

part 'local_notification_service.g.dart';

/// Wraps a single [FlutterLocalNotificationsPlugin] instance for OS-level
/// message notifications. This owns its own `conduit_messages` channel and never
/// requests permission at init — permission is requested only when the user opts
/// in.
class LocalNotificationService
    implements CalendarReminderPort, NotificationDeliveryPort {
  LocalNotificationService({DateTime Function() now = DateTime.now})
    : _idCounter = now().millisecondsSinceEpoch & 0x7fffffff;

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  static const String _channelId = 'conduit_messages';

  /// Calendar reminders get their own channel, so they can be silenced or
  /// given another sound in the system settings without touching messages.
  static const String _calendarChannelId = 'conduit_calendar';

  bool _initialized = false;

  /// Monotonic OS-notification id. Using a counter (rather than a hash of the
  /// dedup key) avoids 31-bit hash collisions silently replacing a notification
  /// in the drawer. De-duplication is handled upstream by the router.
  ///
  /// It starts at the launch time in milliseconds (31 bits, so it wraps about
  /// every 24.8 days), not at 0, so ids stay unique across launches: the iOS
  /// push extension removes the app's notification by the id the shared
  /// ledger keeps for 3 days, and on iOS a reused id replaces the older
  /// notification under it.
  int _idCounter;

  /// The id the next notification posts with, handed out ahead of [show] so
  /// it can be claimed under (see `NotificationClaim`).
  @override
  int nextNotificationId() => _idCounter = (_idCounter + 1) & 0x7fffffff;

  final StreamController<NotificationTap> _taps =
      StreamController<NotificationTap>.broadcast();

  /// Emits when the user taps a message notification while the app is running.
  Stream<NotificationTap> get taps => _taps.stream;

  Future<void>? _initializing;

  /// Initializes the plugin exactly once. Concurrent callers (e.g. several
  /// `show()`s racing before setup completes) share the same in-flight future
  /// instead of each running `_plugin.initialize()` in parallel.
  Future<void> initialize() {
    if (_initialized) return Future<void>.value();
    if (!Platform.isAndroid && !Platform.isIOS) return Future<void>.value();
    return _initializing ??= _doInitialize();
  }

  Future<void> _doInitialize() async {
    try {
      const androidSettings = AndroidInitializationSettings(
        '@mipmap/ic_launcher',
      );
      // No permission requests at init — see class doc.
      const iosSettings = DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      );
      const settings = InitializationSettings(
        android: androidSettings,
        iOS: iosSettings,
      );

      await _plugin.initialize(
        settings: settings,
        onDidReceiveNotificationResponse: _onResponse,
      );

      if (Platform.isAndroid) {
        await _createAndroidChannel();
      }

      _initialized = true;
    } catch (e, st) {
      // Contain init failures here so they can't bubble into notification
      // routing. _initialized stays false so a later call can retry.
      DebugLogger.error(
        'failed to initialize local notifications',
        error: e,
        stackTrace: st,
        scope: 'notifications/system',
      );
    } finally {
      _initializing = null;
    }
  }

  Future<void> _createAndroidChannel() async {
    final l10n = currentAppLocalizations();
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    await android?.createNotificationChannel(
      AndroidNotificationChannel(
        _channelId,
        l10n.notificationChannelMessagesName,
        description: l10n.notificationChannelMessagesDescription,
        importance: Importance.high,
      ),
    );
    await android?.createNotificationChannel(
      AndroidNotificationChannel(
        _calendarChannelId,
        l10n.notificationChannelCalendarName,
        description: l10n.notificationChannelCalendarDescription,
        importance: Importance.high,
      ),
    );
  }

  void _onResponse(NotificationResponse response) {
    // The plugin singleton keeps this callback registered after dispose(), so a
    // late tap could otherwise add to a closed controller and throw.
    if (_taps.isClosed) return;
    final tap = _tapOf(response.payload);
    if (tap != null) {
      _taps.add(tap);
    }
  }

  /// The notification that cold-launched the app, if any (e.g. tapped from a
  /// killed state). Returns null when the launch was not from a notification.
  Future<NotificationTap?> launchTap() async {
    if (!Platform.isAndroid && !Platform.isIOS) return null;
    final details = await _plugin.getNotificationAppLaunchDetails();
    if (details?.didNotificationLaunchApp != true) return null;
    return _tapOf(details?.notificationResponse?.payload);
  }

  /// What a tapped notification of this app opens: a message's target, or a
  /// calendar reminder's event.
  static NotificationTap? _tapOf(String? payload) =>
      NotificationTap.tryDecode(payload) ??
      ScheduledCalendarReminder.tryDecode(0, payload)?.tap;

  Future<bool> requestPermissions() async {
    if (Platform.isAndroid) {
      final android = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      return await android?.requestNotificationsPermission() ?? false;
    }
    if (Platform.isIOS) {
      final ios = _plugin
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();
      return await ios?.requestPermissions(alert: true, sound: true) ??
          false;
    }
    return false;
  }

  /// Opens the OS notification settings for this app. Returns false when the
  /// platform has no such screen or it could not be launched.
  Future<bool> openSystemSettings() async {
    if (!Platform.isAndroid && !Platform.isIOS) return false;
    try {
      return await _plugin.openAppNotificationSettings() ?? false;
    } catch (error) {
      DebugLogger.warning(
        'open-system-settings-failed',
        scope: 'notifications/local',
        data: {'error': error.toString()},
      );
      return false;
    }
  }

  @override
  Future<bool> ready() async {
    if (!Platform.isAndroid && !Platform.isIOS) return false;
    if (!_initialized) await initialize();
    return _initialized &&
        !(Platform.isAndroid && await _androidBlocksMessages());
  }

  /// Posts an OS notification for [notification]. No-ops on unsupported
  /// platforms, and before [ready] has set the plugin up. Nothing is awaited
  /// before the post ([NotificationDeliveryPort.ready]).
  ///
  /// [playSound] honors the user's notification-sound preference. Note Android
  /// 8+ governs sound at the channel level, so the per-notification flag is
  /// best-effort there; it is authoritative on iOS.
  ///
  /// [id] is one [nextNotificationId] handed out; a fresh one by default. On
  /// Android the notification is tagged with its dedup key, which push posts
  /// under too.
  @override
  Future<bool> show(
    AppNotification notification, {
    required bool playSound,
    int? id,
  }) async {
    if (!_initialized) return false;

    final l10n = currentAppLocalizations();
    final title = notificationDisplayTitle(notification, l10n);
    final body = notificationDisplayBody(notification, l10n);

    final androidDetails = AndroidNotificationDetails(
      _channelId,
      l10n.notificationChannelMessagesName,
      channelDescription: l10n.notificationChannelMessagesDescription,
      importance: Importance.high,
      priority: Priority.high,
      icon: '@mipmap/ic_launcher',
      playSound: playSound,
      tag: notification.dedupKey,
      groupKey: notificationThreadOf(notification),
    );
    final iosDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: false,
      presentSound: playSound,
      threadIdentifier: notificationThreadOf(notification),
    );

    try {
      await _plugin.show(
        id: id ?? nextNotificationId(),
        title: title,
        body: body,
        notificationDetails: NotificationDetails(
          android: androidDetails,
          iOS: iosDetails,
        ),
        payload: NotificationTap.encode(notification),
      );
      return true;
    } catch (e, st) {
      DebugLogger.error(
        'failed to show system notification',
        error: e,
        stackTrace: st,
        scope: 'notifications/system',
      );
      return false;
    }
  }

  /// Android drops a post in a channel the person blocked, or with the app's
  /// notifications off, without an error.
  Future<bool> _androidBlocksMessages() async {
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    try {
      return messagesBlocked(
        enabled: await android?.areNotificationsEnabled(),
        channels: await android?.getNotificationChannels(),
      );
    } catch (_) {
      return false;
    }
  }

  /// Whether Android shows none of this app's message notifications: they
  /// are off ([enabled]), or their channel among [channels] is.
  @visibleForTesting
  static bool messagesBlocked({
    required bool? enabled,
    required List<AndroidNotificationChannel>? channels,
  }) =>
      enabled == false ||
      (channels ?? const []).any(
        (channel) =>
            channel.id == _channelId && channel.importance == Importance.none,
      );

  /// Whether calendar reminders can fire on the minute, as last checked by
  /// [canScheduleExactReminders]: on Android only with the "Alarms &
  /// reminders" permission, always elsewhere. Null until checked.
  bool? get exactRemindersAllowed => _exactRemindersAllowed;
  bool? _exactRemindersAllowed;

  /// Checks, and remembers, whether calendar reminders can fire on the
  /// minute ([exactRemindersAllowed]).
  @override
  Future<bool> canScheduleExactReminders() async {
    if (!Platform.isAndroid) return _exactRemindersAllowed = true;
    if (!_initialized) await initialize();
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    try {
      return _exactRemindersAllowed =
          await android?.canScheduleExactNotifications() ?? false;
    } catch (_) {
      return _exactRemindersAllowed = false;
    }
  }

  /// Opens Android's "Alarms & reminders" screen for this app, where the user
  /// can let calendar reminders fire on the minute. Returns whether it is
  /// allowed afterwards.
  Future<bool> requestExactReminders() async {
    if (!Platform.isAndroid) return true;
    if (!_initialized) await initialize();
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    try {
      await android?.requestExactAlarmsPermission();
    } catch (error) {
      DebugLogger.warning(
        'request-exact-alarms-failed',
        scope: 'notifications/calendar',
        data: {'error': error.toString()},
      );
    }
    return canScheduleExactReminders();
  }

  /// Schedules [reminder] for [scope] to be posted at its
  /// [CalendarReminder.fireAt], also while the app is not running. Returns
  /// false when it could not be scheduled.
  ///
  /// [exact] is whether it may fire on the minute
  /// ([canScheduleExactReminders]); otherwise Android posts it at roughly that
  /// time. The app never prompts for the permission on its own.
  @override
  Future<bool> scheduleCalendarReminder(
    CalendarReminder reminder, {
    required int id,
    required String scope,
    required String title,
    required String body,
    required bool playSound,
    required bool exact,
  }) async {
    if (!Platform.isAndroid && !Platform.isIOS) return false;
    if (!_initialized) await initialize();

    try {
      await _plugin.zonedSchedule(
        id: id,
        title: title,
        body: body,
        scheduledDate: tz.TZDateTime.from(reminder.fireAt, tz.UTC),
        notificationDetails: _calendarDetails(
          scope,
          reminder,
          playSound: playSound,
        ),
        androidScheduleMode: exact
            ? AndroidScheduleMode.exactAllowWhileIdle
            : AndroidScheduleMode.inexactAllowWhileIdle,
        payload: ScheduledCalendarReminder.encode(
          key: reminder.key,
          scope: scope,
          eventId: reminder.eventId,
          startAtNs: reminder.startAtNs,
          fireAt: reminder.fireAt,
          fingerprint: calendarReminderFingerprint(
            reminder,
            title: title,
            body: body,
            exact: exact,
            playSound: playSound,
          ),
        ),
      );
      return true;
    } catch (e, st) {
      DebugLogger.error(
        'failed to schedule calendar reminder',
        error: e,
        stackTrace: st,
        scope: 'notifications/calendar',
      );
      return false;
    }
  }

  @override
  Future<bool> postCalendarReminder(
    CalendarReminder reminder, {
    required int id,
    required String scope,
    required String title,
    required String body,
    required bool playSound,
  }) async {
    if (!Platform.isAndroid && !Platform.isIOS) return false;
    if (!_initialized) await initialize();
    try {
      await _plugin.show(
        id: id,
        title: title,
        body: body,
        notificationDetails: _calendarDetails(
          scope,
          reminder,
          playSound: playSound,
        ),
        payload: ScheduledCalendarReminder.encode(
          key: reminder.key,
          scope: scope,
          eventId: reminder.eventId,
          startAtNs: reminder.startAtNs,
          fireAt: reminder.fireAt,
          fingerprint: '',
        ),
      );
      return true;
    } catch (e, st) {
      DebugLogger.error(
        'failed to post calendar reminder',
        error: e,
        stackTrace: st,
        scope: 'notifications/calendar',
      );
      return false;
    }
  }

  NotificationDetails _calendarDetails(
    String scope,
    CalendarReminder reminder, {
    required bool playSound,
  }) {
    final l10n = currentAppLocalizations();
    return NotificationDetails(
      android: AndroidNotificationDetails(
        _calendarChannelId,
        l10n.notificationChannelCalendarName,
        channelDescription: l10n.notificationChannelCalendarDescription,
        importance: Importance.high,
        priority: Priority.high,
        category: AndroidNotificationCategory.reminder,
        icon: '@mipmap/ic_launcher',
        playSound: playSound,
        // Android lists posted notifications without their payload; the tag
        // is what [cancelScope] finds them by.
        tag: _reminderTag(scope, reminder.key),
      ),
      iOS: DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: false,
        presentSound: playSound,
        threadIdentifier: '$scope|calendar',
      ),
    );
  }

  /// The calendar reminders scheduled and not yet posted, for every account.
  @override
  Future<List<ScheduledCalendarReminder>> scheduledCalendarReminders() async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      return const <ScheduledCalendarReminder>[];
    }
    if (!_initialized) await initialize();
    final pending = await _plugin.pendingNotificationRequests();
    return [
      for (final request in pending)
        ?ScheduledCalendarReminder.tryDecode(request.id, request.payload),
    ];
  }

  @override
  Future<void> cancel(int id, {required String tag}) async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    if (!_initialized) await initialize();
    // [show] posts under the dedup key as Android's tag; iOS has none.
    await _plugin.cancel(id: id, tag: tag);
  }

  /// Unschedules the reminder scheduled under [id].
  @override
  Future<void> cancelScheduled(int id) async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    if (!_initialized) await initialize();
    await _plugin.cancel(id: id);
  }

  @override
  Future<void> cancelReminder(
    int id, {
    required String scope,
    required String key,
  }) => cancel(id, tag: _reminderTag(scope, key));

  static String _reminderTag(String scope, String key) =>
      '$scope|calendar|$key';

  /// Clears all posted message notifications — used when signing out of
  /// everything, so nothing deep-links into data that is gone.
  Future<void> cancelAll() async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    // Behind a [show] still waiting for the plugin, which would otherwise
    // post after this cleared everything.
    if (!_initialized) await initialize();
    await _plugin.cancelAll();
  }

  /// Clears the posted notifications of one account or connection ([scope],
  /// see [NotificationScope]), leaving every other one in place. Notifications
  /// posted before they carried a scope go too, where they can still be told
  /// apart (iOS): which account they belong to is no longer known.
  @override
  Future<void> cancelScope(String scope) async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    if (!_initialized) await initialize();
    try {
      final active = await _plugin.getActiveNotifications();
      for (final notification in notificationsInScope(active, scope)) {
        await _plugin.cancel(id: notification.id!, tag: notification.tag);
      }
    } catch (e, st) {
      DebugLogger.error(
        'failed to clear scoped notifications',
        error: e,
        stackTrace: st,
        scope: 'notifications/system',
      );
    }
  }

  /// Which of the posted [active] notifications [cancelScope] clears for
  /// [scope]: this app's message notifications of that scope, and those
  /// without one. Others (a voice call's, say) are left alone.
  @visibleForTesting
  static List<ActiveNotification> notificationsInScope(
    List<ActiveNotification> active,
    String scope,
  ) => [
    for (final notification in active)
      if (notification.id != null && _isInScope(notification, scope))
        notification,
  ];

  static bool _isInScope(ActiveNotification notification, String scope) {
    final tap = NotificationTap.tryDecode(notification.payload);
    if (tap != null) return tap.scope == null || tap.scope == scope;
    final reminder = ScheduledCalendarReminder.tryDecode(
      notification.id ?? 0,
      notification.payload,
    );
    if (reminder != null) return reminder.scope == scope;
    // Android lists posted notifications without their payload. Their tag,
    // the dedup key [show] posts with, starts with the scope.
    return notification.tag?.startsWith('$scope|') ?? false;
  }

  void dispose() {
    _taps.close();
  }
}

@Riverpod(keepAlive: true)
LocalNotificationService localNotificationService(Ref ref) {
  final service = LocalNotificationService();
  ref.onDispose(service.dispose);
  return service;
}

/// A pushed calendar alert's line, written here from the start it names.
String _calendarStartsAt(AppNotification notification, AppLocalizations l10n) {
  final alert = calendarAlertOf(notification.sourceId);
  if (alert == null) return '';
  final start = instantFromNanoseconds(alert.startAtNs).toLocal();
  final clock = (ui.PlatformDispatcher.instance.alwaysUse24HourFormat
      ? DateFormat.Hm
      : DateFormat.jm)(l10n.localeName).format(start);
  return l10n.calendarReminderStartsAt(clock);
}

/// The title a notification is shown with: its own, or when it has none, a
/// waiting chat's line or the generic one, as the push receivers write them.
String notificationDisplayTitle(
  AppNotification notification,
  AppLocalizations l10n,
) => switch (notification.kind) {
  NotificationKind.chatCompletion ||
  NotificationKind.replyFailed ||
  NotificationKind.chatWaiting when notification.title.trim().isNotEmpty =>
    chatTitleText(l10n, notification.title.trim()),
  _ when notification.title.trim().isNotEmpty => notification.title.trim(),
  NotificationKind.chatWaiting => l10n.pushWaitingTitle,
  NotificationKind.scheduledTaskFailed => l10n.pushCronTitle,
  NotificationKind.calendarAlert => l10n.calendarUntitledEvent,
  _ => l10n.notificationDefaultTitle,
};

/// The line the in-app banner shows: the title and the text, whichever of
/// them there is. A reply can have neither, such as one that is only an image
/// in a chat without a title yet.
String notificationBannerText(
  AppNotification notification,
  AppLocalizations l10n,
) {
  final line = [
    if (notification.title.trim().isNotEmpty)
      notificationDisplayTitle(notification, l10n),
    notificationDisplayBody(notification, l10n).trim(),
  ].where((part) => part.isNotEmpty).join(': ');
  return line.isEmpty ? notificationDisplayTitle(notification, l10n) : line;
}

/// The text a notification is shown with: its body, or for a failed reply
/// without one, that the reply failed; for a waiting chat, always the
/// device's own line. The system notification and the in-app banner both
/// say it.
String notificationDisplayBody(
  AppNotification notification,
  AppLocalizations l10n,
) => switch (notification.kind) {
  NotificationKind.chatWaiting => l10n.notificationWaitingBody,
  NotificationKind.scheduledTaskFailed => l10n.pushCronFailedBody,
  NotificationKind.calendarAlert => _calendarStartsAt(notification, l10n),
  NotificationKind.replyFailed when notification.body.isEmpty =>
    l10n.notificationReplyFailedBody,
  _ => notification.body,
};
