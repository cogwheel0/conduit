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
}
