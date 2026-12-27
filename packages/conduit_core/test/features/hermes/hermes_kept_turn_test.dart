import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesRowIdMeta;
import 'package:conduit_core/features/hermes/services/hermes_kept_turn.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show sanitizeHermesProviderErrorMessage;
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

ChatStatusUpdate _tool(
  String name, {
  String? arguments,
  String? result,
  bool done = true,
}) => ChatStatusUpdate(
  action: 'hermes_tool_$name',
  description: name,
  done: done,
  items: [
    if (arguments != null)
      ChatStatusItem(title: 'Arguments', snippet: arguments),
    if (result != null) ChatStatusItem(title: 'Result', snippet: result),
  ],
);

ChatMessage _message(
  String role,
  String content, {
  int? row,
  List<ChatStatusUpdate> tools = const [],
  List<Map<String, dynamic>>? files,
}) => ChatMessage(
  id: row == null ? 'kept' : 'row-$row',
  role: role,
  content: content,
  timestamp: DateTime.utc(2026, 12, 27),
  statusHistory: tools,
  files: files,
  metadata: {kHermesRowIdMeta: ?row},
);

void main() {
  final asked = _message('user', 'Is the harbour open?', row: 1);
  HermesKeptTurn turn(
    String said, {
    bool finished = false,
    List<ChatStatusUpdate> tools = const [],
    int askedSince = 0,
  }) => HermesKeptTurn(
    answer: _message('assistant', said, tools: tools),
    finished: finished,
    question: asked,
    askedSince: askedSince,
  );

  /// What stays of [rows] beside a running answer that says [said].
  List<String> beside(
    List<ChatMessage> rows,
    String said, {
    List<ChatStatusUpdate> tools = const [],
  }) {
    final joined = joinHermesKeptTurns(
      [asked, ...rows],
      [turn(said, tools: tools)],
    );
    check(joined.messages.last.id).equals('kept');
    return [
      for (final message in joined.messages.skip(1))
        if (message.id != 'kept') message.content,
    ];
  }

  // Hiding a stored row needs proof that the answer says all of it.
  for (final (what, rows, said, tools, stay) in [
    (
      'one passage stands for one row',
      [
        _message('assistant', 'It is.', row: 2),
        _message('assistant', 'It  is.', row: 3),
      ],
      'It is.',
      const <ChatStatusUpdate>[],
      ['It  is.'],
    ),
    (
      'words in another order',
      [
        _message('assistant', 'Until ten.', row: 2),
        _message('assistant', 'It is.', row: 3),
      ],
      'It is. Until ten.',
      const <ChatStatusUpdate>[],
      ['It is.'],
    ),
    (
      'a word within a longer one',
      [_message('assistant', 'Yes', row: 2)],
      'Yesterday it was.',
      const <ChatStatusUpdate>[],
      ['Yes'],
    ),
    (
      'one use of a tool stands for one',
      [
        _message('assistant', 'A', row: 2, tools: [_tool('look_up')]),
        _message('assistant', 'B', row: 3, tools: [_tool('look_up')]),
      ],
      'A B',
      [_tool('look_up')],
      ['B'],
    ),
    (
      'a tool used with other arguments',
      [
        _message(
          'assistant',
          '',
          row: 2,
          tools: [_tool('look_up', arguments: '{"place": "pier"}')],
        ),
      ],
      '',
      [_tool('look_up', arguments: '{"place":"harbour"}')],
      [''],
    ),
    // One the app missed, before the one it saw.
    for (final (stored, live) in [
      ('{"command": "echo a b"}', '{"command":"echo ab"}'),
      ('{"command": "echo a b"}', '{command: echo ab}'),
      ('{"lines": 1}', '{"lines":"1"}'),
      ('echo a b', 'echo ab'),
    ])
      (
        'a tool used with $stored, where $live came',
        [
          _message(
            'assistant',
            '',
            row: 2,
            tools: [_tool('terminal', arguments: stored)],
          ),
        ],
        '',
        [_tool('terminal', arguments: live)],
        [''],
      ),
    (
      'a picture that did not come here',
      [
        _message(
          'assistant',
          'It is.',
          row: 2,
          files: [
            {'type': 'image', 'url': 'https://hermes.example/a.png'},
          ],
        ),
      ],
      'It is.',
      const <ChatStatusUpdate>[],
      ['It is.'],
    ),
  ]) {
    test('a row stays beside a running answer: $what', () {
      check(beside(rows, said, tools: tools)).deepEquals(stay);
    });
  }

  // Space within is told by neither: a stream has any run of it as one.
  for (final written in [
    '{"place":"pier 1","at":[1,2]}',
    '{ "at": [1, 2], "place": "pier 1" }',
  ]) {
    test('a tool is the same with its arguments written as $written, and keeps '
        'what its row says', () {
      final joined = joinHermesKeptTurns(
        [
          asked,
          _message(
            'assistant',
            '',
            row: 2,
            tools: [
              _tool(
                'look_up',
                arguments: '{"place": "pier  1", "at": [1, 2]}',
                result: 'open',
              ),
            ],
          ),
        ],
        [
          turn('', tools: [_tool('look_up', arguments: written)]),
        ],
      );
      check(joined.messages).length.equals(2);
      check(joined.messages.last.statusHistory.single.items.last.snippet)
          .equals('open');
    });
  }

  // What the stream says of a call, as the app shows it, and its stored row.
  for (final (call, others) in [
    (
      {'command': 'tide --password=heron-7 --at pier'},
      {'command': 'moon --password=heron-7 --at pier'},
    ),
    (
      {'place': 'pier', 'api_key': 'heron-7', 'days': 2},
      {'place': 'harbour', 'api_key': 'heron-7', 'days': 2},
    ),
    (
      {'command': "tide -H 'Authorization: Bearer heron-7' --at pier"},
      {'command': "moon -H 'Authorization: Bearer heron-7' --at pier"},
    ),
    // One of the connection's own, without a label.
    ({'command': 'tide heron-9 "pier"'}, {'command': 'tides heron-9 "pier"'}),
  ]) {
    for (final finished in [true, false]) {
      test('a tool called with $call is the same with the key taken out, and '
          'another call is not, ${finished ? 'finished' : 'running'}', () {
        final shown = sanitizeHermesProviderErrorMessage(
          jsonEncode(call),
          sensitiveValues: ['heron-9'],
        );
        check(shown)
          ..contains('[REDACTED]')
          ..not((it) => it.contains('heron'));
        for (final (stored, same) in [(call, true), (others, false)]) {
          final kept = turn(
            finished ? 'It is.' : '',
            finished: finished,
            tools: [_tool('terminal', arguments: shown)],
          );
          final joined = joinHermesKeptTurns(
            [
              asked,
              _message(
                'assistant',
                '',
                row: 2,
                tools: [
                  _tool(
                    'terminal',
                    // As Hermes writes it.
                    arguments: jsonEncode(stored)
                        .replaceAll('":', '": ')
                        .replaceAll(',"', ', "'),
                    result: 'open',
                  ),
                ],
              ),
              if (finished) _message('assistant', 'It is.', row: 3),
            ],
            [kept],
          );
          check(joined.found[kept]?.whole)
              .equals(finished ? (same ? true : null) : false);
          check(
            because: '$stored',
            joined.messages
                .followedBy([if (!joined.found.containsKey(kept)) kept.answer])
                .expand((message) => message.statusHistory),
          ).length.equals(same ? 1 : 2);
          // Only the row itself has the key.
          final answer = joined.found[kept]?.answer ?? kept.answer;
          check(
            answer.statusHistory
                .expand((tool) => tool.items)
                .map((item) => item.snippet)
                .join(),
          ).not((it) => it.contains('heron'));
        }
      });
    }
  }

  test('arguments cut short tell nothing', () {
    final long = '{"text": "${'a' * 3000}"}'.substring(0, 2048);
    check(
      beside(
        [
          _message(
            'assistant',
            '',
            row: 2,
            tools: [_tool('write', arguments: long)],
          ),
        ],
        '',
        tools: [_tool('write', arguments: '{"text":"a"}')],
      ),
    ).isEmpty();
  });

  test('a place without the words of a finished answer is another turn', () {
    final joined = joinHermesKeptTurns(
      [asked, _message('assistant', 'Closed since noon.', row: 2)],
      [turn('It is.', finished: true)],
    );
    check(joined.found).isEmpty();
    check(joined.messages).length.equals(2);
  });

  test('a row is one turn\'s only', () {
    final turns = [for (var i = 0; i < 2; i++) turn('It is.', finished: true)];
    final joined = joinHermesKeptTurns([
      asked,
      _message('assistant', 'It is.', row: 2),
    ], turns);
    check(joined.found.keys).deepEquals([turns.first]);
  });

  test('a tool of a finished turn has ended if its row or its stream says '
      'so', () {
    for (final (stored, live) in [(true, false), (false, true)]) {
      final rows = [
        asked,
        _message(
          'assistant',
          'Let me look.',
          row: 2,
          tools: [_tool('look_up', done: stored)],
        ),
        _message('assistant', 'It is.', row: 3),
      ];
      final kept = turn(
        'Let me look. It is.',
        finished: true,
        tools: [_tool('look_up', done: live)],
      );
      for (final count in [2, 3]) {
        final joined = joinHermesKeptTurns(rows.take(count).toList(), [kept]);
        check(joined.found[kept]!.whole).equals(count == 3);
        check(
          because: '$count rows, stored $stored, live $live',
          joined.messages.expand((m) => m.statusHistory).map((s) => s.done),
        ).deepEquals([true]);
      }
    }
  });

  test('a finished turn stored in part keeps its answer until it is whole', () {
    final messages = [asked, _message('assistant', 'Let me look.', row: 2)];
    final kept = turn('Let me look. It is.', finished: true);
    final part = joinHermesKeptTurns(messages, [kept]);
    check(part.found[kept]!.whole).isFalse();
    check(part.messages.map((m) => m.content))
        .deepEquals([asked.content, 'Let me look. It is.']);

    final whole = joinHermesKeptTurns(
      [...messages, _message('assistant', 'It is.', row: 3)],
      [kept],
    );
    check(whole.found[kept]!.whole).isTrue();
    check(whole.messages.map((m) => m.content))
        .deepEquals([asked.content, 'Let me look.', 'It is.']);
  });
}
