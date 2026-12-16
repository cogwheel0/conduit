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

  /// The dedup keys of the reminders on screen, by account.
  final alertsOnScreen = <({String scope, String dedupKey})>{};

  /// Reminders handed to the plugin with a time that had passed.
  final rejected = <String>[];
  int _nextId = 100;
  /// Holds the next schedule or post call until completed.
  Completer<void>? holdSchedule;
  final enteredSchedule = Completer<void>();
  bool exactAllowed = false;
  final exactByKey = <String, bool>{};
  final soundByKey = <String, bool>{};

  @override
  Future<bool> canScheduleExactReminders() async => exactAllowed;

  @override
  Future<List<ScheduledCalendarReminder>> scheduledCalendarReminders() async =>
      List.of(scheduled);

  @override
  Future<bool> scheduleCalendarReminder(
    CalendarReminder reminder, {
    required String scope,
    required String title,
    required String body,
    required bool playSound,
    required bool exact,
  }) async {
    if (!enteredSchedule.isCompleted) enteredSchedule.complete();
    await holdSchedule?.future;
    if (!reminder.fireAt.isAfter(clock.now())) {
      rejected.add(reminder.key);
      return false;
    }
    scheduled.add(
      ScheduledCalendarReminder(
        id: _nextId++,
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
    return true;
  }

  @override
  Future<bool> postCalendarReminder(
    CalendarReminder reminder, {
    required String scope,
    required String title,
    required String body,
    required bool playSound,
  }) async {
    if (!enteredSchedule.isCompleted) enteredSchedule.complete();
    await holdSchedule?.future;
    delivered.add(reminder.key);
    onScreen.add((scope: scope, key: reminder.key));
    return true;
  }

  @override
  Future<void> cancelScope(String scope) async {
    onScreen.removeWhere((posted) => posted.scope == scope);
  }

  /// What the OS does once a scheduled reminder is due at [now]: posts it and
  /// drops it from the pending list.
  void fireDue(DateTime now) {
    scheduled.removeWhere((r) {
      if (scheduledAt[r.key]!.isAfter(now)) return false;
      delivered.add(r.key);
      alertsOnScreen.add((scope: r.scope, dedupKey: r.dedupKey!));
      return true;
    });
  }

  @override
  Future<Set<String>> shownCalendarAlerts(String scope) async => {
    for (final shown in alertsOnScreen)
      if (shown.scope == scope) shown.dedupKey,
  };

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
      // As the ledger: a key is claimed once, by a push or by the app.
      claimAlert: (key, notificationId) async {
        final first = !claims.contains(key) && !pushed.contains(key);
        claims.add(key);
        return first;
      },
    );
  }

  /// Alert keys claimed in the push ledger, in order.
  final claims = <String>[];

  /// Alert keys a push already claimed.
  final pushed = <String>{};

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

  Future<void> sync() => withClock(Clock(() => now), scheduler.sync);

  Future<CalendarPushAlert> settle(String scope, String dedupKey) => withClock(
    Clock(() => now),
    () => scheduler.settlePushedAlert(scope, dedupKey),
  );

  final notifications = _FakeNotifications();
  late CalendarReminderScheduler scheduler;
  DateTime now = _now;
  void Function()? onFetch;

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
    test('each start\'s alert is claimed once, and one a push already alerted '
        'gets no reminder', () async {
      String key(String id, int minutes) =>
          '$_scope|${calendarAlertDedupKey(id, _nowNs + minutes * _minuteNs)}';
      final h = _Harness()
        ..agenda = [
          _event('due', startInMinutes: 5),
          _event('pushed', startInMinutes: 8),
          _event('later', startInMinutes: 120),
          _event('gone', startInMinutes: 180),
        ]
        ..pushed.addAll({key('pushed', 8), key('gone', 180)});
      await h.sync();

      // Posted or scheduled, and each claimed, so a push for it is quiet.
      check(h.notifications.delivered).deepEquals(['due|']);
      check(h.notifications.keysIn(_scope)).deepEquals({'later|'});
      check(h.claims.toSet()).deepEquals({
        key('due', 5),
        key('pushed', 8),
        key('later', 120),
        key('gone', 180),
      });

      // Renamed, a reminder is handed over again without a second claim; a
      // pushed one is asked about again and stays without a reminder.
      h.agenda = [
        _event('due', startInMinutes: 5),
        _event('pushed', startInMinutes: 8),
        _event('later', startInMinutes: 120, title: 'Moved desks'),
        _event('gone', startInMinutes: 180),
      ];
      await h.sync();
      int claimed(String key) => h.claims.where((k) => k == key).length;
      check(claimed(key('due', 5))).equals(1);
      check(claimed(key('later', 120))).equals(1);
      check(h.notifications.delivered).deepEquals(['due|']);
      check(h.notifications.keysIn(_scope)).deepEquals({'later|'});
    });

    test('a pushed alert takes back the reminder still waiting for it, and is '
        'quiet once the reminder went off', () async {
      final h = _Harness()
        ..agenda = [
          _event('a'),
          _event('b', startInMinutes: 90),
          _event('c', startInMinutes: 120),
        ];
      await h.sync();
      ScheduledCalendarReminder reminder(String key) =>
          h.notifications.scheduled.singleWhere((r) => r.key == key);
      final a = reminder('a|'), b = reminder('b|'), c = reminder('c|');

      // The push came first: shown, and this device's reminder taken back,
      // for good: a sync after that does not hand it over again.
      check(
        await h.settle(_scope, a.dedupKey!),
      ).equals(CalendarPushAlert.showAndCancelReminder);
      await h.sync();
      check(h.notifications.keysIn(_scope)).deepEquals({'b|', 'c|'});
      // Another account's reminder for the same key is not this one's.
      check(
        await h.settle(_otherScope, b.dedupKey!),
      ).equals(CalendarPushAlert.show);

      // Past its time but not posted yet by the OS, it has not alerted.
      h.now = _now.add(const Duration(minutes: 85));
      check(
        await h.settle(_scope, b.dedupKey!),
      ).equals(CalendarPushAlert.showAndCancelReminder);
      check(h.notifications.keysIn(_scope)).deepEquals({'c|'});

      // The reminder went off first: the push does not alert again.
      h.notifications.fireDue(_now.add(const Duration(hours: 2)));
      check(
        await h.settle(_scope, c.dedupKey!),
      ).equals(CalendarPushAlert.quiet);
      check(h.notifications.delivered).deepEquals(['c|']);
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
