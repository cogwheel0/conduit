import 'package:checks/checks.dart';
import 'package:conduit_core/features/automations/automation_draft.dart';
import 'package:conduit_core/features/automations/automation_schedule.dart';
import 'package:conduit_core/features/automations/models/automation.dart';
import 'package:test/test.dart';

const _agent = 'agent:term-1:codex:gpt-5.1';

Automation _task({
  Map<String, dynamic>? terminal,
  String model = 'gpt-4o',
  String key = 'terminal',
}) => Automation.fromJson({
  'id': 'a',
  'user_id': 'user-1',
  'name': 'Digest',
  'data': {
    'prompt': 'Summarize the news',
    'model_id': model,
    'rrule': 'RRULE:FREQ=DAILY;BYHOUR=9;BYMINUTE=0',
    key: ?terminal,
    'target': {'type': 'chat'},
  },
  'meta': null,
  'is_active': true,
  'created_at': 1,
  'updated_at': 1,
});

AutomationDraft _new() => AutomationDraft.create(
  schedule: const DailyAutomationSchedule(hour: 9, minute: 0),
).copyWith(name: 'Digest', prompt: 'Summarize');

void main() {
  // Open WebUI 0.13.5 keeps a task's terminal as `machine`, an older one
  // (or a task last saved before 0.13.5) as `terminal`.
  for (final key in ['terminal', 'machine']) {
    group('terminal kept as $key', () {
      test('an edit reads the terminal and its folder', () {
        final draft = AutomationDraft.edit(
          _task(terminal: {'server_id': 'term-1', 'cwd': '/work'}, key: key),
        );
        check(draft.terminalId).equals('term-1');
        check(draft.terminalCwd).equals('/work');
        check(draft.isChanged).isFalse();
      });

      test('a new terminal and folder are sent under both names, other '
          'terminal keys kept', () {
        final draft = AutomationDraft.edit(
          _task(
            terminal: {'server_id': 'term-1', 'cwd': '/work', 'x': 1},
            key: key,
          ),
        ).copyWith(terminalId: 'term-2', terminalCwd: '  ');
        check(draft.isChanged).isTrue();
        final data = draft.toForm().data;
        for (final sent in ['terminal', 'machine']) {
          check(data[sent])
              .isA<Map<String, dynamic>>()
              .deepEquals({'server_id': 'term-2', 'x': 1});
        }
      });

      test('clearing the terminal removes it from the task', () {
        final draft = AutomationDraft.edit(
          _task(terminal: {'server_id': 'term-1'}, key: key),
        ).copyWith(clearTerminal: true);
        final data = draft.toForm().data;
        check(data.containsKey('terminal')).isFalse();
        check(data.containsKey('machine')).isFalse();
      });
    });
  }

  // Open WebUI 0.14.0 keeps what runs in `action` and when in `triggers`.
  group('a task as Open WebUI 0.14.0 stores it', () {
    const webhook = {'type': 'webhook', 'token': null, 'allow_get': false};
    const weekends = {
      'type': 'schedule',
      'rrule': 'RRULE:FREQ=WEEKLY;BYDAY=SA,SU;BYHOUR=11;BYMINUTE=0',
    };
    final task = Automation.fromJson({
      'id': 'a',
      'user_id': 'user-1',
      'name': 'Digest',
      'data': {
        'triggers': [
          webhook,
          {'type': 'schedule', 'rrule': 'RRULE:FREQ=DAILY;BYHOUR=9;BYMINUTE=0'},
          weekends,
        ],
        'action': {
          'type': 'prompt',
          'prompt': 'Summarize the news',
          'model_id': 'gpt-4o',
          'machine': {'server_id': 'term-1', 'cwd': '/work'},
          'target': {'type': 'chat', 'new_chat': false, 'chat_id': 'chat-9'},
        },
      },
      'is_active': true,
      'expires_at': 1900000000000000000,
      'created_at': 1,
      'updated_at': 1,
    });

    test('an edit reads it', () {
      final draft = AutomationDraft.edit(task);
      check(draft.prompt).equals('Summarize the news');
      check(draft.modelId).equals('gpt-4o');
      check(draft.schedule).equals(
        const DailyAutomationSchedule(hour: 9, minute: 0),
      );
      check(draft.terminalId).equals('term-1');
      check(draft.terminalCwd).equals('/work');
      check(draft.isChanged).isFalse();
    });

    test('an edit of the prompt and the time keeps the webhook, the other '
        'schedule, the ongoing chat and the expiry', () {
      final form = AutomationDraft.edit(task)
          .copyWith(
            prompt: 'Summarize the weather',
            schedule: const DailyAutomationSchedule(hour: 7, minute: 30),
          )
          .toForm();
      check(form.data['triggers']).isA<List<dynamic>>().deepEquals([
        webhook,
        {'type': 'schedule', 'rrule': 'RRULE:FREQ=DAILY;BYHOUR=7;BYMINUTE=30'},
        weekends,
      ]);
      check(form.data['action']).isA<Map<String, dynamic>>().deepEquals({
        'type': 'prompt',
        'prompt': 'Summarize the weather',
        'model_id': 'gpt-4o',
        'machine': {'server_id': 'term-1', 'cwd': '/work'},
        'target': {'type': 'chat', 'new_chat': false, 'chat_id': 'chat-9'},
      });
      check(form.toJson()['expires_at']).equals(1900000000000000000);
    });

    test('a task run only by its webhook saves without a schedule', () {
      final hooked = Automation.fromJson({
        'id': 'h',
        'user_id': 'user-1',
        'name': 'On push',
        'data': {
          'triggers': [webhook],
          'action': {'type': 'prompt', 'prompt': 'Summarize', 'model_id': 'm'},
        },
      });
      final draft = AutomationDraft.edit(hooked).copyWith(name: 'On merge');
      check(draft.issues()).isEmpty();
      check(draft.toForm().data['triggers']).isA<List<dynamic>>().deepEquals([
        webhook,
      ]);
      // A new task still needs a schedule.
      check(
        _new()
            .copyWith(modelId: 'm', schedule: const RawAutomationSchedule(''))
            .issues(),
      ).contains(AutomationDraftIssue.scheduleIncomplete);
    });

    test('a task that runs code keeps its code and needs no prompt', () {
      final coded = Automation.fromJson({
        'id': 'c',
        'user_id': 'user-1',
        'name': 'Watch',
        'data': {
          'triggers': <Object>[],
          'action': {'type': 'code', 'code': 'return None', 'model_id': 'm'},
        },
      });
      check(coded.runsCode).isTrue();
      final draft = AutomationDraft.edit(coded);
      check(draft.issues()).not(
        (it) => it.contains(AutomationDraftIssue.promptRequired),
      );
      final action = draft.toForm().data['action'];
      check(action).isA<Map<String, dynamic>>()
        ..['type'].equals('code')
        ..['code'].equals('return None');
    });
  });

  // A draft cannot tell which server it is for, and each reads its own keys.
  test('a new task is sent as both 0.14.0 and older servers read it', () {
    final data = _new()
        .copyWith(modelId: 'gpt-4o', terminalId: 'term-1')
        .toForm()
        .data;
    check(data['rrule']).equals('RRULE:FREQ=DAILY;BYHOUR=9;BYMINUTE=0');
    check(data['prompt']).equals('Summarize');
    check(data['triggers']).isA<List<dynamic>>().deepEquals([
      {'type': 'schedule', 'rrule': 'RRULE:FREQ=DAILY;BYHOUR=9;BYMINUTE=0'},
    ]);
    check(data['action']).isA<Map<String, dynamic>>().deepEquals({
      'type': 'prompt',
      'prompt': 'Summarize',
      'model_id': 'gpt-4o',
      'target': {'type': 'chat'},
      'machine': {'server_id': 'term-1'},
    });
  });

  test('a new task with a terminal sends it', () {
    final form = _new()
        .copyWith(modelId: 'gpt-4o', terminalId: 'term-1', terminalCwd: '/w')
        .toForm();
    check(form.data['terminal'])
        .isA<Map<String, dynamic>>()
        .deepEquals({'server_id': 'term-1', 'cwd': '/w'});
  });

  group('a coding agent', () {
    test('needs a terminal', () {
      final draft = _new().copyWith(modelId: _agent);
      check(draft.issues(modelIds: {_agent}))
          .deepEquals([AutomationDraftIssue.terminalRequired]);
    });

    test('posts only to a chat', () {
      final draft = _new().copyWith(
        modelId: _agent,
        terminalId: 'term-1',
        target: const AutomationTarget.channel('c1'),
      );
      check(draft.issues(modelIds: {_agent}, channelIds: {'c1'}))
          .deepEquals([AutomationDraftIssue.agentNeedsChat]);
    });

    test('its terminal no longer offering it is an unavailable model', () {
      final draft = _new().copyWith(modelId: _agent, terminalId: 'term-1');
      check(draft.issues(modelIds: {'gpt-4o'}))
          .deepEquals([AutomationDraftIssue.modelUnavailable]);
      check(draft.issues(modelIds: {_agent})).isEmpty();
    });
  });
}
