import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/automations/models/automation.dart';
import 'package:conduit_core/features/calendar/calendar_access.dart';
import 'package:conduit_core/features/calendar/calendar_event_actions.dart';
import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/features/calendar/models/calendar_models.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/calendar_actions.json').readAsStringSync(),
  ) as _Row;
  Iterable<_Row> rows(String key) => (fixture[key] as List).cast<_Row>();
  final event = fixture['event'] as _Row;
  final data = CalendarAgendaData(
    access: const CalendarAccess(userId: 'self', isAdmin: false),
    range: CalendarRange.days(
      const CalendarWallTime(2031, 1, 1),
      1,
      zone: const DeviceCalendarZone(),
    ),
    calendars: [
      for (final row in rows('calendars')) CalendarModel.tryFromJson(row)!,
    ],
  );

  test('agenda routes and run history share the result destination', () {
    for (final row in rows('routes')) {
      final item = CalendarAgendaItem.fromJson({'start_at': 8, ...row})!;
      final available = row['available'] as bool;
      check(item.canOpen(tasksAvailable: available))
          .equals(row['destination'] != null);
      switch (item) {
        case CalendarEventModel():
          check(item.isStored ? 'event' : null).equals(row['destination']);
          if (item.isStored) check(item.key).equals(row['target']);
        case ScheduledTaskCalendarEntry():
          final link = item.destination(tasksAvailable: available);
          check(link?.kind.name).equals(row['destination']);
          check(link?.id).equals(row['target']);
          final run = AutomationRun.fromJson(row['meta'] as _Row);
          check(run.result?.kind.name).equals(row['run']);
          check(run.result).equals(item.result);
      }
    }
  });

  test('fresh details decide permission, or else what is known of the event, and '
      'series keep occurrence times', () {
    for (final row in rows('details')) {
      final detail = row.containsKey('status')
          ? CalendarEventDetail.failure(row['status'] as int)
          : CalendarEventDetail.values.byName(row['detail'] as String);
      final state = CalendarEventState(
        event: CalendarEventModel.tryFromJson({
          ...event,
          if (row['calendar'] != null) 'calendar_id': row['calendar'],
        })!,
        data: row['lostOwner'] == true
            ? null
            : data.copyWith(stale: row['stale'] == true),
        fresh: row['fresh'] == null
            ? null
            : CalendarEventModel.tryFromJson({
                ...event,
                ...row['fresh'] as _Row,
              }),
        detail: detail,
      );
      check(state.shouldFetch).equals(row['fetch'] != false);
      check(detail.refreshAgenda).equals(row['refresh'] == true);
      check(because: '$row', state.canEdit).equals(row['edit']);
      check(because: '$row', state.unsure).equals(row['unsure'] == true);
      check(because: '$row', state.canReply).equals(row['reply']);
      check(state.when.startAtNs).equals(row['when'] ?? event['start_at']);
      if (row.containsKey('answer')) {
        check(state.answer?.wire).equals(row['answer']);
      }
    }
  });

  test('an answer shows over the event, and never holds the next one', () {
    CalendarEventState state({
      CalendarRsvp? answered,
      Map<String, CalendarRsvp> answers = const {},
    }) => CalendarEventState(
      data: data.copyWith(
        access: data.access!.withAnswers(answers, answers.keys.toSet()),
      ),
      event: CalendarEventModel.tryFromJson(event)!,
      answered: answered,
    );
    final id = event['id'] as String;
    check(state().answer).equals(CalendarRsvp.pending);
    check(state(answered: CalendarRsvp.accepted).answer)
        .equals(CalendarRsvp.accepted);
    final sending = state(
      answered: CalendarRsvp.accepted,
      answers: {id: CalendarRsvp.declined},
    );
    check(sending.answer).equals(CalendarRsvp.declined);
    check(sending.responding).isTrue();
    // Edit and Delete wait for it; another answer doesn't.
    check(sending.busy).isTrue();
    check(sending.canReply).isTrue();
  });

  test('of a page\'s answers the newest taken stands, and only the newest is '
      'told as refused', () async {
    final replies = CalendarReplies();
    final ends = [for (var i = 0; i < 3; i++) Completer<CalendarRsvp>()];
    final told = [for (final end in ends) replies.follow(end.future)];
    ends[1].complete(CalendarRsvp.tentative);
    check(await told[1]).isNull();
    ends[0].complete(CalendarRsvp.accepted);
    check(await told[0]).isNull();
    check(replies.answered).equals(CalendarRsvp.tentative);
    ends[2].completeError(StateError('refused'));
    check(await told[2]).isA<StateError>();
    check(replies.answered).equals(CalendarRsvp.tentative);

    final older = Completer<CalendarRsvp>();
    final last = Completer<CalendarRsvp>();
    final both = [replies.follow(older.future), replies.follow(last.future)];
    last.complete(CalendarRsvp.declined);
    older.completeError(StateError('refused'));
    check(await Future.wait(both)).deepEquals([null, null]);
    check(replies.answered).equals(CalendarRsvp.declined);
  });
}
