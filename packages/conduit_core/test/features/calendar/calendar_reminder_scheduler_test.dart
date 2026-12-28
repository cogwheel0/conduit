import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/calendar/calendar_reminder_accounts.dart';
import 'package:conduit_core/features/calendar/calendar_reminder_scheduler.dart';
import 'package:conduit_core/features/calendar/calendar_reminders.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show OpenWebUiAccountEntry;
import 'package:dio/dio.dart';
import 'package:test/test.dart';

const _scope = 'owui:acct-1';
const _otherScope = 'owui:acct-2';
const _me = 'user-me';
const _them = 'user-them';
const _minuteNs = 60 * 1000 * 1000 * 1000;

final _now = DateTime.utc(2026, 11, 13, 12);
final _nowNs = _now.microsecondsSinceEpoch * 1000;

/// The ledger key of the alert of event [id] starting in [minutes].
String _key(String id, int minutes, [String scope = _scope]) =>
    '$scope|${calendarAlertDedupKey(id, _nowNs + minutes * _minuteNs)}';

CalendarEventModel _event(
  String id, {
  int startInMinutes = 60,
  String title = 'Standup',
  Map<String, dynamic>? meta,
  String userId = _me,
}) => CalendarEventModel(
  id: id,
  calendarId: 'cal',
  userId: userId,
  title: title,
  startAtNs: _nowNs + startInMinutes * _minuteNs,
  meta: meta,
);

/// Keeps scheduled reminders in memory, the way the plugin's pending list
/// reports them back, and refuses a time that is not in the future, as
/// flutter_local_notifications does.
class _FakeNotifications implements CalendarReminderPort {
  final scheduled = <ScheduledCalendarReminder>[];
  final scheduledAt = <String, DateTime>{};
  final cancelled = <int>[];

  /// Reminders the user saw: posted at once, or fired from the schedule.
  final delivered = <String>[];

  /// The posted reminders still in the notification list, by account.
  final onScreen = <({String scope, String key})>{};

  /// Reminders handed to the plugin with a time that had passed.
  final rejected = <String>[];

  /// Whether the OS refuses every reminder handed over, scheduled or posted.
  bool refuse = false;
  int _nextId = 100;
  /// Holds the next schedule or post call until completed.
  Completer<void>? holdSchedule;

  /// Completed as a call reaches [holdSchedule].
  Completer<void>? held;
  final enteredSchedule = Completer<void>();

  /// Holds the answer that a reminder is scheduled until completed.
  Completer<void>? holdScheduled;
  final enteredScheduled = Completer<void>();
  bool exactAllowed = false;
  final exactByKey = <String, bool>{};
  final soundByKey = <String, bool>{};

  @override
  Future<bool> canScheduleExactReminders() async => exactAllowed;

  @override
  Future<List<ScheduledCalendarReminder>> scheduledCalendarReminders() async =>
      List.of(scheduled);

  @override
  int nextNotificationId() => _nextId++;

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
    if (!enteredSchedule.isCompleted) enteredSchedule.complete();
    if (held case final held? when !held.isCompleted) held.complete();
    await holdSchedule?.future;
    if (refuse) return false;
    if (!reminder.fireAt.isAfter(clock.now())) {
      rejected.add(reminder.key);
      return false;
    }
    scheduled.add(
      ScheduledCalendarReminder(
        id: id,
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
    scheduledAt[reminder.key] = reminder.fireAt;
    exactByKey[reminder.key] = exact;
    soundByKey[reminder.key] = playSound;
    if (holdScheduled case final hold?) {
      enteredScheduled.complete();
      await hold.future;
    }
    return true;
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
    if (!enteredSchedule.isCompleted) enteredSchedule.complete();
    if (held case final held? when !held.isCompleted) held.complete();
    await holdSchedule?.future;
    if (refuse) return false;
    delivered.add(reminder.key);
    onScreen.add((scope: scope, key: reminder.key));
    return true;
  }

  @override
  Future<void> cancelScope(String scope) async {
    onScreen.removeWhere((posted) => posted.scope == scope);
  }

  /// The system took the reminder of [item] under [id], though the app that
  /// handed it over never heard so.
  void takeAsScheduled(CalendarAgendaItem item, {required int id}) {
    final reminder = planCalendarReminders(
      items: [item],
      userId: _me,
      now: _now,
    ).single;
    scheduled.add(
      ScheduledCalendarReminder(
        id: id,
        key: reminder.key,
        scope: _scope,
        eventId: reminder.eventId,
        startAtNs: reminder.startAtNs,
        fireAt: reminder.fireAt,
        fingerprint: calendarReminderFingerprint(
          reminder,
          title: reminder.title,
          body: 'body',
          exact: exactAllowed,
          playSound: true,
        ),
      ),
    );
    scheduledAt[reminder.key] = reminder.fireAt;
  }

  @override
  Future<void> cancelReminder(
    int id, {
    required String scope,
    required String key,
  }) async {
    await cancelScheduled(id);
    onScreen.remove((scope: scope, key: key));
  }

  /// What the OS does once a scheduled reminder is due at [now]: posts it and
  /// drops it from the pending list.
  void fireDue(DateTime now) {
    scheduled.removeWhere((r) {
      if (scheduledAt[r.key]!.isAfter(now)) return false;
      delivered.add(r.key);
      onScreen.add((scope: r.scope, key: r.key));
      return true;
    });
  }

  @override
  Future<void> cancelScheduled(int id) async {
    cancelled.add(id);
    scheduled.removeWhere((r) => r.id == id);
  }

  Set<String> keysIn(String scope) => {
    for (final r in scheduled)
      if (r.scope == scope) r.key,
  };
}

/// Preferences whose writes take a while: [onWrite] runs before each one.
class _SlowPreferences extends InMemoryKeyValueStore {
  void Function()? onWrite;

  @override
  Future<bool> setString(String key, String value) {
    onWrite?.call();
    return super.setString(key, value);
  }

  @override
  Future<bool> remove(String key) {
    onWrite?.call();
    return super.remove(key);
  }
}

/// The push ledger as the device keeps it: the app's first claim for a
/// reminder says it is planned, the next under the same id that the system has
/// it. A push takes over a planned one, and one that has not alerted yet, and
/// alerts; after that it is only listed.
class _FakeLedger {
  final _entries =
      <String, ({int? id, DateTime? alertsAt, bool pushed, bool planned})>{};

  /// Alert keys the app claimed, in order.
  final claims = <String>[];

  bool claimReminder(String key, int id, DateTime alertsAt, DateTime now) {
    claims.add(key);
    final held = _entries[key];
    if (held != null &&
        (held.id == null ||
            held.pushed ||
            (held.id != id &&
                !held.planned &&
                !held.alertsAt!.isAfter(now)))) {
      return false;
    }
    _entries[key] = (
      id: id,
      alertsAt: alertsAt,
      pushed: false,
      planned: held?.id != id,
    );
    return true;
  }

  void release(String key, int id) {
    final held = _entries[key];
    if (held != null && held.id == id && !held.pushed) _entries.remove(key);
  }

  /// A push for [key] arriving at [now]: whether it alerts.
  bool push(String key, DateTime now) {
    final held = _entries[key];
    if (held == null) {
      _entries[key] = (id: null, alertsAt: null, pushed: true, planned: false);
      return true;
    }
    if (held.id == null || held.pushed) return false;
    // Due within the take-over lead: the reminder keeps its claim and alerts.
    if (!held.planned &&
        held.alertsAt!.isAfter(now) &&
        !held.alertsAt!.isAfter(now.add(const Duration(seconds: 5)))) {
      return false;
    }
    _entries[key] = (
      id: held.id,
      alertsAt: held.alertsAt,
      pushed: true,
      planned: false,
    );
    return held.planned || held.alertsAt!.isAfter(now);
  }

  /// The reminder id a key is claimed under, if the app holds it.
  int? idOf(String key) => _entries[key]?.id;
}

class _Harness {
  _Harness() {
    restart();
  }

  /// A new scheduler over the same device, as after the app restarts.
  void restart() {
    scheduler = CalendarReminderScheduler(
      notifications: notifications,
      enabled: () => enabled,
      accounts: () => accounts,
      access: (scope) => access,
      fetchAgenda: (scope, start, end) async {
        fetches++;
        fetchedScopes.add(scope);
        lastRange = (start, end);
        onFetch?.call();
        final error = fetchError;
        if (error != null) throw error;
        return scope == _scope ? agenda : otherAgenda;
      },
      text: (reminder) => (title: reminder.title, body: 'body'),
      claimAlert: claiming
          ? (key, id, alertsAt) async {
              final claimed = ledger.claimReminder(key, id, alertsAt, now);
              onClaim?.call();
              return claimed;
            }
          : null,
      releaseAlert: claiming
          ? (key, id) async => ledger.release(key, id)
          : null,
      onPlanned: () => planned++,
    );
  }

  /// Whether this version claims alerts; an older one did not.
  bool claiming = true;
  final ledger = _FakeLedger();

  /// The signed-in accounts as the app reports them: each with its user,
  /// whether its reminders are on, and the sound setting.
  List<CalendarReminderAccount>? get accounts {
    final accounts = signedIn;
    if (accounts == null) return null;
    return [
      for (final (:scope, :userId) in accounts)
        (
          scope: scope,
          userId: userId,
          enabled: !off.contains(scope),
          playSound: playSound,
        ),
    ];
  }

  /// How often a sync found a reminder to come.
  int planned = 0;

  Future<void> sync() => withClock(Clock(() => now), scheduler.sync);

  final notifications = _FakeNotifications();
  late CalendarReminderScheduler scheduler;
  DateTime now = _now;
  void Function()? onFetch;

  /// Runs right after each claim, before the reminder is handed over.
  void Function()? onClaim;

  /// The device's System Notifications switch.
  bool enabled = true;

  /// The accounts whose reminders are off (their own notifications or
  /// Calendar Reminders switch).
  final off = <String>{};
  bool playSound = true;
  List<({String scope, String userId})>? signedIn = [
    (scope: _scope, userId: _me),
  ];
  bool? access = true;
  List<CalendarAgendaItem> agenda = const [];

  /// The other account's agenda.
  List<CalendarAgendaItem> otherAgenda = const [];
  Object? fetchError;
  int fetches = 0;
  final fetchedScopes = <String>[];
  (DateTime, DateTime)? lastRange;
}

void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
  });

  group('CalendarReminderScheduler', () {
    test('each start\'s reminder is claimed under its own id, and one a push '
        'already alerted gets no reminder', () async {
      final h = _Harness()
        ..agenda = [
          _event('due', startInMinutes: 5),
          _event('pushed', startInMinutes: 8),
          _event('later', startInMinutes: 120),
          _event('gone', startInMinutes: 180),
        ];
      h.ledger
        ..push(_key('pushed', 8), _now)
        ..push(_key('gone', 180), _now);
      await h.sync();

      check(h.notifications.delivered).deepEquals(['due|']);
      check(h.notifications.keysIn(_scope)).deepEquals({'later|'});
      check(h.ledger.idOf(_key('later', 120)))
          .equals(h.notifications.scheduled.single.id);
      // Posted, so it alerted: a push for it now is only listed.
      check(h.ledger.push(_key('due', 5), h.now)).isFalse();

      // Renamed, a reminder is replaced under its new id; the pushed ones
      // are asked about again and stay without a reminder.
      h.agenda = [
        _event('due', startInMinutes: 5),
        _event('pushed', startInMinutes: 8),
        _event('later', startInMinutes: 120, title: 'Moved desks'),
        _event('gone', startInMinutes: 180),
      ];
      await h.sync();
      check(h.ledger.idOf(_key('later', 120)))
          .equals(h.notifications.scheduled.single.id);
      check(h.notifications.delivered).deepEquals(['due|']);
      check(h.notifications.keysIn(_scope)).deepEquals({'later|'});
    });

    test('a push before a reminder alerts alerts in its place, and the '
        'reminder is taken back, also one kept from before alerts were '
        'claimed', () async {
      final h = _Harness()
        ..claiming = false
        ..agenda = [
          _event('kept', startInMinutes: 120),
          _event('early', startInMinutes: 180),
        ];
      h.restart();
      await h.sync();
      check(h.notifications.keysIn(_scope)).deepEquals({'kept|', 'early|'});

      h
        ..claiming = true
        ..restart();
      await h.sync();
      final early = h.notifications.scheduled.firstWhere(
        (r) => r.key == 'early|',
      );
      check(h.ledger.idOf(_key('early', 180))).equals(early.id);

      // Its push comes before its reminder alerts: the push alerts.
      check(h.ledger.push(_key('early', 180), h.now)).isTrue();
      await h.sync();
      check(h.notifications.keysIn(_scope)).deepEquals({'kept|'});

      // Exactly one alert for that start: the push's.
      h.now = _now.add(const Duration(hours: 3));
      h.notifications.fireDue(h.now);
      check(h.notifications.delivered).deepEquals(['kept|']);
    });

    test('one kept from before alerts were claimed alerts alone, too, when its '
        'push comes after it and before the next sync', () async {
      final h = _Harness()
        ..claiming = false
        ..agenda = [_event('kept', startInMinutes: 120)];
      h.restart();
      await h.sync();
      h
        ..claiming = true
        ..restart();
      await h.sync();
      h.now = _now.add(const Duration(minutes: 110));
      h.notifications.fireDue(h.now);
      check(h.ledger.push(_key('kept', 120), h.now)).isFalse();
    });

    test('a push that comes while its reminder is being handed over alerts '
        'alone: the reminder is taken back once scheduled', () async {
      final h = _Harness()..agenda = [_event('a')];
      final hold = Completer<void>();
      h.notifications.holdSchedule = hold;

      final syncing = h.sync();
      await h.notifications.enteredSchedule.future;
      // Claimed, not yet with the OS: the push takes the claim over and
      // alerts, and has no reminder to take back yet.
      check(h.ledger.push(_key('a', 60), h.now)).isTrue();
      hold.complete();
      await syncing;

      check(h.notifications.scheduled).isEmpty();
      await h.sync();
      check(h.notifications.scheduled).isEmpty();
      h.notifications.fireDue(_now.add(const Duration(hours: 1)));
      check(h.notifications.delivered).isEmpty();

      // One due in a few seconds is posted at once, so it alerts now: a push
      // meanwhile finds it alerted and stays quiet.
      final soon = _Harness()
        ..now = _now.add(const Duration(minutes: 50, seconds: -3))
        ..agenda = [_event('b')];
      final posting = Completer<void>();
      soon.notifications.holdSchedule = posting;
      final posted = soon.sync();
      await soon.notifications.enteredSchedule.future;
      check(soon.ledger.push(_key('b', 60), soon.now)).isFalse();
      posting.complete();
      await posted;
      await soon.sync();
      check(soon.notifications.delivered).deepEquals(['b|']);
    });

    /// The app stopped as it was handing the reminder of `later` over, which
    /// the system took, or never got.
    Future<_Harness> stoppedHandingOver({required bool taken}) async {
      final h = _Harness()..agenda = [_event('later', startInMinutes: 120)];
      // The stopped app never hears back.
      h.notifications.holdSchedule = Completer<void>();
      unawaited(h.sync());
      await h.notifications.enteredSchedule.future;
      h.notifications.holdSchedule = null;
      if (taken) {
        h.notifications.takeAsScheduled(
          _event('later', startInMinutes: 120),
          id: h.ledger.idOf(_key('later', 120))!,
        );
      }
      return h..restart();
    }

    test('stopped before the system had its reminder: the push at the alert '
        'time alerts, and an app opened after it reminds until the event '
        'starts', () async {
      final pushed = await stoppedHandingOver(taken: false);
      final alertTime = _now.add(const Duration(minutes: 110));
      check(pushed.ledger.push(_key('later', 120), alertTime)).isTrue();
      pushed.now = alertTime.add(const Duration(minutes: 1));
      await pushed.sync();
      check(pushed.notifications.delivered).isEmpty();

      final reopened = await stoppedHandingOver(taken: false);
      reopened.now = alertTime.add(const Duration(minutes: 2));
      await reopened.sync();
      await reopened.sync();
      check(reopened.notifications.delivered).deepEquals(['later|']);
      check(reopened.ledger.push(_key('later', 120), reopened.now)).isFalse();

      final late = await stoppedHandingOver(taken: false);
      late.now = _now.add(const Duration(minutes: 121));
      await late.sync();
      check(late.notifications.delivered).isEmpty();
    });

    test('stopped once the system had it: the next sync finds it there, and '
        'it alerts once', () async {
      final h = await stoppedHandingOver(taken: true);
      await h.sync();
      check(h.notifications.scheduled).length.equals(1);

      h.now = _now.add(const Duration(minutes: 110));
      h.notifications.fireDue(h.now);
      check(h.ledger.push(_key('later', 120), h.now)).isFalse();
      h.now = h.now.add(const Duration(minutes: 1));
      await h.sync();
      check(h.notifications.delivered).deepEquals(['later|']);
    });

    test('without a ledger, one the next sync finds with the system is not '
        'posted again once it alerted', () async {
      final h = await stoppedHandingOver(taken: true);
      h
        ..claiming = false
        ..restart();
      await h.sync();
      h.now = _now.add(const Duration(minutes: 111));
      h.notifications.fireDue(h.now);
      await h.sync();
      check(h.notifications.delivered).deepEquals(['later|']);
    });

    test('a push in the last seconds before its reminder leaves it the '
        'alert', () async {
      final h = _Harness()..agenda = [_event('a')];
      await h.sync();
      final fireAt = _now.add(const Duration(minutes: 50));

      h.now = fireAt.subtract(const Duration(seconds: 2));
      check(h.ledger.push(_key('a', 60), h.now)).isFalse();
      await h.sync();
      check(h.notifications.keysIn(_scope)).deepEquals({'a|'});
      h.notifications.fireDue(fireAt);
      check(h.notifications.delivered).deepEquals(['a|']);
    });

    test('a reminder cancelled before its time gives its claim back, however '
        'long the cleanup after it takes', () async {
      final preferences = _SlowPreferences();
      PreferencesStore.debugOverride(preferences);
      final h = _Harness()..agenda = [_event('a')];
      await h.sync();
      final fireAt = _now.add(const Duration(minutes: 50));

      h
        ..now = fireAt.subtract(const Duration(seconds: 1))
        ..enabled = false;
      preferences.onWrite = () => h.now = fireAt.add(const Duration(seconds: 1));
      await h.sync();
      check(h.notifications.scheduled).isEmpty();
      check(h.ledger.idOf(_key('a', 60))).isNull();
    });

    test('a reminder the OS refused gives its claim back, so the push for '
        'that start alerts', () async {
      final h = _Harness()
        ..agenda = [
          _event('due', startInMinutes: 5),
          _event('later', startInMinutes: 120),
        ];
      h.notifications.refuse = true;
      await h.sync();
      check(h.notifications.delivered).isEmpty();
      check(h.notifications.scheduled).isEmpty();

      check(h.ledger.push(_key('due', 5), h.now)).isTrue();
      check(
        h.ledger.push(_key('later', 120), _now.add(const Duration(hours: 2))),
      ).isTrue();
    });

    test('schedules the upcoming alerts of the agenda', () async {
      final h = _Harness()
        ..agenda = [
          _event('a', meta: {'alert_minutes': 15}),
          _event('b', startInMinutes: 120),
        ];

      await h.sync();

      check(h.notifications.keysIn(_scope)).deepEquals({'a|', 'b|'});
      check(
        h.notifications.scheduledAt['a|'],
      ).equals(_now.add(const Duration(minutes: 45)));
      check(h.lastRange).isNotNull().has((r) => r.$2.difference(r.$1), 'span')
          .equals(calendarReminderHorizon);
    });

    test('keeps a reminder that still matches', () async {
      final h = _Harness()..agenda = [_event('a')];
      await h.sync();
      final id = h.notifications.scheduled.single.id;

      await h.sync();

      check(h.notifications.scheduled.single.id).equals(id);
      check(h.notifications.cancelled).isEmpty();
      check(h.planned).equals(2);
      h.agenda = [];
      await h.sync();
      check(h.planned).equals(2);
    });

    test('posts an alert that is already due at once, and once only', () async {
      // "Remind me in 5 minutes": the default 10-minute alert has passed. The
      // other event starts while the agenda is being read.
      final h = _Harness()
        ..agenda = [
          _event('due', startInMinutes: 5),
          _event('starting', startInMinutes: 1),
        ];
      h.onFetch = () => h.now = _now.add(const Duration(minutes: 2));

      await h.sync();
      h.restart();
      await h.sync();

      check(h.notifications.delivered).deepEquals(['due|']);
      check(h.notifications.rejected).isEmpty();
      check(h.notifications.scheduled).isEmpty();
    });

    test('a reminder that fired on schedule is not posted again', () async {
      final h = _Harness()..agenda = [_event('a')];
      await h.sync();

      h.now = _now.add(const Duration(minutes: 52));
      h.notifications.fireDue(h.now);
      h.restart();
      await h.sync();

      check(h.notifications.delivered).deepEquals(['a|']);
      check(h.notifications.rejected).isEmpty();
      // Its claim is now history: the push for that start is only listed.
      check(h.ledger.push(_key('a', 60), h.now)).isFalse();
    });

    test('only reminders still waiting to fire count toward the '
        'limit', () async {
      // Day-ahead alerts that have gone off, and more upcoming alerts than
      // the limit.
      final h = _Harness()
        ..agenda = [
          for (var i = 0; i < calendarReminderLimit; i++) ...[
            _event(
              'fired$i',
              startInMinutes: 60 + i,
              meta: {'alert_minutes': 24 * 60},
            ),
            _event('later$i', startInMinutes: 600 + i),
          ],
        ];
      await h.sync();

      check(h.notifications.delivered).length.equals(calendarReminderLimit);
      check(h.notifications.scheduled).length.equals(calendarReminderLimit);

      h.agenda = [...h.agenda, _event('new', startInMinutes: 30)];
      await h.sync();

      check(h.notifications.keysIn(_scope)).contains('new|');
      check(h.notifications.scheduled).length.equals(calendarReminderLimit);
      check(h.notifications.delivered).length.equals(calendarReminderLimit);
    });

    test('replaces a reminder whose event moved or was renamed', () async {
      final h = _Harness()..agenda = [_event('a')];
      await h.sync();
      final id = h.notifications.scheduled.single.id;

      h.agenda = [_event('a', startInMinutes: 90, title: 'Moved')];
      await h.sync();

      check(h.notifications.cancelled).deepEquals([id]);
      check(h.notifications.scheduled.single.id).not((it) => it.equals(id));
      check(
        h.notifications.scheduledAt['a|'],
      ).equals(_now.add(const Duration(minutes: 80)));
      // The old start's claim is given back; the new one is the new id's.
      check(h.ledger.idOf(_key('a', 60))).isNull();
      check(
        h.ledger.idOf(_key('a', 90)),
      ).equals(h.notifications.scheduled.single.id);

      // Another alert time for the same start: claimed again, under the
      // replacement's id.
      h.agenda = [
        _event(
          'a',
          startInMinutes: 90,
          title: 'Moved',
          meta: {'alert_minutes': 5},
        ),
      ];
      await h.sync();
      check(
        h.ledger.idOf(_key('a', 90)),
      ).equals(h.notifications.scheduled.single.id);
    });

    test('moves reminders onto exact alarms once they are allowed, and '
        'follows the sound setting', () async {
      final h = _Harness()..agenda = [_event('a')];
      await h.sync();
      final id = h.notifications.scheduled.single.id;
      check(h.notifications.exactByKey['a|']).equals(false);

      h.notifications.exactAllowed = true;
      await h.sync();

      check(h.notifications.cancelled).deepEquals([id]);
      check(h.notifications.exactByKey['a|']).equals(true);
      check(h.notifications.keysIn(_scope)).deepEquals({'a|'});

      h.playSound = false;
      await h.sync();

      check(h.notifications.cancelled).length.equals(2);
      check(h.notifications.soundByKey['a|']).equals(false);
      check(h.notifications.keysIn(_scope)).deepEquals({'a|'});
    });

    test('drops reminders of deleted events and of alerts turned off', () async {
      final h = _Harness()..agenda = [_event('a'), _event('b')];
      await h.sync();

      h.agenda = [
        _event('b', meta: {'alert_minutes': -1}),
      ];
      await h.sync();

      check(h.notifications.keysIn(_scope)).isEmpty();
      check(h.ledger.idOf(_key('a', 60))).isNull();
      check(h.ledger.idOf(_key('b', 60))).isNull();
    });

    test('schedules the reminders of every signed-in account, each for the '
        'events its own user organizes', () async {
      final h = _Harness()
        ..signedIn = [
          (scope: _scope, userId: _me),
          (scope: _otherScope, userId: _them),
        ]
        ..agenda = [_event('a'), _event('in-mine', userId: _them)]
        ..otherAgenda = [_event('b', userId: _them), _event('in-theirs')];

      await h.sync();

      check(h.fetchedScopes).deepEquals([_scope, _otherScope]);
      check(h.notifications.keysIn(_scope)).deepEquals({'a|'});
      check(h.notifications.keysIn(_otherScope)).deepEquals({'b|'});
    });

    test('unschedules the reminders of an account no longer signed in',
        () async {
      final h = _Harness()
        ..signedIn = [
          (scope: _scope, userId: _me),
          (scope: _otherScope, userId: _them),
        ]
        ..agenda = [_event('a')]
        ..otherAgenda = [_event('b', userId: _them)];
      await h.sync();

      h.signedIn = [(scope: _scope, userId: _me)];
      await h.sync();

      check(h.notifications.keysIn(_otherScope)).isEmpty();
      check(h.notifications.keysIn(_scope)).deepEquals({'a|'});
      check(h.ledger.idOf(_key('b', 60, _otherScope))).isNull();
    });

    test('shares the limit with other accounts\' reminders, soonest first, '
        'counting those about to fire', () async {
      // Alerts at 12:01, and after 13:00.
      const soon = 17;
      final first = [
        for (var i = 0; i < soon; i++) _event('soon$i', startInMinutes: 11),
        for (var i = soon; i < calendarReminderLimit; i++)
          _event('late$i', startInMinutes: 70 + i),
      ];
      final h = _Harness()..agenda = first;
      await h.sync();

      // Another account, signed in, whose alerts at 12:30 take the places of
      // the later ones.
      h
        ..now = _now.add(const Duration(seconds: 30))
        ..signedIn = [
          (scope: _scope, userId: _me),
          (scope: _otherScope, userId: _me),
        ]
        ..otherAgenda = [
          for (var i = 0; i < calendarReminderLimit; i++)
            _event('other$i', startInMinutes: 40),
        ];
      await h.sync();

      check(h.notifications.scheduled).length.equals(calendarReminderLimit);
      check(h.notifications.keysIn(_scope))
          .deepEquals({for (var i = 0; i < soon; i++) 'soon$i|'});
      // Those cut give their claims back.
      for (var i = soon; i < calendarReminderLimit; i++) {
        check(h.ledger.idOf(_key('late$i', 70 + i))).isNull();
      }

      // Later, the first account's 12:01 alerts are about to fire and still
      // pending.
      h.now = _now.add(const Duration(seconds: 56));
      await h.sync();

      check(h.notifications.scheduled).length.equals(calendarReminderLimit);
    });

    test('places a later account frees, or fills with later reminders, go to '
        'an earlier one\'s reminders in the same sync', () async {
      // The first account listed has later alerts; the second's earlier ones
      // fill the limit, until they move after the first's, then are deleted.
      final h = _Harness()
        ..signedIn = [
          (scope: _scope, userId: _me),
          (scope: _otherScope, userId: _them),
        ]
        ..otherAgenda = [
          for (var i = 0; i < calendarReminderLimit; i++)
            _event('theirs$i', startInMinutes: 30, userId: _them),
        ];
      await h.sync();
      check(h.notifications.keysIn(_otherScope))
          .length.equals(calendarReminderLimit);

      // Moved, the second's still fill the limit, now behind the first's.
      h
        ..agenda = [
          for (var i = 0; i < 3; i++) _event('mine$i', startInMinutes: 120),
        ]
        ..otherAgenda = [
          for (var i = 0; i < calendarReminderLimit; i++)
            _event('theirs$i', startInMinutes: 300 + i, userId: _them),
        ];
      await h.sync();

      check(h.notifications.keysIn(_scope)).length.equals(3);
      check(h.notifications.scheduled).length.equals(calendarReminderLimit);

      h.otherAgenda = const [];
      await h.sync();

      check(h.notifications.keysIn(_otherScope)).isEmpty();
      check(h.notifications.keysIn(_scope)).length.equals(3);
    });

    test('turned off, it unschedules every reminder', () async {
      final h = _Harness()..agenda = [_event('a')];
      await h.sync();

      h.enabled = false;
      await h.sync();

      check(h.notifications.scheduled).isEmpty();
      check(h.fetches).equals(1);
      // Its claim is given back: nothing of the device alerted that start.
      check(h.ledger.idOf(_key('a', 60))).isNull();

      h.enabled = true;
      await h.sync();
      check(h.notifications.keysIn(_scope)).deepEquals({'a|'});

      // Taken back only after its time, it may have alerted meanwhile: its
      // claim stays, so the push for that start is only listed.
      h
        ..now = _now.add(const Duration(minutes: 51))
        ..enabled = false;
      await h.sync();
      check(h.notifications.scheduled).isEmpty();
      check(h.ledger.idOf(_key('a', 60))).isNotNull();
      check(h.ledger.push(_key('a', 60), h.now)).isFalse();
    });

    test('an account with notifications off unschedules only its own '
        'reminders', () async {
      final h = _Harness()
        ..signedIn = [
          (scope: _scope, userId: _me),
          (scope: _otherScope, userId: _them),
        ]
        ..agenda = [_event('a')]
        ..otherAgenda = [_event('b', userId: _them)];
      await h.sync();

      h.off.add(_otherScope);
      await h.sync();

      check(h.notifications.keysIn(_scope)).deepEquals({'a|'});
      check(h.notifications.keysIn(_otherScope)).isEmpty();
      check(h.ledger.idOf(_key('a', 60))).isNotNull();
      check(h.ledger.idOf(_key('b', 60, _otherScope))).isNull();
      check(h.fetchedScopes).deepEquals([_scope, _otherScope, _scope]);
    });

    test('reminders turned off while the agenda is read are not handed '
        'over', () async {
      final h = _Harness()
        ..agenda = [_event('due', startInMinutes: 5), _event('later')];
      h.onFetch = () => h.enabled = false;

      await h.sync();

      check(h.notifications.delivered).isEmpty();
      check(h.notifications.scheduled).isEmpty();

      // Turned off between a reminder's claim and its handover: the claim is
      // given back.
      h
        ..onFetch = null
        ..enabled = true
        ..onClaim = () => h.enabled = false;
      await h.sync();
      check(h.notifications.delivered).isEmpty();
      check(h.notifications.scheduled).isEmpty();
      check(h.ledger.claims).isNotEmpty();
      check(h.ledger.idOf(_key('due', 5))).isNull();
      check(h.ledger.idOf(_key('later', 60))).isNull();
    });

    test('keeps the reminders while calendar access is unknown, and drops '
        'them once it is off', () async {
      final h = _Harness()..agenda = [_event('a')];
      await h.sync();

      h.access = null;
      await h.sync();

      check(h.notifications.keysIn(_scope)).deepEquals({'a|'});
      check(h.fetches).equals(1);

      h.access = false;
      await h.sync();

      check(h.notifications.keysIn(_scope)).isEmpty();
      check(h.ledger.idOf(_key('a', 60))).isNull();
    });

    test('a failed read keeps what is scheduled, and the other accounts still '
        'sync; a refused one takes them back', () async {
      final h = _Harness()
        ..signedIn = [
          (scope: _scope, userId: _me),
          (scope: _otherScope, userId: _them),
        ]
        ..agenda = [_event('a')];
      await h.sync();

      Object? onFirst;
      h
        ..otherAgenda = [_event('b', userId: _them)]
        ..onFetch = () =>
            h.fetchError = h.fetchedScopes.last == _scope ? onFirst : null;
      // Offline, or the server failing, says nothing about access.
      for (final error in [StateError('offline'), _refusal(503)]) {
        onFirst = error;
        await h.sync();

        check(h.notifications.keysIn(_scope)).deepEquals({'a|'});
        check(h.notifications.keysIn(_otherScope)).deepEquals({'b|'});
      }

      // Signed out on the server, the calendar taken away, or no session the
      // app can use (its token expired): what it allowed goes, though the
      // account is not the one in use.
      for (final error in [
        _refusal(401),
        _refusal(403),
        const CalendarSessionUnusable(),
      ]) {
        h.agenda = [_event('a')];
        onFirst = null;
        await h.sync();
        onFirst = error;
        await h.sync();

        check(h.notifications.keysIn(_scope)).isEmpty();
        check(h.notifications.keysIn(_otherScope)).deepEquals({'b|'});
      }
    });

    test('does nothing while the signed-in accounts are not known', () async {
      final h = _Harness()
        ..signedIn = null
        ..agenda = [_event('a')];

      await h.sync();

      check(h.fetches).equals(0);
      check(h.notifications.scheduled).isEmpty();
    });

    test('an agenda read for an account signed out meanwhile is dropped',
        () async {
      final h = _Harness()..agenda = [_event('a')];
      h.onFetch = () => h.signedIn = [];

      await h.sync();

      check(h.notifications.scheduled).isEmpty();
    });

    test('a sign-out during a sync leaves none of that account\'s reminders '
        'behind', () async {
      final h = _Harness()
        ..agenda = [_event('due', startInMinutes: 5), _event('later')];
      final hold = Completer<void>();
      h.notifications.holdSchedule = hold;

      final syncing = h.sync();
      await h.notifications.enteredSchedule.future;
      h.signedIn = [];
      await h.scheduler.signedOut(_scope);
      hold.complete();
      await syncing;

      check(h.notifications.keysIn(_scope)).isEmpty();
      check(h.notifications.onScreen).isEmpty();

      // Signed out once its reminders were scheduled: their claims go too.
      h.signedIn = [(scope: _scope, userId: _me)];
      await h.sync();
      check(h.ledger.idOf(_key('later', 60))).isNotNull();
      await withClock(Clock(() => h.now), () => h.scheduler.signedOut(_scope));
      check(h.notifications.keysIn(_scope)).isEmpty();
      check(h.ledger.idOf(_key('later', 60))).isNull();
    });

    test('a sign-out leaves none behind though nothing can be written '
        'meanwhile', () async {
      for (final minutes in [5, 60]) {
        final h = _Harness()
          ..agenda = [
            _event('first', startInMinutes: minutes),
            _event('second', startInMinutes: 90),
          ];
        // Handed over by a sync before, and once more as the sign-out runs.
        await h.sync();
        h.agenda = [
          ...h.agenda,
          _event('third', startInMinutes: minutes, title: 'Tide'),
        ];
        final hold = Completer<void>();
        final held = Completer<void>();
        h.notifications
          ..holdSchedule = hold
          ..held = held;
        final syncing = h.sync();
        await held.future;
        final signingOut = PreferencesStore.blockWritesForAppDataClear();
        try {
          h.signedIn = [];
          await h.scheduler.signedOut(null).then((_) {}, onError: (_) {});
          hold.complete();
          await syncing.then((_) {}, onError: (_) {});
        } finally {
          await signingOut;
          PreferencesStore.resumeWritesAfterAppDataClear();
        }
        check(because: '$minutes', h.notifications.scheduled).isEmpty();
        check(because: '$minutes', h.notifications.onScreen).isEmpty();
      }
    });

    test('a reminder the system refused as its account signed out can alert '
        'once it is signed in again', () async {
      final h = _Harness()..agenda = [_event('due', startInMinutes: 5)];
      final hold = Completer<void>();
      h.notifications
        ..refuse = true
        ..holdSchedule = hold;
      final syncing = h.sync();
      await h.notifications.enteredSchedule.future;
      h.signedIn = [];
      await h.scheduler.signedOut(_scope);
      hold.complete();
      await syncing;

      h.notifications.refuse = false;
      h.signedIn = [(scope: _scope, userId: _me)];
      await h.sync();
      check(h.notifications.delivered).deepEquals(['due|']);
    });

    test('a reminder that alerted before the system\'s word came, with a push '
        'in between, leaves the push alone on screen', () async {
      final h = _Harness()..agenda = [_event('later')];
      var claims = 0;
      h.onClaim = () => claims++;
      final hold = Completer<void>();
      h.notifications.holdScheduled = hold;
      final syncing = h.sync();
      await h.notifications.enteredScheduled.future;
      check(claims).equals(1);
      final due = h.notifications.scheduled.single.fireAt!;
      h.notifications.fireDue(due);
      check(h.ledger.push(_key('later', 60), due)).isTrue();
      hold.complete();
      await syncing;
      check(h.notifications.onScreen).isEmpty();
    });

    test('another account signing in during a sync keeps this one\'s '
        'reminders coming', () async {
      final h = _Harness()..agenda = [_event('a'), _event('b')];
      final hold = Completer<void>();
      h.notifications.holdSchedule = hold;

      final syncing = h.sync();
      await h.notifications.enteredSchedule.future;
      h.signedIn = [...h.signedIn!, (scope: _otherScope, userId: _them)];
      hold.complete();
      await syncing;

      check(h.notifications.keysIn(_scope)).deepEquals({'a|', 'b|'});
    });

    test('calls during a sync fold into one more run', () async {
      final h = _Harness()..agenda = [_event('a')];
      final hold = Completer<void>();
      h.notifications.holdSchedule = hold;

      final first = h.sync();
      await h.notifications.enteredSchedule.future;
      final second = h.sync();
      final third = h.sync();
      hold.complete();
      await Future.wait([first, second, third]);

      check(h.fetches).equals(2);
      check(h.notifications.keysIn(_scope)).deepEquals({'a|'});
    });
  });

  test('every signed-in account gets reminders, with its own switch and '
      'sound', () {
    final server = OpenWebUiServer(
      id: 'server-1',
      name: 'Garden',
      endpoints: [OpenWebUiEndpoint(id: 'e1', url: 'https://garden.invalid')],
    );
    OpenWebUiAccountEntry entry(String id, {String? userId, bool? session}) =>
        OpenWebUiAccountEntry(
          account: OpenWebUiAccount(
            id: id,
            serverId: server.id,
            userId: userId,
          ),
          server: server,
          summary: const OpenWebUiAccountSummary(),
          isActive: id == 'active',
          hasSession: session ?? true,
        );

    final accounts = calendarReminderAccounts(
      [
        entry('active'),
        entry('other', userId: 'user-other'),
        entry('signed-out', userId: 'user-out', session: false),
        entry('never-used'),
      ],
      activeId: 'active',
      activeUserId: 'user-active',
      enabled: (scope) => scope != 'owui:other',
      playSound: (accountId) => accountId == 'active',
    );

    check(accounts).deepEquals([
      (
        scope: 'owui:active',
        userId: 'user-active',
        enabled: true,
        playSound: true,
      ),
      (
        scope: 'owui:other',
        userId: 'user-other',
        enabled: false,
        playSound: false,
      ),
    ]);
  });

  group('ScheduledCalendarReminder', () {
    test('round-trips through its payload', () {
      final payload = ScheduledCalendarReminder.encode(
        key: 'a|a_1',
        scope: _scope,
        eventId: 'a',
        startAtNs: _nowNs,
        fireAt: _now,
        fingerprint: 'f',
      );

      final decoded = ScheduledCalendarReminder.tryDecode(7, payload);

      check(decoded).isNotNull()
        ..has((r) => r.id, 'id').equals(7)
        ..has((r) => r.key, 'key').equals('a|a_1')
        ..has((r) => r.scope, 'scope').equals(_scope)
        ..has((r) => r.eventId, 'eventId').equals('a')
        ..has((r) => r.startAtNs, 'startAtNs').equals(_nowNs)
        ..has((r) => r.dedupKey, 'dedupKey').equals('calendar:a:$_nowNs')
        ..has((r) => r.fireAt, 'fireAt').equals(_now)
        ..has((r) => r.fingerprint, 'fingerprint').equals('f');
      // A tap opens that occurrence, in its account.
      check(decoded!.tap).isNotNull()
        ..has((t) => t.kind, 'kind').equals(NotificationKind.calendarAlert)
        ..has((t) => t.sourceId, 'sourceId').equals('calendar:a:$_nowNs')
        ..has((t) => t.scope, 'scope').equals(_scope);
      check(calendarAlertOf('calendar:a:$_nowNs'))
          .equals((eventId: 'a', startAtNs: _nowNs));
      // One from before it named its occurrence opens the app only.
      check(
        ScheduledCalendarReminder.tryDecode(
          7,
          '{"calendarReminder":"a|","scope":"$_scope"}',
        )!.tap,
      ).isNull();
    });

    test('ignores message notifications and garbage', () {
      check(
        ScheduledCalendarReminder.tryDecode(
          1,
          '{"v":2,"kind":"chat_completion","sourceId":"c","scope":"$_scope"}',
        ),
      ).isNull();
      check(ScheduledCalendarReminder.tryDecode(1, 'not json')).isNull();
      check(
        ScheduledCalendarReminder.tryDecode(
          1,
          '{"calendarReminder":"a|","scope":"nope"}',
        ),
      ).isNull();
    });
  });
}

DioException _refusal(int status) {
  final request = RequestOptions(path: '/api/v1/calendars/events');
  return DioException(
    requestOptions: request,
    response: Response(requestOptions: request, statusCode: status),
  );
}
