import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_tool_details.dart';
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
}
