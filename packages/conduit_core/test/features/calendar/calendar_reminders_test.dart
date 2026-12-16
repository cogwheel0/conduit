import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/calendar/calendar_reminders.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:test/test.dart';

const _me = 'user-me';
const _minuteNs = 60 * 1000 * 1000 * 1000;

final _now = DateTime.utc(2026, 11, 13, 12);
final _nowNs = _now.microsecondsSinceEpoch * 1000;

CalendarEventModel _event(
  String id, {
  required int startInMinutes,
  String userId = _me,
  Map<String, dynamic>? meta,
  bool cancelled = false,
  String? instanceId,
  bool allDay = false,
}) => CalendarEventModel(
  id: id,
  calendarId: 'cal',
  userId: userId,
  title: 'Event $id',
  startAtNs: _nowNs + startInMinutes * _minuteNs,
  meta: meta,
  isCancelled: cancelled,
  instanceId: instanceId,
  allDay: allDay,
  location: 'Room 1',
);

List<CalendarReminder> _plan(List<CalendarAgendaItem> items) =>
    planCalendarReminders(items: items, userId: _me, now: _now);

void main() {
  group('calendarAlertMinutes', () {
    test('reads alert_minutes from meta', () {
      check(
        calendarAlertMinutes(
          _event('a', startInMinutes: 60, meta: {'alert_minutes': 30}),
        ),
      ).equals(30);
    });

    test('falls back to the server default when missing or not a number', () {
      check(
        calendarAlertMinutes(_event('a', startInMinutes: 60)),
      ).equals(calendarDefaultAlertMinutes);
      check(
        calendarAlertMinutes(
          _event('a', startInMinutes: 60, meta: {'alert_minutes': '15'}),
        ),
      ).equals(calendarDefaultAlertMinutes);
    });

    test('a negative value means no alert', () {
      check(
        calendarAlertMinutes(
          _event('a', startInMinutes: 60, meta: {'alert_minutes': -1}),
        ),
      ).isNull();
    });

    test('zero alerts at the start and fractions round down', () {
      check(
        calendarAlertMinutes(
          _event('a', startInMinutes: 60, meta: {'alert_minutes': 0}),
        ),
      ).equals(0);
      check(
        calendarAlertMinutes(
          _event('a', startInMinutes: 60, meta: {'alert_minutes': 7.9}),
        ),
      ).equals(7);
    });
  });

  group('planCalendarReminders', () {
    test('alerts alert_minutes before the start', () {
      final plan = _plan([
        _event('a', startInMinutes: 60, meta: {'alert_minutes': 15}),
      ]);

      check(plan).length.equals(1);
      check(plan.single.fireAt).equals(_now.add(const Duration(minutes: 45)));
      check(plan.single.eventId).equals('a');
      check(plan.single.title).equals('Event a');
      check(plan.single.location).equals('Room 1');
    });

    test('uses the default lead time when the event has none', () {
      final plan = _plan([_event('a', startInMinutes: 60)]);

      check(
        plan.single.fireAt,
      ).equals(_now.add(const Duration(minutes: 60 - calendarDefaultAlertMinutes)));
      // Known by the key Open WebUI alerts the start by.
      check(
        plan.single.dedupKey,
      ).equals('calendar:a:${_nowNs + 60 * _minuteNs}');
    });

    test('an alert time that already passed is due now', () {
      final plan = _plan([
        _event('a', startInMinutes: 5, meta: {'alert_minutes': 30}),
      ]);

      check(
        plan.single.fireAt,
      ).equals(_now.subtract(const Duration(minutes: 25)));
    });

    test('skips events that started, were cancelled or have no alert', () {
      final plan = _plan([
        _event('started', startInMinutes: -1),
        _event('cancelled', startInMinutes: 60, cancelled: true),
        _event('silent', startInMinutes: 60, meta: {'alert_minutes': -1}),
      ]);

      check(plan).isEmpty();
    });

    test('an event starting right now is still alerted', () {
      final plan = _plan([
        _event('a', startInMinutes: 0, meta: {'alert_minutes': 0}),
      ]);

      check(plan.single.fireAt).equals(_now);
    });

    test('only the account\'s own events, as the server alerts the organizer', () {
      final plan = _plan([
        _event('mine', startInMinutes: 60),
        _event('invited', startInMinutes: 60, userId: 'someone-else'),
      ]);

      check(plan.map((r) => r.eventId)).deepEquals(['mine']);
    });

    test('scheduled-task entries are not events and get no reminder', () {
      final plan = _plan([
        ScheduledTaskCalendarEntry(
          id: 'task',
          title: 'Task',
          startAtNs: _nowNs + 60 * _minuteNs,
        ),
      ]);

      check(plan).isEmpty();
    });

    test('each occurrence of a recurring event gets its own reminder', () {
      final plan = _plan([
        _event('series', startInMinutes: 60, instanceId: 'series_1'),
        _event('series', startInMinutes: 60 * 25, instanceId: 'series_2'),
      ]);

      check(plan.map((r) => r.key)).deepEquals([
        'series|series_1',
        'series|series_2',
      ]);
    });

    test('a duplicate agenda entry is planned once', () {
      final plan = _plan([
        _event('a', startInMinutes: 60),
        _event('a', startInMinutes: 60),
      ]);

      check(plan).length.equals(1);
    });

    test('plans the reminders soonest first', () {
      final plan = _plan([
        _event('late', startInMinutes: 300),
        _event('soon', startInMinutes: 30),
        _event('middle', startInMinutes: 120),
      ]);

      check(plan.map((r) => r.eventId)).deepEquals(['soon', 'middle', 'late']);
    });

    test('carries all-day events through', () {
      final plan = _plan([_event('a', startInMinutes: 600, allDay: true)]);

      check(plan.single.allDay).isTrue();
    });
  });

  group('one alert per event start', () {
    test('a reminder and a push for one start share a notification id, as '
        'the native receivers compute it', () {
      // From the repo root or this package; stops at the filesystem root.
      var directory = Directory.current;
      while (!File(
        '${directory.path}/push/test-vectors/calendar_notification_ids.json',
      ).existsSync()) {
        if (directory.parent.path == directory.path) {
          fail('push/test-vectors/calendar_notification_ids.json not found');
        }
        directory = directory.parent;
      }
      final cases =
          (jsonDecode(
                    File(
                      '${directory.path}/push/test-vectors/'
                      'calendar_notification_ids.json',
                    ).readAsStringSync(),
                  )
                  as Map<String, dynamic>)['cases']
              as List<dynamic>;
      for (final raw in cases) {
        final c = raw as Map<String, dynamic>;
        check(
          because: '${c['scope']}',
          calendarAlertNotificationId('${c['scope']}|${c['dedupKey']}'),
        ).equals(c['id'] as int);
      }
    });

    test('a pushed alert shows unless this device\'s own reminder for it '
        'has gone off', () {
      final handedOver = {
        'calendar:fired:1': _now.subtract(const Duration(minutes: 1)),
        'calendar:pending:2': _now.add(const Duration(minutes: 1)),
      };
      CalendarPushAlert arrival(String key) =>
          calendarPushAlert(key, handedOver: handedOver, now: _now);

      check(arrival('calendar:fired:1')).equals(CalendarPushAlert.quiet);
      // The push is first: shown, and the reminder waiting for it taken back.
      check(
        arrival('calendar:pending:2'),
      ).equals(CalendarPushAlert.showAndCancelReminder);
      check(arrival('calendar:other:3')).equals(CalendarPushAlert.show);
    });

    test('an alert key reads back to its event and start; anything else, '
        'malformed included, to null', () {
      check(calendarAlertOf(calendarAlertDedupKey('a:b', 5)))
          .equals((eventId: 'a:b', startAtNs: 5));
      for (final key in [
        'calendar:',
        'calendar:event-1',
        'calendar::5',
        'calendar:event-1:',
        'calendar:event-1:soon',
        'cron:event-1:5',
        '',
      ]) {
        check(because: key, calendarAlertOf(key)).isNull();
      }
    });
  });
}
