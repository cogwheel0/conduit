import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/chat_status_display.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_tool_details.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

void main() {
  for (final secret in ['heron"7', r'heron\7', 'heron\t7', 'heron-7']) {
    test('a secret is taken out of a tool as it is and as JSON spells it: '
        '${jsonEncode(secret)}', () {
      final sent = [secret];
      final values = <Object>[
        {'at': secret, 'place': 'pier'},
        jsonEncode({'at': secret, 'place': 'pier'}),
        'pier $secret',
      ];
      for (final value in values) {
        final stored = hermesMessagesToChatMessages([
          {
            'id': 1,
            'role': 'assistant',
            'content': '',
            'tool_calls': [
              {
                'id': 'call-1',
                'function': {'name': 'look_up', 'arguments': value},
              },
            ],
          },
          {'id': 2, 'role': 'tool', 'tool_call_id': 'call-1', 'result': value},
        ], sensitiveValues: sent);
        for (final item in [
          hermesToolArgumentsItem(value, sensitiveValues: sent)!,
          hermesToolResultItem(
            HermesToolDetail.result,
            value,
            sensitiveValues: sent,
          )!,
          ...stored.single.statusHistory.single.items,
        ]) {
          check(because: item.title, item.snippet!)
            ..not((it) => it.contains('heron'))
            ..contains('[REDACTED]')
            ..contains('pier');
        }
      }
    });
  }

  test('a stored result that says the tool failed is its error', () {
    for (final (name, result, title) in [
      ('write_file', '{"error": "The file exists."}', 'Error'),
      ('terminal', '{"output": "", "exit_code": 2}', 'Error'),
      ('write_file', '{"bytes_written": 12}', 'Result'),
      ('look_up', 'High water at six', 'Result'),
      ('write_file', '{"success": false}', 'Error'),
      ('delegate_task', '{"status": "failed"}', 'Error'),
      (
        'terminal',
        '{"user_summary": "Not allowed.", "exit_code": -1}',
        'Error',
      ),
      // What a tool read may look like an error.
      ('read_note', 'Error codes of the tide gauge', 'Result'),
      ('read_note', '[{"error": "no water"}]', 'Result'),
      ('look_up', '{"error": null, "message": "Found"}', 'Result'),
      ('look_up', '{"success": true, "error": "none"}', 'Result'),
      ('look_up', '{"results": [{"error": "no water"}]}', 'Result'),
    ]) {
      final stored = hermesMessagesToChatMessages([
        {
          'id': 1,
          'role': 'assistant',
          'content': '',
          'tool_calls': [
            {
              'id': 'call-1',
              'function': {'name': name, 'arguments': '{}'},
            },
          ],
        },
        {'id': 2, 'role': 'tool', 'tool_call_id': 'call-1', 'content': result},
      ]);
      check(because: result, stored.single.statusHistory.single.items.last)
        ..has((it) => it.title, 'title').equals(title)
        ..has((it) => it.snippet, 'snippet').equals(result);
    }
  });

  test('a stored call goes by the tool Hermes reached through `tool_call`, as '
      'its stream named it', () {
    String call(List<String> names) => jsonEncode({
      'calls': [
        for (final name in names) {'name': name, 'arguments': <String, Object>{}},
      ],
    });
    List<ChatStatusUpdate> read(
      List<(String arguments, Map<String, Object?> row)> calls,
    ) => hermesMessagesToChatMessages([
      {
        'id': 1,
        'role': 'assistant',
        'content': '',
        'tool_calls': [
          for (final (at, (arguments, _)) in calls.indexed)
            {
              'id': 'call-$at',
              'function': {'name': 'tool_call', 'arguments': arguments},
            },
        ],
      },
      for (final (at, (_, row)) in calls.indexed)
        {
          'id': at + 2,
          'role': 'tool',
          'tool_call_id': 'call-$at',
          'content': 'High water at six',
          ...row,
        },
    ]).single.statusHistory;

    final tides = read([
      for (final name in ['tide_table', 'tide_table', 'harbour_light'])
        (call([name]), {'tool_name': name}),
    ]);
    check(
      hermesToolGroupSummary(tides, unnamedTool: 'tool'),
    ).equals('tide_table (2), harbour_light');
    check(tides.first)
      ..has((it) => it.description, 'description').equals('tide_table')
      ..has((it) => it.items.first.snippet, 'arguments').equals(
        call(['tide_table']),
      )
      ..has((it) => it.items.last.snippet, 'result').equals('High water at six');

    for (final (name, arguments, row) in [
      ('several in one', call(['tide_table', 'harbour_light']), 'tool_call'),
      ('an older row without it', call(['tide_table']), null),
      ('no name', call(['tide_table']), 'High water at six'),
    ]) {
      check(
        because: name,
        read([(arguments, {'tool_name': ?row})]).single.description,
      ).equals('tool_call');
    }
    check(
      because: 'whether it failed goes by the tool reached',
      read([
        (call(['terminal']), {'tool_name': 'terminal', 'content': '{"exit_code": 2}'}),
      ]).single.items.last.title,
    ).equals('Error');
    check(
      because: 'what was asked for cut off',
      read([('{"calls": [{"na', {'tool_name': 'tide_table'})])
          .single
          .description,
    ).equals('tide_table');
  });
}
