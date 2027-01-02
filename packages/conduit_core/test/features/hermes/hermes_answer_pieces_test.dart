import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show kHermesModelIdPrefix;
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show HermesRunRegistry;
import 'package:conduit_core/features/hermes/services/hermes_answer_pieces.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_stream_parser.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

const _session = 'local:hermes_tides';

ChatMessage _row(
  String content, {
  String id = 'a',
  List<int> steps = const [],
  List<HermesThought> thoughts = const [],
  bool streaming = false,
  String? model,
}) => ChatMessage(
  id: id,
  role: 'assistant',
  content: content,
  timestamp: DateTime.utc(2026),
  model: model,
  isStreaming: streaming,
  metadata: withHermesSteps(withHermesThoughts(null, thoughts), steps),
);

/// [steps] as one message, as they are written, or as one each, as Hermes
/// stores them.
ChatMessage _fresh(List<String> steps) {
  final text = StringBuffer();
  final ends = <int>[];
  for (final step in steps) {
    if (text.isNotEmpty) {
      ends.add(text.length);
      text.write('\n\n');
    }
    text.write(step);
  }
  return _row('$text', steps: ends);
}

List<ChatMessage> _read(List<String> steps) => hermesMessagesToChatMessages([
  for (final (index, step) in steps.indexed)
    {'id': index + 1, 'role': 'assistant', 'content': step},
]);

List<String> _pieces(
  List<ChatMessage> rows, {
  String? chatId = _session,
  bool shown = true,
}) => [
  for (final row in HermesAnswerPieces().of(rows, chatId: chatId, shown: shown))
    ..._sources(row),
];

List<String> _sources(List<HermesAnswerPiece> pieces) => [
  for (final piece in pieces) piece.source(),
];

/// Where the first definition of [name] in [text] leads.
String? _leadsTo(String name, String text) =>
    RegExp('^ *\\[$name\\]: (\\S+)', multiLine: true).firstMatch(text)?[1];

const _kinds = {
  'words': 'The tide turns at six.',
  'a heading': '## Tides',
  'bullets': '- low at five\n- high at noon',
  'numbers': '1. low\n2. high',
  'numbers from three': '3. low\n4. high',
  'an indented line': '    low at five',
  'code': '```dart\nfinal tide = 5;\n```',
  'code left open': '```dart\nfinal tide = 5;',
  'a formula left open': '\$\$\nh = 5',
  'a section left open': '<details>\n<summary>Tides</summary>\n\nLow.',
  'a table': '| Tide | Time |\n| --- | --- |\n| low | 5 |',
  'a quote': '> The boats wait.',
  'a rule': '---',
  'a picture': '![Harbour](https://harbour.example/a.png)',
  'a link by name': 'See [the table][t] and its note.[^n]',
  'what it names':
      '[t]: https://tides.example\n[^n]: Checked at noon.\n\nDone.',
};

void main() {
  group('an answer is drawn in the same pieces as it was written and as it is '
      'read again:', () {
    for (final MapEntry(key: first, value: above) in _kinds.entries) {
      test('$first, then any other', () {
        for (final MapEntry(key: second, value: below) in _kinds.entries) {
          for (final steps in [
            [above, below],
            [above, 'Between.', below],
          ]) {
            final fresh = _pieces([_fresh(steps)]);
            check(because: second, fresh).deepEquals(_pieces(_read(steps)));
            check(because: second, fresh).length.equals(steps.length);
          }
        }
      });
    }

    test('steps without words, and ones with a thought', () {
      // Thought, a tool, thought, words; then a tool without words, and words.
      final fresh = _row(
        'Low at five.\n\nHigh at noon.',
        thoughts: const [
          (at: 0, text: 'Read the table.'),
          (at: 12, text: 'And the other.'),
        ],
        steps: const [12],
      );
      final read = [
        _row(
          'Low at five.',
          thoughts: const [(at: 0, text: 'Read the table.')],
        ),
        _row(''),
        _row(
          'High at noon.',
          thoughts: const [(at: 0, text: 'And the other.')],
        ),
      ];
      for (final shown in [true, false]) {
        check(_pieces([fresh], shown: shown))
          ..deepEquals(_pieces(read, shown: shown))
          ..length.equals(2);
      }
      check(
        _pieces([fresh])[1],
      ).matchesPattern(RegExp(r'<details[\s\S]*other[\s\S]*High at noon\.$'));
    });
  });

  group('a definition', () {
    test('counts for the steps above and below its own, the first of a name '
        'first', () {
      const steps = [
        'See [the table][t].',
        '[T]: https://first.example "Tides"\n\nIt is in [t].',
        '[t]: https://second.example\n\nAgain in [t], ![a][t].',
        'Nothing here.',
      ];
      const first = '[T]: https://first.example "Tides"\n\n';
      check(_pieces([_fresh(steps)])).deepEquals([
        '$first${steps[0]}',
        steps[1],
        '$first${steps[2]}',
        steps[3],
      ]);
    });

    test('of a footnote is its own where a step has one, and takes along what '
        'it names itself', () {
      const steps = [
        'Low.[^1] High.[^b]',
        '[^1]: By the harbour.\n\nNoon.[^1]',
        '[^b]: See [the table][t].\n    And [^c].\n\n[^c]: Checked.\n\n'
            '> [t]: https://tides.example',
      ];
      check(_pieces([_fresh(steps)])).deepEquals([
        '[t]: https://tides.example\n\n'
            '[^1]: By the harbour.\n\n'
            '[^b]: See [the table][t].\n    And [^c].\n\n'
            '[^c]: Checked.\n\n'
            '${steps[0]}',
        steps[1],
        steps[2],
      ]);
    });

    test('of a footnote with several lines comes once, when it is over', () {
      const text =
          'Low.[^n]\n\n[^n]: First line\n    of it.\n\n    And more.\n\n'
          'Then\n\ndone.';
      final pieces = HermesAnswerPieces();
      final seen = <String>[];
      for (var end = 20; end <= text.length; end++) {
        final first = pieces
            .of(
              [
                _row(text.substring(0, end), steps: const [8], streaming: true),
              ],
              chatId: _session,
              shown: true,
            )
            .single
            .first
            .source();
        if (seen.lastOrNull != first) seen.add(first);
      }
      check(seen).deepEquals([
        'Low.[^n]',
        '[^n]: First line\n    of it.\n\n    And more.\n\nLow.[^n]',
      ]);
    });

    test('in code is none', () {
      const steps = ['See [t].', '```\n[t]: https://tides.example\n```'];
      check(_pieces([_fresh(steps)])).deepEquals(steps);
    });

    test('named in many steps makes no answer many times as long', () {
      final steps = [
        '[t]: https://tides.example/${'a' * 5000}',
        for (var step = 0; step < 300; step++) 'Step $step, [t].',
      ];
      check(_pieces([_fresh(steps)]).join().length).isLessThan(120000);
    });

    test(
      'in a footnote brought to a step gives way to the first of its name',
      () {
        for (final own in [true, false]) {
          final named = _pieces([
            _fresh([
              if (!own) '[n]: https://right.example',
              '${own ? '[n]: https://right.example\n\n' : ''}'
                  'See [the table][n].[^1]',
              '[^1]: A note.\n\n    [n]: https://other.example',
            ]),
          ]).singleWhere((piece) => piece.contains('See'));
          check(because: '$own', named).contains('A note.');
          check(
            because: '$own',
            _leadsTo('n', named),
          ).equals('https://right.example');
        }
      },
    );

    test(
      'that is too long to bring to each step gives way to no later one',
      () {
        final address = 'https://tides.example/${'a' * 90000}';
        final texts = [
          '[t]: $address\n\nSee [t].',
          for (var step = 0; step < 400; step++) 'In [t].\n\n[t]: /$step',
        ];
        final pieces = _pieces([_fresh(texts)]);
        check(pieces.join().length).isLessThan(4 * texts.join().length);
        for (final piece in pieces) {
          check([address, 'about:blank']).contains(_leadsTo('t', piece)!);
        }
      },
    );

    test(
      'is looked for in time that grows with the text, be there formulas',
      () {
        for (final part in [r'\[', r'\[ x_1 \] ', '[', r'[\[', '[a ']) {
          final watch = Stopwatch()..start();
          _pieces([
            _fresh(['See [t].', part * 20000, '[t]: https://tides.example']),
          ]);
          check(
            because: part,
            watch.elapsed,
          ).isLessThan(const Duration(seconds: 2));
        }
      },
    );

    test('still being written counts once its line is there', () {
      final pieces = HermesAnswerPieces();
      List<String> of(ChatMessage row) =>
          _sources(pieces.of([row], chatId: _session, shown: true).single);
      const text = 'See [t].\n\n[t]: https://tides.example';
      for (var end = 24; end <= text.length; end++) {
        check(
          of(_row(text.substring(0, end), steps: const [8], streaming: true))
              .first,
        ).equals('See [t].');
      }
      check(of(_row('$text\n', steps: const [8], streaming: true)).first)
          .equals('[t]: https://tides.example\n\nSee [t].');
      check(of(_row(text, steps: const [8])).first)
          .equals('[t]: https://tides.example\n\nSee [t].');
    });
  });

  test(
    'while an answer is written its earlier pieces stay, and each is what it '
    'would be made anew',
    () {
      final whole = _fresh([..._kinds.values]);
      final ends = hermesStepsOf(whole.metadata);
      final thoughts = [
        for (final end in ends) (at: end, text: 'Thought $end.'),
      ];
      final pieces = HermesAnswerPieces();
      var metadata = <String, dynamic>{};
      var before = const <String>[];
      for (var length = 1; length <= whole.content.length; length++) {
        if (ends.contains(length - 1)) {
          metadata = withHermesSteps(metadata, ends.where((at) => at < length));
          metadata = withHermesThoughts(
            metadata,
            thoughts.where((thought) => thought.at < length),
          );
        }
        final row = _row(
          whole.content.substring(0, length),
          streaming: true,
        ).copyWith(metadata: metadata);
        final now = _sources(
          pieces.of([row], chatId: _session, shown: true).single,
        );
        check(because: 'at $length', now).deepEquals(_pieces([row]));
        check(
          because: 'at $length',
          now.length,
        ).isGreaterOrEqual(before.length);
        // What an earlier one names can come later, and draws nothing itself.
        for (var index = 0; index < before.length - 1; index++) {
          check(
            because: 'at $length',
            now[index].replaceAll(RegExp(r'(\[t\]|\[\^n\]): .*\n\n'), ''),
          ).equals(
            before[index].replaceAll(RegExp(r'(\[t\]|\[\^n\]): .*\n\n'), ''),
          );
        }
        before = now;
      }
      check(before).length.equals(_kinds.length);
    },
  );

  test('only the last of many steps is made again as it grows', () {
    const many = 200;
    final steps = [
      for (var step = 0; step < many; step++)
        'Step $step, see [the table][t].\n\n- low\n- high',
      '[t]: https://tides.example\n\nDone',
    ];
    final whole = _fresh(steps);
    final pieces = HermesAnswerPieces();
    List<HermesAnswerPiece> of(String text) => pieces
        .of(
          [whole.copyWith(content: text, isStreaming: true)],
          chatId: _session,
          shown: true,
        )
        .single;
    final before = of(whole.content);
    final after = of('${whole.content}, all of it.');
    check(after.last.text).endsWith('all of it.');
    for (var step = 0; step < many; step++) {
      check(identical(before[step], after[step])).isTrue();
    }
  });

  test('the pieces say what the whole text says, definitions once', () {
    final steps = [..._kinds.values.map((kind) => kind.trim())];
    final message = _fresh(steps);
    final pieces = HermesAnswerPieces()
        .of([message], chatId: _session, shown: true)
        .single;
    check(pieces.map((piece) => piece.text).join('\n\n')).equals(
      answerWithThoughts(
        message.content,
        shown: true,
        chatId: _session,
        model: null,
      ),
    );
  });

  test('a place without a blank line in the text is none', () {
    for (final (text, at) in [
      ('The tide turns.', 4),
      ('The tide\nturns.', 8),
      ('The tide turns.', 15),
      ('The tide turns.', 99),
      ('\n\nThe tide turns.', 2),
    ]) {
      check(
        because: text,
        _pieces([
          _row(text, steps: [at]),
        ]),
      ).deepEquals([text.trim()]);
    }
  });

  test('a text that changes at its start while it is written is read anew', () {
    final pieces = HermesAnswerPieces();
    String of(String text) => _sources(
      pieces
          .of([_row(text, streaming: true)], chatId: _session, shown: true)
          .single,
    ).single;
    check(of('\n\nLow')).equals('Low');
    check(of('Low at five.')).equals('Low at five.');
  });

  test(
    'an end that corrects the text leaves the steps that are still there',
    () {
      final message = _fresh([
        'Low at five.',
        'High at noon.',
        'Boats at two.',
      ]);
      for (final (corrected, pieces) in [
        (
          'Low at five.\n\nHigh at noon.\n\nBoats at three.',
          ['Low at five.', 'High at noon.', 'Boats at three.'],
        ),
        (
          'Low at six, as it says.\n\nHigh at noon.\n\nBoats at two.',
          ['Low at six, as it says.', 'High at noon.', 'Boats at two.'],
        ),
        ('None today.', ['None today.']),
        ('', <String>[]),
      ]) {
        check(
          because: corrected,
          _pieces([withCorrectedText(message, corrected)]),
        ).deepEquals(pieces);
      }
    },
  );

  test('an answer in any other chat stays one text', () {
    final answer = _fresh(['See [t].', '[t]: https://tides.example']);
    for (final (chat, model) in [
      // Hermes behind Open WebUI, and asked from one of its chats.
      ('chat-1', 'hermes-agent'),
      ('chat-1', '${kHermesModelIdPrefix}agent'),
      ('librechat-1', 'demo-large'),
      ('local:direct-1', 'demo-large'),
      (null, 'demo-large'),
    ]) {
      check(
        because: '$chat, $model',
        _pieces([answer.copyWith(model: model)], chatId: chat),
      ).deepEquals([answer.content]);
    }
  });

  group('where a step ends is kept as Hermes says it over its API,', () {
    /// The message that [events] leave, and what the page has of it after each.
    Future<(ChatMessage, List<List<String>>)> answer(
      Stream<HermesRunEvent> events,
    ) async {
      var message = _row('', streaming: true);
      final pieces = HermesAnswerPieces();
      final seen = <List<String>>[];
      void look() => seen.add(
        _sources(pieces.of([message], chatId: _session, shown: true).single),
      );
      await dispatchHermesTurn(
        startTurn: (_) async =>
            HermesResponseStream(sessionId: 'tides', events: events),
        sensitiveValues: const [],
        registry: HermesRunRegistry(),
        assistantMessageId: 'a',
        appendContent: (text) {
          message = message.copyWith(content: message.content + text);
          look();
        },
        replaceContent: (text) {
          message = withCorrectedText(message, text);
          look();
        },
        appendStatus: (_) {},
        updateMessage: (update) {
          message = update(message);
          look();
        },
        finishStreaming: () => message = message.copyWith(isStreaming: false),
        completeStreamingUi: () {},
      );
      return (message, seen);
    }

    Stream<List<int>> sse(List<Map<String, Object?>> events, {String? key}) =>
        Stream.fromIterable([
          for (final event in events)
            utf8.encode(
              '${key == null ? '' : 'event: ${event[key]}\n'}'
              'data: ${jsonEncode(event)}\n\n',
            ),
        ]);

    const list = ['Found:\n\n- low\n- high', '- boats\n- buoys', 'Done.'];

    test('a run', () async {
      Map<String, Object?> tool(String state) => {
        'event': 'tool.$state',
        'tool': 'tide_table',
      };
      final events = [
        {'event': 'message.delta', 'delta': 'Found:\n\n- low'},
        {'event': 'message.delta', 'delta': '\n- high'},
        tool('started'),
        tool('completed'),
        // One without words before it.
        tool('started'),
        tool('completed'),
        {'event': 'message.delta', 'delta': '\n\n- boats'},
        {'event': 'message.delta', 'delta': '\n- buoys'},
        tool('started'),
        tool('completed'),
        {'event': 'message.delta', 'delta': '\n\nDone.'},
      ];
      final (message, seen) = await answer(
        parseHermesRunStream(
          sse([
            ...events,
            {'event': 'run.completed', 'output': list.join('\n\n')},
          ]),
        ),
      );
      check(message.content).equals(list.join('\n\n'));
      check(_pieces([message])).deepEquals(list);
      // No words stood in one piece first and then in another.
      for (final pieces in seen) {
        check(
          pieces.skip(1).every((it) => list.any((step) => step.startsWith(it))),
        ).isTrue();
        check(pieces.firstOrNull ?? '')
            .which((it) => it.not((it) => it.contains('boats')));
      }
    });

    test('a response', () async {
      Map<String, Object?> tool(String state) => {
        'type': 'response.output_item.$state',
        'output_index': 1,
        'item': {
          'id': 'fc_1',
          'type': 'function_call',
          'status': state == 'done' ? 'completed' : 'in_progress',
          'name': 'tide_table',
          'call_id': 'call_1',
          'arguments': '{}',
        },
      };
      Map<String, Object?> words(String delta) => {
        'type': 'response.output_text.delta',
        'item_id': 'msg_1',
        'output_index': 0,
        'content_index': 0,
        'delta': delta,
      };
      final (message, _) = await answer(
        parseHermesResponseStream(
          sse([
            words(list[0]),
            tool('added'),
            tool('done'),
            words('\n\n${list[1]}'),
            tool('added'),
            tool('done'),
            words('\n\n${list[2]}'),
            {
              'type': 'response.completed',
              'response': {
                'id': 'resp_1',
                'object': 'response',
                'created_at': 1,
                'model': 'hermes-agent',
                'status': 'completed',
                'output': <Object?>[],
              },
            },
          ], key: 'type'),
        ),
      );
      check(message.content).equals(list.join('\n\n'));
      check(_pieces([message])).deepEquals(list);
    });

    test('and a last step that did not stream', () async {
      final (message, _) = await answer(
        Stream.fromIterable(const [
          HermesTokenDelta('Found.'),
          HermesToolProgress(toolName: 'tide_table', done: true),
          HermesFinalOutput('Found.\n\nDone.'),
          HermesRunDone(),
        ]),
      );
      check(_pieces([message])).deepEquals(['Found.', 'Done.']);
    });

    test("not by another agent's tool, nor by one that still runs", () async {
      for (final tool in const [
        HermesToolProgress(toolName: 'tide_table', done: true, subagent: true),
        HermesToolProgress(toolName: 'tide_table', done: false),
      ]) {
        final (message, _) = await answer(
          Stream.fromIterable([
            const HermesTokenDelta('Found.'),
            tool,
            const HermesTokenDelta('\n\nDone.'),
            const HermesRunDone(),
          ]),
        );
        check(_pieces([message])).deepEquals(['Found.\n\nDone.']);
      }
    });
  });

  test('the rows of an answer read for a waiting message keep their steps', () {
    final (:content, :thoughts, :ends) = joinHermesSteps(
      _read(['- low', '', '- high']),
    );
    check(thoughts).isEmpty();
    check(_pieces([_row(content, steps: ends)]))
        .deepEquals(['- low', '- high']);
  });
}
