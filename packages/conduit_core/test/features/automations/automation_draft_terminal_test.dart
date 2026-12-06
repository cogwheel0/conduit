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
