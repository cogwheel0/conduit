import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/hermes/models/hermes_inline_diff.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show hermesNewestRowBefore;
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesRowIdMeta;
import 'package:conduit_core/features/hermes/services/hermes_kept_turn.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_tool_details.dart';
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
    ?hermesToolArgumentsItem(arguments, sensitiveValues: const ['heron-9']),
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
      'words parted elsewhere',
      [_message('assistant', 'We are not able.', row: 2)],
      'We are notable.',
      const <ChatStatusUpdate>[],
      ['We are not able.'],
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

  for (final written in [
    '{"place":"pier 1","at":[1,2]}',
    '{ "place": "pier  1", "at": [1, 2] }',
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

  // The keys go from both, so what is left of them is compared.
  for (final call in [
    {'command': 'tide --password=heron-7 --at pier'},
    {'place': 'pier', 'api_key': 'heron-7', 'days': 2},
    {'command': "tide -H 'Authorization: Bearer heron-7' --at pier"},
    // One of the connection's own, without a label.
    {'command': 'tide heron-9 "pier"'},
  ]) {
    test('a tool called with $call is the same with the key taken out, and '
        'another is not', () {
      final others = {'first': 'moon', ...call};
      for (final finished in [true, false]) {
        for (final (stored, same) in [(call, true), (others, false)]) {
          final kept = turn(
            finished ? 'It is.' : '',
            finished: finished,
            tools: [_tool('terminal', arguments: jsonEncode(call))],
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
            joined.messages
                .followedBy([if (!joined.found.containsKey(kept)) kept.answer])
                .expand((message) => message.statusHistory),
          ).length.equals(same ? 1 : 2);
        }
      }
    });
  }

  test('long arguments are cut alike, and are the same as far as that', () {
    String long(String path) => '{"path": "$path", "text": "${'a b ' * 900}"}';
    for (final (stored, stay) in [
      ('pier', <String>[]),
      ('harbour', ['']),
    ]) {
      check(
        beside(
          [
            _message(
              'assistant',
              '',
              row: 2,
              tools: [_tool('write', arguments: long(stored))],
            ),
          ],
          '',
          tools: [
            _tool('write', arguments: jsonEncode(jsonDecode(long('pier')))),
          ],
        ),
      ).deepEquals(stay);
    }
  });

  // Heard: two bells, with others between them that were missed.
  for (final (what, stored, whole) in [
    ('not at all', <String>[], false),
    ('to the hole', ['Bell 1 rings.'], false),
    ('into the hole', ['Bell 1 rings. Bell 2 rings. Be'], false),
    ('whole', ['Bell 1 rings. Bell 2 rings. Bell 3 rings.'], true),
    ('whole, in steps', ['Bell 1 rings.', 'Bell 2 rings. Bell 3 rings.'], true),
    ('whole, cut in a word', ['Bell 1 rings. Bell 20 rings. Bell 3 rings.'], true),
  ]) {
    test('an answer with a hole stays until what is stored reaches as far: '
        'stored $what', () {
      const heard = 'Bell 1 rings. Bell 3 rings.';
      final kept = HermesKeptTurn(
        answer: _message('assistant', heard),
        finished: true,
        holes: const [14],
        question: asked,
      );
      final joined = joinHermesKeptTurns([
        asked,
        for (final (index, row) in stored.indexed)
          _message('assistant', row, row: index + 2),
      ], [kept]);
      check(joined.found[kept]!.whole).equals(whole);
      check([
        for (final message in joined.messages.skip(1)) message.content,
      ]).deepEquals(whole ? stored : [heard]);
    });
  }

  test('a place without the words of a finished answer is another turn', () {
    // Less than ours, but an answer to its end: another client's.
    for (final other in ['Closed since noon.', 'It is.']) {
      final joined = joinHermesKeptTurns(
        [asked, _message('assistant', other, row: 2)],
        [turn('It is. Until ten.', finished: true)],
      );
      check(joined.found).isEmpty();
      check(joined.messages).length.equals(2);
    }
  });

  // Such an answer can have holes: words that came while no socket was there.
  test(
    'an answer whose end was not heard gives way to the stored one, whatever '
    'its words, once that has its end, where it is known what was there '
    'before',
    () {
      const said = '| Day | | --- |\n| 1 | Old town walk |';
      final whole = _message(
        'assistant',
        '| Day | Morning |\n| --- | --- |\n| 1 | Old town walk |',
        row: 5,
      );
      final step = _message(
        'assistant',
        'I look it up.',
        row: 5,
        tools: [_tool('look_up')],
      );
      for (final (what, after, row, gives) in [
        ('the whole answer', 3, whole, true),
        ('a step, which more follows', 3, step, false),
        ('an earlier answer to the same', 5, whole, false),
      ]) {
        for (final code in [
          AnswerErrorCode.hermesUnsure,
          AnswerErrorCode.cutOff,
        ]) {
          final kept = HermesKeptTurn(
            answer: _message(
              'assistant',
              said,
            ).copyWith(error: ChatMessageError(failure: AnswerFailure(code))),
            finished: true,
            question: asked,
            sentAfter: after,
          );
          final joined = joinHermesKeptTurns(
            [_message('user', asked.content, row: 4), row],
            [kept],
          );
          final alone = gives && code == AnswerErrorCode.hermesUnsure;
          check(
            because: '$what, $code',
            joined.found[kept]?.whole,
          ).equals(alone ? true : null);
          if (!alone) continue;
          check(joined.messages).length.equals(2);
          check(joined.messages.last.content).equals(whole.content);
          check(joined.messages.last.error).isNull();
        }
      }
    },
  );

  // An older gateway, the API server, or a read that failed: what was there
  // before the turn isn't known, only what this chat had read (row 3).
  for (final (what, shown, tools, answers, own) in [
    (
      'it goes on from the words shown',
      'It is. Un',
      false,
      ['It is. Until ten.'],
      0,
    ),
    (
      'it says something else',
      'It is. Un',
      false,
      ['Closed since noon.'],
      null,
    ),
    ('it has a hole', 'It ten.', false, ['It is. Until ten.'], null),
    (
      'one of two goes on from them',
      'It is. Un',
      false,
      ['Closed since noon.', 'It is. Until ten.'],
      1,
    ),
    (
      'both go on from them',
      'It is.',
      false,
      ['It is. Until nine.', 'It is. Until ten.'],
      null,
    ),
    ('nothing was shown yet', '', false, ['It is. Until ten.'], 0),
    (
      'nothing was shown yet, and there are two',
      '',
      false,
      ['Closed since noon.', 'It is. Until ten.'],
      null,
    ),
    (
      'a tool was shown that it did not use',
      '',
      true,
      ['It is. Until ten.'],
      null,
    ),
  ]) {
    test(
      'an answer whose end was not heard gives way ${own == null ? 'to none' : 'to its own'} where nobody '
      'knows what was there before: $what',
      () {
        final kept = HermesKeptTurn(
          answer:
              _message(
                'assistant',
                shown,
                tools: [if (tools) _tool('look_up')],
              ).copyWith(
                error: ChatMessageError(
                  failure: AnswerFailure(AnswerErrorCode.hermesUnsure),
                ),
              ),
          finished: true,
          question: asked,
          after: 3,
        );
        final joined = joinHermesKeptTurns(
          [
            for (final (index, answer) in answers.indexed) ...[
              _message('user', asked.content, row: 4 + 2 * index),
              _message('assistant', answer, row: 5 + 2 * index),
            ],
          ],
          [kept],
        );
        check(joined.found[kept]?.answer.content)
            .equals(own == null ? null : answers[own]);
        if (own == null) return;
        check(joined.found[kept]!.whole).isTrue();
        check(joined.found[kept]!.answer.error).isNull();
      },
    );
  }

  /// Another client asked the same after this chat was last read (row 3), and
  /// before the turn was sent (row 5).
  test('an answer whose end was not heard is not taken for the one another '
      'client got to the same question', () {
    final others = [
      _message('user', asked.content, row: 4),
      _message('assistant', 'Closed since noon.', row: 5),
    ];
    final own = [
      _message('user', asked.content, row: 6),
      _message('assistant', 'It is. Until ten.', row: 7),
    ];
    for (final (rows, shown) in [
      (others, ['Closed since noon.']),
      ([...others, ...own], ['Closed since noon.', 'It is. Until ten.']),
    ]) {
      final kept = HermesKeptTurn(
        answer: _message('assistant', 'It Until').copyWith(
          error: ChatMessageError(
            failure: AnswerFailure(AnswerErrorCode.hermesUnsure),
          ),
        ),
        finished: true,
        question: asked,
        after: 3,
        sentAfter: 5,
      );
      final joined = joinHermesKeptTurns(rows, [kept]);
      check(joined.found[kept]?.whole).equals(rows == others ? null : true);
      check([
        for (final message in joined.messages)
          if (message.role == 'assistant') message.content,
      ]).deepEquals(shown);
    }
  });

  // As with an older page of a long turn, put before what is on screen.
  for (final (what, last, more, runs) in [
    ('this turn', 5, const <ChatMessage>[], true),
    (
      'this turn, a step of it stored',
      5,
      [_message('assistant', 'I look it up.', row: 6, tools: [_tool('look_up')])],
      true,
    ),
    (
      'this turn, stored to its end',
      5,
      [
        _message('assistant', 'I look it up.', row: 6, tools: [_tool('look_up')]),
        _message('assistant', 'Yes, until ten.', row: 7),
      ],
      false,
    ),
    (
      "another client's",
      5,
      [
        _message('assistant', 'Yes, until ten.', row: 6),
        _message('user', 'And tomorrow?', row: 7),
      ],
      false,
    ),
  ]) {
    test('an answer whose end was not heard shows as being written while what runs '
        'in the session is $what', () {
      final kept = HermesKeptTurn(
        answer: _message('assistant', 'Yes, un').copyWith(
          error: answerErrorFor(
            AnswerErrorCode.hermesUnsure,
            const AnswerSource('Hermes'),
          ),
        ),
        finished: true,
        question: asked,
        sentAfter: 4,
      );
      final question = _message('user', 'Is the harbour open?', row: last);
      List<ChatMessage> read({required bool running}) =>
          restoreHermesDesktopRunningMessage(
            [question, ...more],
            sessionId: 'session-1',
            modelId: 'hermes',
            isRunning: running,
          );
      final joined = joinHermesKeptTurns(read(running: true), [kept]);
      if (runs) {
        check(joined.messages.last)
          ..has((it) => it.content, 'content').equals('Yes, un')
          ..has((it) => it.error, 'error').isNull()
          ..has((it) => it.isStreaming, 'isStreaming').isTrue()
          ..has(isRestoredHermesDesktopRunningMessage, 'runs there').isTrue();
        check(joined.found[kept]).isNotNull();
        check(joined.messages.where((it) => it.isStreaming)).length.equals(1);
        // Over there, and not to its end: the kept answer stays, with its note.
        final after = joinHermesKeptTurns(read(running: false), [kept]);
        check(after.messages.where((it) => it.isStreaming)).isEmpty();
        check((after.found[kept]?.answer ?? kept.answer).error).isNotNull();
      } else {
        check(joined.messages.where((it) => it.content == 'Yes, un')
            .every((it) => !it.isStreaming)).isTrue();
        if (more.last.role == 'assistant') {
          check(joined.found[kept]?.whole).equals(true);
          check([
            for (final message in joined.messages.skip(1)) message.content,
          ]).deepEquals(['I look it up.', 'Yes, until ten.']);
          check(joined.messages.last)
            ..has((it) => it.error, 'error').isNull()
            ..has((it) => it.isStreaming, 'isStreaming').isFalse()
            ..has(isRestoredHermesDesktopRunningMessage, 'runs there').isFalse();
        }
      }
    });
  }

  test('an answer already shown is there once beside stored rows of its turn, '
      'with or without the last one', () {
    final tools = [
      _tool('look_up', arguments: '{"at":"pier"}'),
      _tool('tide', arguments: '{"at":"pier"}'),
    ];
    final rows = [
      for (final (index, tool) in tools.indexed)
        _message('assistant', 'Step $index.', row: index + 2, tools: [tool]),
      _message('assistant', 'It is.', row: 4),
    ];
    for (final named in [true, false]) {
      for (final count in [1, 2, 3]) {
        final answer = _message(
          'assistant',
          'Step 0. Step 1. It is.',
          tools: tools,
        );
        final kept = HermesKeptTurn(
          answer: answer,
          finished: true,
          rows: named ? const {1, 2, 3, 4} : const {},
          question: named ? null : asked,
          at: count + 2,
        );
        final note = _message('assistant', 'Allowed.');
        final joined = joinHermesKeptTurns(
          [asked, ...rows.take(count), note, answer],
          [kept],
        );
        check(
          because: '$count rows, ${named ? '' : 'not '}named',
          joined.messages.map((message) => message.content),
        ).deepEquals([
          asked.content,
          if (count == 3)
            for (final row in rows) row.content,
          note.content,
          if (count < 3) answer.content,
        ]);
        check(joined.found[kept]!.whole).equals(count == 3);
        check(joined.messages.map((message) => message.id).toSet())
            .contains('kept');
      }
    }
  });

  test('a stored answer without a row id that says more than what came here is '
      'shown', () {
    final kept = HermesKeptTurn(
      answer: _message('assistant', 'It is.'),
      finished: true,
      at: 1,
    );
    final joined = joinHermesKeptTurns(
      [asked, _message('assistant', 'It is. Until ten.')],
      [kept],
    );
    check(joined.messages.last.content).equals('It is. Until ten.');
    check(joined.found[kept]!.whole).isTrue();
  });

  // As over SSE, which tells no arguments.
  test('a row that is hidden gives what it has of a tool, whether or not its '
      'arguments came here', () {
    for (final finished in [true, false]) {
      final stored = _tool('write', arguments: '{"at":"pier"}', result: 'ok');
      final joined = joinHermesKeptTurns(
        [
          asked,
          _message('assistant', '', row: 2, tools: [stored]),
        ],
        [
          turn(
            'It is.',
            finished: finished,
            tools: [_tool('write', done: finished)],
          ),
        ],
      );
      check(joined.messages).length.equals(2);
      check(joined.messages.last.statusHistory.single.items)
          .deepEquals(stored.items);
    }
  });

  test('the question itself is not what was there before it, with a picture or a '
      'file too', () {
    const picture = {
      'type': 'input_image',
      'image_url': 'https://harbour.example/pier.png',
    };
    const words = {'type': 'input_text', 'text': 'Is the harbour open?'};
    const file = {
      'type': 'input_file',
      'filename': 'tides.txt',
      'file_data': 'data:text/plain;base64,SGlnaA==',
    };
    // As a gateway stores them: what it added of the files follows the words.
    const root = '/home/owl/.hermes';
    const pictured = 'Is the harbour open?\n@image:$root/images/one.png';
    const filed = 'Is the harbour open?\n@file:$root/attachments/tides.txt';
    const read =
        '$filed\n\n--- Attached Context ---\n\n📄 @file:$root/attachments/'
        'tides.txt (1 tokens)\n```\nHigh\n```';
    for (final (stored, question, before) in <(Object, Object, int)>[
      ('Is the harbour open?', 'Is the harbour open? ', 6),
      ('Until ten.', 'Is the harbour open?', 7),
      (pictured, [words, picture], 6),
      (filed, [words, file], 6),
      (read, [words, file], 6),
      ('@file:$root/attachments/tides.txt', [file], 6),
      ('[User attached a file]\n@file:$root/attachments/tides.txt', [file], 6),
      // The same words with other files, or none, are another question.
      ('Is the harbour open?', [words, picture], 7),
      ('Is the harbour open?', [words, file], 7),
      (pictured, [words, file], 7),
      (pictured, 'Is the harbour open?', 7),
      (filed.replaceAll('tides', 'boats'), [words, file], 7),
      ('$pictured\n@image:$root/images/two.png', [words, picture], 7),
    ]) {
      check(
        hermesNewestRowBefore([
          {'id': 3, 'role': 'assistant', 'content': 'It is.'},
          {'id': 7, 'role': 'user', 'content': stored},
        ], question),
        because: '$stored for $question',
      ).equals(before);
    }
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

  test(
    'a turn stored whole has the time its last row has, or else its own',
    () {
      for (final row in [DateTime.utc(2026, 12, 27, 9), DateTime.utc(1970)]) {
        final joined = joinHermesKeptTurns(
          [
            asked,
            _message('assistant', 'It is.', row: 2).copyWith(timestamp: row),
          ],
          [turn('It is.', finished: true)],
        );
        check(joined.messages.last.timestamp)
            .equals(row.year > 1970 ? row : DateTime.utc(2026, 12, 27));
      }
    },
  );

  test('a finished turn stored in part keeps its answer until it is whole', () {
    final tools = [_tool('look_up')];
    final messages = [
      asked,
      _message('assistant', 'Let me look.', row: 2, tools: tools),
    ];
    final kept = turn('Let me look. It is.', finished: true, tools: tools);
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

  test('the lines of an edit that its stored row only names stay', () {
    const lines = '--- a//srv/tides.md\n+++ b//srv/tides.md\n@@ -1 +1 @@\n-4\n+5\n';
    ChatStatusUpdate write(ChatStatusItem edit) => ChatStatusUpdate(
      action: 'hermes_tool_write_file',
      description: 'write_file',
      done: true,
      items: [edit],
    );
    final named = write(hermesChangedPathsItem(['/srv/tides.md']));
    for (final finished in [false, true]) {
      final joined = joinHermesKeptTurns(
        [
          asked,
          _message('assistant', 'Done.', row: 2, tools: [named]),
        ],
        [
          turn(
            'Done.',
            finished: finished,
            tools: [write(hermesInlineDiffItem(lines))],
          ),
        ],
      );
      final file = hermesChangedFiles(
        joined.messages.expand((message) => message.statusHistory),
      ).single;
      check(
        because: 'finished: $finished',
        (file.added, file.removed),
      ).equals((1, 1));
    }
  });
}
