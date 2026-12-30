import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_core/models/rights_unread.dart';
import 'package:conduit_core/network/unanswered.dart' show gotNoAnswer;
import 'package:conduit_core/features/automations/automation_draft.dart';
import 'package:conduit_core/features/automations/automation_format.dart';
import 'package:conduit_core/features/automations/automation_run_tracking.dart';
import 'package:conduit_core/features/automations/automation_schedule.dart';
import 'package:conduit_core/features/automations/models/automation.dart';
import 'package:conduit_core/features/automations/providers/automation_providers.dart';
import 'package:dio/dio.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:test/test.dart';

void main() {
  setUpAll(() => initializeDateFormatting('en'));
  final data = jsonDecode(
    File('test/fixtures/automation_editor.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  Iterable<Map<String, dynamic>> rows(String name) =>
      (data[name] as List).cast<Map<String, dynamic>>();

  test('pause, resume and manual runs have separate gates', () {
    for (final row in rows('actions')) {
      final actions = AutomationActions(
        active: row['active'] as bool,
        phase: ScheduledTaskRunPhase.values.byName(row['phase'] as String),
        available: row['available'] != false,
        deleting: row['deleting'] == true,
        pendingActive: row['pending'] as bool?,
      );
      check([
        if (actions.canPause) 'pause',
        if (actions.canResume) 'resume',
        if (actions.canRun) 'run',
      ]).deepEquals(row['allowed']);
    }
  });
  test('editing a schedule preserves webhook and secondary triggers', () {
    for (final row in rows('schedules')) {
      final start = row['new'] == true
          ? AutomationDraft.create(
              schedule: const DailyAutomationSchedule(hour: 9, minute: 0),
            )
          : AutomationDraft.edit(
              Automation.fromJson({
                'data': {'triggers': row['stored']},
              }),
            );
      var schedule = AutomationSchedule.parse(row['rule'] as String);
      for (final day in (row['toggle'] as List? ?? const []).cast<String>()) {
        schedule = (schedule as WeeklyAutomationSchedule).toggleDay(day);
      }
      final draft = start.copyWith(schedule: schedule);
      check(draft.issues().contains(AutomationDraftIssue.scheduleIncomplete))
          .equals(row['incomplete'] as bool);
      if (row['triggers'] != null) {
        check(draft.toForm().data['triggers'] as List)
            .deepEquals(row['triggers']);
      }
      if (row['summary'] != null) {
        check((schedule as RawAutomationSchedule).summary)
            .equals(row['summary'] as String);
        check(schedule.toRrule()).equals(row['rule'] as String);
      }
    }
  });
  test('paused tasks hide computed runs and keep the last result', () {
    for (final row in rows('next')) {
      final task = Automation.fromJson(row['task'] as Map<String, dynamic>);
      check(task.nextRunNs).equals(row['first'] as int?);
      check(task.upcomingRunsNs).deepEquals(row['times']);
      check(task.lastRunFailed).equals(row['failed'] as bool);
    }
  });
  test('latest result combines task, requested run and history', () {
    for (final row in rows('last')) {
      final latest = latestAutomationRun(
        Automation.fromJson({'last_run': row['stored']}),
        requested: AutomationRun.fromJson(
          row['requested'] as Map<String, dynamic>,
        ),
        history: (row['history'] as List).cast<Map<String, dynamic>>().map(
          AutomationRun.fromJson,
        ),
      );
      check(latest.run?.id).equals(row['winner'] as String);
      check(latest.at).equals(row['at'] as int?);
    }
  });
  test('task failure category and server explanation', () {
    final request = RequestOptions();
    for (final row in rows('errors')) {
      final error = switch (row['error']) {
        'owner' => AutomationsOwnerChangedException(),
        'unavailable' => const AutomationsUnavailableException(),
        _ => DioException(
          requestOptions: request,
          response: Response<dynamic>(
            requestOptions: request,
            statusCode: row['status'] as int,
            data: {'detail': row['detail']},
          ),
        ),
      };
      if (error is DioException) {
        // As the request that failed keeps it.
        keepServerSaid(error, (raw) => serverSaidIn(raw, name: 'Harbour'));
      }
      check(automationFailure(error).name).equals(row['kind'] as String);
      check(serverSaid(error)?.words).equals(row['shown'] as String?);
    }
  });
  test('unread rights are no missing task, and not reached only where nothing '
      'answered', () {
    RightsUnread unread(int? status) => RightsUnread(
      DioException(
        requestOptions: RequestOptions(),
        type: status == null
            ? DioExceptionType.connectionError
            : DioExceptionType.badResponse,
        response: status == null
            ? null
            : Response(requestOptions: RequestOptions(), statusCode: status),
      ),
    );
    check(automationFailure(unread(404))).equals(AutomationFailure.other);
    check(gotNoAnswer(unread(404))).isFalse();
    check(gotNoAnswer(unread(null))).isTrue();
    check(gotNoAnswer(const RightsUnread(null))).isTrue();
  });
  test('run timestamps follow the local clock preference', () {
    for (final row in rows('clock')) {
      final clock = (
        locale: row['locale'] as String,
        use24Hour: row['use24Hour'] as bool,
      );
      final ns =
          DateTime.parse(row['local'] as String).microsecondsSinceEpoch * 1000;
      check(formatServerTime(clock, ns)).equals(row['formatted'] as String);
      check(formatServerTime(clock, null)).isNull();
    }
  });
}
