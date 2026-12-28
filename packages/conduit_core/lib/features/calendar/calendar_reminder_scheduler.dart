import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:conduit_core/features/calendar/calendar_reminders.dart';
import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/models/notification_tap.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:meta/meta.dart';

/// How far ahead reminders are scheduled. A sync happens on every app start,
/// resume and finished reply, so this only has to cover the time the app may
/// stay unopened.
const Duration calendarReminderHorizon = Duration(days: 14);

/// A reminder due this soon is posted at once rather than scheduled: the
/// notification plugin refuses a time that has passed by the moment it checks.
const Duration _dueMargin = Duration(seconds: 5);

/// A signed-in account a sync schedules reminders for: its scope, its user
/// (reminders are for the events it organizes), whether its reminders are on
/// (its own notifications and Calendar Reminders switches) and its sound
/// setting.
typedef CalendarReminderAccount = ({
  String scope,
  String userId,
  bool enabled,
  bool playSound,
});

/// A calendar reminder the device has scheduled, read back from its payload.
///
/// The payload is JSON with the occurrence's agenda key under
/// `calendarReminder`, its account under `scope`, its event and start under
/// `event` and `start` (nanoseconds since the epoch), when it fires under
/// `fireAt` (milliseconds since the epoch) and what it was scheduled as under
/// `fingerprint`. It carries no `kind`: the app's notification-tap decoder
/// ignores it, and [tap] says what a tap on it opens.
@immutable
class ScheduledCalendarReminder {
  const ScheduledCalendarReminder({
    required this.id,
    required this.key,
    required this.scope,
    required this.fingerprint,
    this.eventId,
    this.startAtNs,
    this.fireAt,
  });

  /// The OS notification id it is scheduled under.
  final int id;

  /// The event occurrence's agenda key ([CalendarReminder.key]).
  final String key;

  /// The account it was scheduled for ([NotificationScope] string).
  final String scope;

  /// The event and the start it alerts; null in a payload from before they
  /// were written.
  final String? eventId;
  final int? startAtNs;

  /// What a tap on it opens: its occurrence ([dedupKey]), in its account.
  /// Null when the payload did not say which, which opens the app only.
  NotificationTap? get tap => switch (dedupKey) {
    final String key => NotificationTap(
      kind: NotificationKind.calendarAlert,
      sourceId: key,
      scope: scope,
    ),
    null => null,
  };

  /// The key its alert is known by ([calendarAlertDedupKey]); null when the
  /// payload did not say which event and start.
  String? get dedupKey => switch ((eventId, startAtNs)) {
    (final String eventId, final int startAtNs) => calendarAlertDedupKey(
      eventId,
      startAtNs,
    ),
    _ => null,
  };

  /// When it fires, in UTC; null when the payload did not say.
  final DateTime? fireAt;

  /// What it was scheduled as ([calendarReminderFingerprint]), so a resync can
  /// tell a reminder that still matches from one that has to be replaced.
  final String fingerprint;

  static String encode({
    required String key,
    required String scope,
    required String eventId,
    required int startAtNs,
    required DateTime fireAt,
    required String fingerprint,
  }) => jsonEncode({
    'calendarReminder': key,
    'scope': scope,
    'event': eventId,
    'start': startAtNs,
    'fireAt': fireAt.millisecondsSinceEpoch,
    'fingerprint': fingerprint,
  });

  /// The reminder scheduled under [id] with [payload]; null for any other
  /// notification.
  static ScheduledCalendarReminder? tryDecode(int id, String? payload) {
    if (payload == null || payload.isEmpty) return null;
    try {
      final map = jsonDecode(payload);
      if (map is! Map) return null;
      final key = map['calendarReminder'];
      final scope = map['scope'];
      final fingerprint = map['fingerprint'];
      final fireAt = map['fireAt'];
      final eventId = map['event'];
      final startAtNs = map['start'];
      if (key is! String || key.isEmpty) return null;
      if (scope is! String || NotificationScope.tryParse(scope) == null) {
        return null;
      }
      return ScheduledCalendarReminder(
        id: id,
        key: key,
        scope: scope,
        eventId: eventId is String && eventId.isNotEmpty ? eventId : null,
        startAtNs: startAtNs is int ? startAtNs : null,
        fireAt: fireAt is int
            ? DateTime.fromMillisecondsSinceEpoch(fireAt, isUtc: true)
            : null,
        fingerprint: fingerprint is String ? fingerprint : '',
      );
    } catch (_) {
      return null;
    }
  }
}

/// Everything a scheduled reminder shows or fires on, so a change to any of it
/// schedules the reminder again. That includes whether it fires on the minute,
/// so allowing exact alarms later moves the pending reminders onto them, and
/// its sound, which iOS fixes when a reminder is scheduled.
String calendarReminderFingerprint(
  CalendarReminder reminder, {
  required String title,
  required String body,
  required bool exact,
  required bool playSound,
}) => [
  reminder.fireAt.millisecondsSinceEpoch,
  title,
  body,
  exact ? 'exact' : 'inexact',
  playSound ? 'sound' : 'silent',
].join('|');

/// An agenda read for an account the app holds no usable session for: none
/// saved, or its token expired. As final as the server's 401.
final class CalendarSessionUnusable implements Exception {
  const CalendarSessionUnusable();
}

/// Whether [error] is the server refusing a calendar read (401, or 403 for a
/// calendar it no longer lets the account use, or one turned off), or the
/// app holding no usable session for it, rather than a read that failed and
/// says nothing about access.
bool calendarReadRefused(Object error) =>
    error is CalendarSessionUnusable ||
    (error is DioException &&
        const {401, 403}.contains(error.response?.statusCode));

/// The device's local notifications, as calendar reminders use them. The app
/// implements it on flutter_local_notifications.
abstract interface class CalendarReminderPort {
  /// Whether calendar reminders can fire on the minute: on Android only with
  /// the "Alarms & reminders" permission.
  Future<bool> canScheduleExactReminders();

  /// The calendar reminders scheduled and not yet posted, for every account.
  Future<List<ScheduledCalendarReminder>> scheduledCalendarReminders();

  /// A fresh id for a reminder to be handed over under.
  int nextNotificationId();

  /// Schedules [reminder] for [scope] to be posted at its
  /// [CalendarReminder.fireAt], also while the app is not running. Returns
  /// false when it could not be scheduled.
  ///
  /// [exact] is whether it may fire on the minute
  /// ([canScheduleExactReminders]); otherwise it is posted at roughly that
  /// time.
  Future<bool> scheduleCalendarReminder(
    CalendarReminder reminder, {
    required int id,
    required String scope,
    required String title,
    required String body,
    required bool playSound,
    required bool exact,
  });

  /// Posts [reminder] for [scope] now. Returns false when it could not be
  /// posted.
  Future<bool> postCalendarReminder(
    CalendarReminder reminder, {
    required int id,
    required String scope,
    required String title,
    required String body,
    required bool playSound,
  });

  /// Unschedules the reminder scheduled under [id].
  Future<void> cancelScheduled(int id);

  /// Takes back the reminder [key] of [scope] under [id], scheduled or posted
  /// by now.
  Future<void> cancelReminder(
    int id, {
    required String scope,
    required String key,
  });

  /// Removes the notifications posted for [scope].
  Future<void> cancelScope(String scope);
}

/// Keeps the device's scheduled calendar reminders in line with the calendar
/// of every signed-in Open WebUI account.
///
/// Open WebUI raises `calendar:alert` over the socket only, so nothing reaches
/// a phone whose app is in the background. Instead, every [sync] reads the
/// next [calendarReminderHorizon] of the agenda and schedules each upcoming
/// alert as a local notification, which the OS posts on time even when the
/// app is not running. A sync keeps the reminders that still match, replaces
/// the changed ones and drops those whose event moved away, was deleted or
/// lost its alert. An alert whose time has passed while its event has not
/// started yet is posted at once. What was handed to the OS is remembered, so
/// no occurrence is posted twice.
///
/// Reminders belong to the account they were scheduled for: a sync goes
/// through each signed-in account in turn, unschedules those of an account no
/// longer signed in, and signing out of an account takes back its own
/// ([signedOut]).
class CalendarReminderScheduler {
  CalendarReminderScheduler({
    required CalendarReminderPort notifications,
    required bool Function() enabled,
    required List<CalendarReminderAccount>? Function() accounts,
    required bool? Function(String scope) access,
    required Future<List<CalendarAgendaItem>> Function(
      String scope,
      DateTime start,
      DateTime end,
    )
    fetchAgenda,
    required ({String title, String body}) Function(CalendarReminder reminder)
    text,
    Future<bool> Function(
      String alertKey,
      int notificationId,
      DateTime alertsAt,
    )?
    claimAlert,
    Future<void> Function(String alertKey, int notificationId)? releaseAlert,
    void Function()? onPlanned,
  }) : _notifications = notifications,
       _enabled = enabled,
       _accounts = accounts,
       _access = access,
       _fetchAgenda = fetchAgenda,
       _text = text,
       _claimAlert = claimAlert,
       _releaseAlert = releaseAlert,
       _onPlanned = onPlanned;

  /// Claims an occurrence's alert (`<scope>|<calendarAlertDedupKey>`) in the
  /// ledger a push checks, for the reminder under a notification id that
  /// alerts at a time: false when a push already alerted it. The first claim
  /// under an id says the reminder is planned, the next that the system has
  /// it: a push alerts in place of a planned one, whatever the time, and of
  /// one that has not alerted yet, and takes it back. After that time a push
  /// is only listed, even once the reminder was dismissed. Null where there
  /// is no ledger.
  final Future<bool> Function(
    String alertKey,
    int notificationId,
    DateTime alertsAt,
  )?
  _claimAlert;

  /// Gives back the claim of a reminder under a notification id that was not
  /// handed over, or was taken back before it alerted.
  final Future<void> Function(String alertKey, int notificationId)?
  _releaseAlert;

  /// Told by each sync that finds a reminder to come.
  final void Function()? _onPlanned;

  final CalendarReminderPort _notifications;

  /// Whether the device lets reminders through (System Notifications).
  final bool Function() _enabled;

  /// The signed-in accounts; null while they are not known, which leaves
  /// every reminder in place.
  final List<CalendarReminderAccount>? Function() _accounts;

  /// Whether the account of a scope can use the calendar; null while that is
  /// not known, which leaves its reminders scheduled so far in place.
  final bool? Function(String scope) _access;

  /// The agenda of the account of a scope between two instants. Throws when
  /// it could not be read, which leaves its reminders in place.
  final Future<List<CalendarAgendaItem>> Function(
    String scope,
    DateTime start,
    DateTime end,
  )
  _fetchAgenda;
  final ({String title, String body}) Function(CalendarReminder reminder) _text;

  Future<void>? _running;
  bool _again = false;
  bool _disposed = false;

  /// Accounts signed out since the current sync began; null stands for all.
  final _signedOut = <String?>{};

  /// Brings the scheduled reminders up to date. Calls made while one runs are
  /// folded into a single follow-up run.
  Future<void> sync() {
    if (_disposed) return Future<void>.value();
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    return _running = _runUntilSettled().whenComplete(() => _running = null);
  }

  Future<void> _runUntilSettled() async {
    // The limit is shared, and each account is synced against the others'
    // reminders as they stand when its turn comes: a later account may free
    // places (its events deleted, or a replacement the OS refused) after an
    // earlier one was cut, or fill them with later reminders. So one pass
    // that cut anything at the limit and changed what is pending is followed
    // by another, once.
    var limitPasses = 1;
    do {
      _again = false;
      _cutAtLimit = false;
      try {
        final before = await _pending();
        await _syncOnce();
        if (_cutAtLimit && limitPasses-- > 0 && !_disposed) {
          final after = await _pending();
          if (after.length != before.length || !after.containsAll(before)) {
            _again = true;
          }
        }
      } catch (error, stackTrace) {
        DebugLogger.error(
          'calendar-reminder-sync-failed',
          scope: 'notifications/calendar',
          error: error,
          stackTrace: stackTrace,
        );
      }
    } while (_again && !_disposed);
  }

  /// Whether the current pass left out or took back a reminder because of
  /// [calendarReminderLimit].
  bool _cutAtLimit = false;

  Future<Set<String>> _pending() async => {
    for (final r in await _notifications.scheduledCalendarReminders())
      '${r.scope}|${r.key}|${r.fingerprint}',
  };

  Future<void> _syncOnce() async {
    _signedOut.clear();
    if (!_enabled()) {
      await _cancelScheduled();
      return;
    }
    final accounts = _accounts();
    if (accounts == null) return;
    final signedIn = {for (final account in accounts) account.scope};
    for (final reminder in await _notifications.scheduledCalendarReminders()) {
      if (signedIn.contains(reminder.scope)) continue;
      await _takeBackScheduled(reminder);
    }
    for (final account in accounts) {
      if (_disposed || !_enabled()) return;
      try {
        await _syncAccount(account);
      } catch (error, stackTrace) {
        // The server refused the read: the account is signed out there, or
        // may no longer use the calendar. What it allowed goes too.
        if (calendarReadRefused(error)) {
          await _cancelScheduled(account.scope);
          continue;
        }
        // Any other failed read leaves the account's reminders in place, and
        // the other accounts still sync.
        DebugLogger.error(
          'calendar-reminder-account-sync-failed',
          scope: 'notifications/calendar',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  Future<void> _syncAccount(CalendarReminderAccount account) async {
    if (!account.enabled) {
      await _cancelScheduled(account.scope);
      return;
    }
    final access = _access(account.scope);
    if (access == null) return;
    if (!access) {
      await _cancelScheduled(account.scope);
      return;
    }
    // The last check before each handover, with no await after it, so nothing
    // reaches the OS under settings the user has changed since; the sync that
    // change starts applies the new ones.
    bool signedOut() =>
        _signedOut.contains(null) || _signedOut.contains(account.scope);
    bool stale() =>
        _disposed ||
        signedOut() ||
        !_enabled() ||
        !(_accounts()?.contains(account) ?? false);

    final start = clock.now().toUtc();
    final items = await _fetchAgenda(
      account.scope,
      start,
      start.add(calendarReminderHorizon),
    );
    if (stale()) return;

    // Planned after the read, so an event that started meanwhile gets none.
    final plan = planCalendarReminders(
      items: items,
      userId: account.userId,
      now: clock.now(),
    );
    if (plan.isNotEmpty) _onPlanned?.call();
    // Checked on every sync, so reminders move onto exact alarms once the
    // user allows them (and Settings knows whether to offer it).
    final exact = await _notifications.canScheduleExactReminders();
    if (stale()) return;
    final wanted = <String, (CalendarReminder, String, String, String)>{};
    for (final reminder in plan) {
      final text = _text(reminder);
      wanted[reminder.key] = (
        reminder,
        text.title,
        text.body,
        calendarReminderFingerprint(
          reminder,
          title: text.title,
          body: text.body,
          exact: exact,
          playSound: account.playSound,
        ),
      );
    }

    final scheduled = await _notifications.scheduledCalendarReminders();
    if (stale()) return;
    // iOS keeps 64 pending notifications per app, not per account, so the
    // limit covers every account's reminders, soonest first. Each one left
    // pending counts, including a kept one about to fire; one posted at once
    // takes no place.
    final kept = {
      for (final existing in scheduled)
        if (existing.scope == account.scope &&
            wanted[existing.key]?.$4 == existing.fingerprint)
          existing.key,
    };
    final dueBy = clock.now().toUtc().add(_dueMargin);
    final queued = [
      for (final reminder in plan)
        if (reminder.fireAt.isAfter(dueBy) || kept.contains(reminder.key))
          (fireAt: reminder.fireAt, key: reminder.key, other: null),
      for (final other in scheduled)
        if (other.scope != account.scope)
          (fireAt: other.fireAt, key: other.key, other: other),
    ]..sort((a, b) => _compareFireAt(a.fireAt, b.fireAt));
    for (final left in queued.skip(calendarReminderLimit)) {
      _cutAtLimit = true;
      final other = left.other;
      if (other == null) {
        wanted.remove(left.key);
        continue;
      }
      await _takeBackScheduled(other);
      if (stale()) return;
    }

    final planned = {for (final reminder in plan) reminder.key};
    // With the system already, whether or not the app that handed them over
    // lived to record it.
    final held = <String, int>{};
    for (final existing in scheduled) {
      if (existing.scope != account.scope) continue;
      final match = wanted[existing.key];
      if (match != null && match.$4 == existing.fingerprint) {
        wanted.remove(existing.key);
        // Asked again on every sync, also for one kept from a version that
        // did not claim: a push that came before it alerted alerts instead.
        final (eventId, startAtNs, fireAt) = (
          existing.eventId,
          existing.startAtNs,
          existing.fireAt,
        );
        if (eventId != null &&
            startAtNs != null &&
            fireAt != null &&
            !await _claimHeld(
              account.scope,
              eventId,
              startAtNs,
              existing.id,
              fireAt,
            )) {
          planned.remove(existing.key);
          await _notifications.cancelReminder(
            existing.id,
            scope: account.scope,
            key: existing.key,
          );
        } else if (fireAt != null) {
          held[existing.key] = fireAt.millisecondsSinceEpoch;
        }
        if (stale()) break;
      } else {
        planned.remove(existing.key);
        await _notifications.cancelScheduled(existing.id);
        await _releaseCancelled(existing, clock.now());
        if (stale()) break;
      }
    }
    await _updateDelivered((delivered) {
      delivered[account.scope]?.removeWhere(
        (key, _) => !planned.contains(key),
      );
      if (!stale()) (delivered[account.scope] ??= {}).addAll(held);
    });
    if (stale()) return;

    for (final (reminder, title, body, _) in wanted.values) {
      if (stale()) return;
      final now = clock.now().toUtc();
      if (reminder.startAtNs <
          now.microsecondsSinceEpoch * nanosPerMicrosecond) {
        continue;
      }
      final alertAt = reminder.fireAt.millisecondsSinceEpoch;
      final due = !reminder.fireAt.isAfter(now.add(_dueMargin));
      // Fired from its schedule, or posted by an earlier sync.
      if (due && _readDelivered()[account.scope]?[reminder.key] == alertAt) {
        continue;
      }
      final id = _notifications.nextNotificationId();
      Future<bool> claim() => _claim(
        account.scope,
        reminder.eventId,
        reminder.startAtNs,
        id,
        due ? now : reminder.fireAt,
      );
      // Planned. A push for this start alerted already: a reminder would be a
      // second alert. Each sync asks again; the push's claim outlives the
      // reminder.
      if (!await claim()) continue;
      // One posted at once is claimed as with the system before it is: a push
      // comes for that very moment, and would alert beside it. An app stopped
      // in between loses it, which is rarer.
      if (due && !await claim()) continue;
      // Nothing alerted under this claim: given back, so a push alerts.
      Future<void> giveBack() async {
        await _forgetDelivered(account.scope, reminder.key);
        await _release(account.scope, reminder.eventId, reminder.startAtNs, id);
      }

      if (stale()) return giveBack();
      final handedOver = due
          ? await _notifications.postCalendarReminder(
              reminder,
              id: id,
              scope: account.scope,
              title: title,
              body: body,
              playSound: account.playSound,
            )
          : await _notifications.scheduleCalendarReminder(
              reminder,
              id: id,
              scope: account.scope,
              title: title,
              body: body,
              playSound: account.playSound,
              exact: exact,
            );
      // One for later counts only now: an app stopped before this leaves the
      // start to a push or to its next sync. One alert too many is better than
      // none.
      final counts = handedOver && (due || signedOut() || await claim());
      if (signedOut()) {
        // The sign-out's own cleanup may have run before this landed. Asked
        // before anything is written, which a sign-out may refuse.
        await _unschedule(account.scope, posted: true);
        if (!handedOver) {
          await _release(account.scope, reminder.eventId, reminder.startAtNs, id);
        }
        await _updateDelivered((delivered) => delivered.remove(account.scope));
        return;
      }
      if (!handedOver) {
        await giveBack();
      } else if (counts) {
        await _updateDelivered(
          (delivered) =>
              (delivered[account.scope] ??= {})[reminder.key] = alertAt,
        );
      } else {
        // A push took the planned one over while it was handed over, and
        // alerted; it had no reminder to take back yet. Its time may have come
        // since, and posted it.
        await _notifications.cancelReminder(
          id,
          scope: account.scope,
          key: reminder.key,
        );
      }
    }
  }

  /// Claims the alert of [eventId]'s start [startAtNs] for [scope] in the
  /// push ledger, under reminder [id]. False when a push already claimed it.
  Future<bool> _claim(
    String scope,
    String eventId,
    int startAtNs,
    int id,
    DateTime alertsAt,
  ) =>
      _claimAlert?.call(
        '$scope|${calendarAlertDedupKey(eventId, startAtNs)}',
        id,
        alertsAt,
      ) ??
      Future.value(true);

  /// Claims a reminder the system has: planned, should it have no claim yet,
  /// and with the system at once.
  Future<bool> _claimHeld(
    String scope,
    String eventId,
    int startAtNs,
    int id,
    DateTime alertsAt,
  ) async =>
      await _claim(scope, eventId, startAtNs, id, alertsAt) &&
      await _claim(scope, eventId, startAtNs, id, alertsAt);

  /// Gives back the claim of a reminder under [id] that never alerted.
  Future<void> _release(
    String scope,
    String? eventId,
    int? startAtNs,
    int id,
  ) async {
    if (eventId == null || startAtNs == null) return;
    await _releaseAlert?.call(
      '$scope|${calendarAlertDedupKey(eventId, startAtNs)}',
      id,
    );
  }

  /// Unschedules [reminder] before it alerted, forgets it, and gives back its
  /// claim, so a push for its start alerts.
  Future<void> _takeBackScheduled(ScheduledCalendarReminder reminder) async {
    await _notifications.cancelScheduled(reminder.id);
    final cancelledAt = clock.now();
    await _forgetDelivered(reminder.scope, reminder.key);
    await _releaseCancelled(reminder, cancelledAt);
  }

  /// Gives back the claim of [reminder] if it was cancelled before its time,
  /// at [cancelledAt]: one cancelled later may have alerted, so its claim
  /// stays and a push for that start is only listed.
  Future<void> _releaseCancelled(
    ScheduledCalendarReminder reminder,
    DateTime cancelledAt,
  ) async {
    final fireAt = reminder.fireAt;
    if (fireAt == null || !fireAt.isAfter(cancelledAt)) return;
    await _release(
      reminder.scope,
      reminder.eventId,
      reminder.startAtNs,
      reminder.id,
    );
  }

  /// Takes back the reminders of [scope], or of every account when null,
  /// because it signed out: scheduled and posted ones, and the record of what
  /// was handed over. A sync still running for it stops, and takes back what
  /// it handed over meanwhile.
  Future<void> signedOut(String? scope) async {
    _signedOut.add(scope);
    await _unschedule(scope);
    await _updateDelivered((delivered) {
      if (scope == null) {
        delivered.clear();
      } else {
        delivered.remove(scope);
      }
    });
  }

  /// Unschedules the reminders of [scope], or of every account when null, and
  /// forgets them, so ones that come due later can still be posted.
  Future<void> _cancelScheduled([String? scope]) async {
    final gone = await _unschedule(scope);
    await _updateDelivered((delivered) {
      for (final reminder in gone) {
        delivered[reminder.scope]?.remove(reminder.key);
      }
    });
  }

  /// Unschedules the reminders of [scope], or of every account when null, with
  /// [posted] removes those shown for it too, and gives back the claims. All
  /// are gone before the first claim is, which can fail, and nothing else is
  /// written here: a sign-out may refuse it.
  Future<List<ScheduledCalendarReminder>> _unschedule(
    String? scope, {
    bool posted = false,
  }) async {
    final gone = [
      for (final reminder in await _notifications.scheduledCalendarReminders())
        if (scope == null || reminder.scope == scope) reminder,
    ];
    final cancelledAt = <DateTime>[];
    for (final reminder in gone) {
      await _notifications.cancelScheduled(reminder.id);
      cancelledAt.add(clock.now());
    }
    if (posted && scope != null) await _notifications.cancelScope(scope);
    for (final (index, reminder) in gone.indexed) {
      await _releaseCancelled(reminder, cancelledAt[index]);
    }
    return gone;
  }

  /// The reminders the OS took, scheduled or posted: for each account,
  /// each occurrence's key with the alert time it was handed over for.
  static Map<String, Map<String, int>> _readDelivered() {
    final raw = PreferencesStore.getString(
      PreferenceKeys.calendarRemindersDelivered,
    );
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in decoded.entries)
          if (key is String && value is Map)
            key: {
              for (final MapEntry(key: occurrence, value: alertAt)
                  in value.entries)
                if (occurrence is String && alertAt is int) occurrence: alertAt,
            },
      };
    } catch (_) {
      return {};
    }
  }

  /// Applies [change] to the stored record. Read and written without a gap,
  /// so a sign-out running beside a sync cannot be overwritten by it.
  static Future<void> _updateDelivered(
    void Function(Map<String, Map<String, int>> delivered) change,
  ) {
    final delivered = _readDelivered();
    change(delivered);
    final kept = {
      for (final MapEntry(:key, :value) in delivered.entries)
        if (value.isNotEmpty) key: value,
    };
    final raw = kept.isEmpty ? null : jsonEncode(kept);
    const key = PreferenceKeys.calendarRemindersDelivered;
    if (raw == PreferencesStore.getString(key)) return Future<void>.value();
    return PreferencesStore.put(key, raw);
  }

  /// Soonest first; a reminder whose time is not known goes last.
  static int _compareFireAt(DateTime? a, DateTime? b) {
    if (a != null && b != null) return a.compareTo(b);
    return (a == null ? 1 : 0) - (b == null ? 1 : 0);
  }

  static Future<void> _forgetDelivered(String scope, String key) =>
      _updateDelivered((delivered) => delivered[scope]?.remove(key));

  void dispose() => _disposed = true;
}
