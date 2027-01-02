part of 'chat_page_answer_end_test.dart';

// As [_Gateway.info] names the question.
const _asked = {'id': 1, 'role': 'user', 'content': 'markLaterx and tomorrow?'};

Map<String, Object?> _argumentsOf(String tool) => tool == 'desktop_preview'
    ? const {'action': 'open', 'url': 'https://tides.example'}
    : const {};
Map<String, Object?> _resultOf(String tool) => tool == 'desktop_preview'
    ? const {'success': true, 'url': 'https://tides.example'}
    : const {'output': 'lamp'};
Map<String, Object?> _changedBy(String tool) => {
  if (tool == 'write_file')
    'inline_diff': '--- a/tides.txt\n+++ b/tides.txt\n@@ -1 +1 @@\n-five\n+six',
};

/// A chat with Hermes in which an answer of [steps] is written, and then read again.
final class _Tides {
  _Tides._(this._tester, this.steps, this._gateway, this.app, this._close);

  static Future<_Tides> open(
    WidgetTester tester,
    List<_Step> steps, {
    bool answers = true,
  }) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final gateway = _Gateway();
    final (:app, :close) = await _open(
      tester,
      realCore: true,
      model: hermesSyntheticModel(),
      more: [
        hermesApiServiceProvider.overrideWithValue(gateway.service),
        hermesConfigProvider.overrideWith(_GatewayConfig.new),
        activeHermesThoughtsShownProvider.overrideWithValue(true),
      ],
    );
    final tides = _Tides._(tester, steps, gateway, app, close).._show(const []);
    await _settle(tester);
    if (!answers) return tides;
    await gateway.service.readQueue('tides');
    await _settle(tester);
    gateway
      ..info('theirs', 'queued', running: false)
      ..event('message.start', const {})
      ..info('theirs', 'started', running: true);
    await _settle(tester);
    return tides;
  }

  final WidgetTester _tester;
  final List<_Step> steps;
  final _Gateway _gateway;
  final ProviderContainer app;
  final Future<void> Function() _close;

  List<ChatMessage> get messages => app.read(chatMessagesProvider);

  void _show(List<Map<String, Object?>> rows) => _put(_messagesOf(rows));

  List<ChatMessage> _messagesOf(List<Map<String, Object?>> rows) {
    // Read again, a question has the time it had: the line over it shows it.
    final at = messages.firstOrNull?.timestamp ?? DateTime.now();
    return [
      for (final message in hermesMessagesToChatMessages(
        rows,
        modelId: hermesSyntheticModel().id,
      ))
        message.copyWith(
          timestamp: at,
          metadata: {...?message.metadata, 'modelName': 'Hermes Agent'},
        ),
    ];
  }

  void _put(List<ChatMessage> messages) => app
      .read(activeConversationProvider.notifier)
      .set(
        markNativeHermesConversation(
          Conversation(
            id: 'local:hermes_tides',
            title: 'Tides',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            messages: messages,
            metadata: const {'hermesSessionId': 'tides'},
          ),
        ),
      );

  void readAgain() => _show(rows);

  List<Map<String, Object?>> get rows => [
    _asked,
    for (final (n, step) in steps.indexed) ...[
      {
        'id': 2 * n + 2,
        'role': 'assistant',
        'content': step.words,
        'reasoning': ?step.thought,
        if (step.tool case final tool?)
          'tool_calls': [
            {
              'id': 'call_$n',
              'function': {
                'name': tool,
                'arguments': jsonEncode(_argumentsOf(tool)),
              },
            },
          ],
      },
      if (step.tool case final tool?)
        {
          'id': 2 * n + 3,
          'role': 'tool',
          'tool_call_id': 'call_$n',
          'tool_name': tool,
          'content': jsonEncode(_resultOf(tool)),
          ..._changedBy(tool),
        },
    ],
  ];

  void think(int n) {
    if (steps[n].thought case final thought?) {
      _gateway.event('reasoning.delta', {'text': thought});
    }
  }

  void write(String words) => _gateway.event('message.delta', {'text': words});

  void use(int n) {
    final tool = steps[n].tool;
    if (tool == null) return;
    final call = {
      'tool_id': 'call_$n',
      'name': tool,
      'args': _argumentsOf(tool),
    };
    _gateway
      ..event('tool.start', call)
      ..event('tool.complete', {
        ...call,
        'result': _resultOf(tool),
        ..._changedBy(tool),
      });
  }

  /// What Hermes writes in step [n], with what it puts between two.
  String wordsOf(int n) => steps[n].words.isEmpty
      ? ''
      : '${steps.take(n).any((it) => it.tool != null) ? '\n\n' : ''}'
            '${steps[n].words}';

  void say(int n) {
    think(n);
    if (wordsOf(n) case final words when words.isNotEmpty) write(words);
    use(n);
  }

  void end() => _gateway
    ..event('message.complete', {'text': steps.last.words})
    ..event('session.info', const {'running': false, 'pending': <Object?>[]});

  Future<void> close() async {
    await _close();
    _gateway.close();
    await _tester.pump(const Duration(minutes: 1));
  }
}

/// Where each word of the answer stands, from its first word on.
Map<String, Offset> _wordPlaces(WidgetTester tester) {
  final places = <String, Offset>{};
  void visit(RenderObject node) {
    if (node is RenderParagraph && node.hasSize) {
      final text = node.text.toPlainText();
      for (final word in RegExp(r'word\d+w').allMatches(text)) {
        final box = node
            .getBoxesForSelection(
              TextSelection(baseOffset: word.start, extentOffset: word.end),
            )
            .firstOrNull;
        if (box == null) continue;
        places[word[0]!] = node.localToGlobal(Offset(box.left, box.top));
      }
    }
    node.visitChildrenForSemantics(visit);
  }

  visit(find.byType(ChatTimelineViewport).evaluate().single.renderObject!);
  final first = places['word0w'] ?? Offset.zero;
  return {
    for (final MapEntry(:key, value: at) in places.entries)
      key: Offset(
        (at.dx - first.dx).roundToDouble(),
        (at.dy - first.dy).roundToDouble(),
      ),
  };
}

void _stepsOfAnAnswer() {
  var counted = 0;
  String words(int count) =>
      [for (var i = 0; i < count; i++) 'word${counted++}w'].join(' ');
  final five = <_Step>[
    (
      thought: 'Where?',
      words: '- ${words(9)}\n- ${words(4)}',
      tool: 'read_file',
    ),
    (thought: null, words: '- ${words(12)}\n- ${words(3)}', tool: 'terminal'),
    (thought: null, words: '## ${words(2)}\n\n${words(14)}', tool: 'terminal'),
    (
      thought: 'Here.',
      words: '```\n${words(3)}\n```\n\n${words(8)}',
      tool: 'read_file',
    ),
    (thought: null, words: '${words(20)}\n\n1. ${words(6)}', tool: null),
  ];

  for (final reduceMotion in [false, true])
    testWidgets(
      'as a step of an answer ends, no word that stands moves, and the '
      'next ones ${reduceMotion ? 'are there at once' : 'come in as they did'}',
      (tester) async {
        if (reduceMotion) {
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(disableAnimations: true);
          addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
          );
        }
        final tides = await _Tides.open(tester, five);
        final stands = <String, Offset>{};
        // The words whose first frame had them whole.
        final atOnce = <String>{};
        var frames = 0;
        Future<void> film(int count) async {
          for (var i = 0; i < count; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            frames++;
            final now = _wordPlaces(tester);
            for (final MapEntry(:key, :value) in stands.entries) {
              check(because: 'frame $frames, $key', now[key]).equals(value);
            }
            atOnce.addAll(
              now.keys
                  .where((word) => !stands.containsKey(word))
                  .toSet()
                  .difference(_comingIn(tester)),
            );
            stands.addAll(now);
          }
        }

        try {
          for (var n = 0; n < five.length; n++) {
            tides.think(n);
            // Words can come in the frame that their step begins in.
            if (n.isEven) await film(6);
            for (final part in tides.wordsOf(n).split(RegExp(r'(?<= )'))) {
              tides.write(part);
              await film(2);
            }
            tides.use(n);
            if (n.isOdd) await film(4);
          }
          await film(60);
          tides.end();
          await film(90);
          check(stands).length.equals(counted);
          check(atOnce).length.equals(reduceMotion ? counted : 0);
          tides.readAgain();
          await film(30);
        } finally {
          await tides.close();
        }
      },
    );

  testWidgets('a part of an answer in steps is selected across them, and not '
      'while it is written', (tester) async {
    final tides = await _Tides.open(tester, five);
    final areas = find.descendant(
      of: find.byType(ChatTimelineViewport),
      matching: find.byType(SelectionArea),
    );
    try {
      for (var n = 0; n < five.length; n++) {
        tides.say(n);
        await _settle(tester);
        check(find.byType(AnswerSelectionArea).evaluate()).isEmpty();
      }
      tides.end();
      await _settle(tester);
      final answer = find.byType(AnswerSelectionArea);
      check(answer.evaluate()).length.equals(1);
      check(areas.evaluate()).isNotEmpty();
      String? selected;
      final region = find.descendant(
        of: answer,
        matching: find.byType(SelectableRegion),
      );
      check(region.evaluate()).length.equals(1);
      final state = tester.state<SelectableRegionState>(region);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            selected = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      state.selectAll(SelectionChangedCause.toolbar);
      await tester.pump();
      state.copySelection(SelectionChangedCause.toolbar);
      await tester.pump();
      // A code block is selected by itself.
      final code = RegExp(r'word\d+w')
          .allMatches(five[3].words.split('```')[1])
          .map((word) => word[0]);
      check([
        for (var word = 0; word < counted; word++)
          if (!selected!.contains('word${word}w')) 'word${word}w',
      ]).deepEquals(code);
    } finally {
      await tides.close();
    }
  });

  testWidgets('a link of a stored step leads somewhere once an older page has '
      'its address', (tester) async {
    final tides = await _Tides.open(tester, const [
      (
        thought: null,
        words: '[t]: https://tides.example\n\nmark1x I look.',
        tool: 'read_file',
      ),
      (thought: null, words: 'mark2x It is lit.', tool: 'read_file'),
      (thought: null, words: 'mark3x See [the table][t].', tool: null),
    ], answers: false);
    bool has(String words) =>
        _places(tester).any((text) => text.$1.contains(words));
    try {
      // The rows that are there stay the messages they are.
      final all = tides._messagesOf(tides.rows);
      tides._put([all.first, ...all.skip(2)]);
      await _settle(tester);
      check(has('See [the table][t].')).isTrue();
      tides._put(all);
      await _settle(tester);
      check(has('See the table.')).isTrue();
    } finally {
      await tides.close();
    }
  });

  for (final (what, words) in const [
    ('named', ['word1w The mark is ', '@@@VIZ-START', ' here.']),
    (
      'that is one',
      [
        '\n\n',
        '@@@',
        'VIZ-ST',
        'ART\n',
        '<svg>\n',
        '</svg>\n@@@VIZ-END\n\nword1w',
      ],
    ),
  ])
    testWidgets('the marker of a drawing $what leaves the words that stand', (
      tester,
    ) async {
      final tides = await _Tides.open(tester, const []);
      String shown() => _places(tester).map((text) => text.$1).join('\n');
      try {
        tides.write('word0w Before. ');
        await _settle(tester);
        for (final part in words) {
          tides.write(part);
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(shown()).contains('word0w Before.');
            if (what != 'named') {
              check(shown()).not((it) => it.contains('@@@'));
            }
          }
        }
        await _settle(tester);
        check(shown()).contains('word1w');
        if (what == 'named') check(shown()).contains('@@@VIZ-START here.');
      } finally {
        await tides.close();
      }
    });

  testWidgets('code left open in a step cuts no address in the next one', (
    tester,
  ) async {
    final tides = await _Tides.open(tester, const [
      (thought: null, words: '```text\nword0w', tool: 'read_file'),
      (
        thought: null,
        words: 'See [the table](https://tides.example/a/long/address/table).',
        tool: null,
      ),
    ]);
    try {
      tides.say(0);
      await _settle(tester);
      tides.say(1);
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        final drawn = tester
            .widgetList<StreamingMarkdownWidget>(
              find.byType(StreamingMarkdownWidget),
            )
            .last
            .content;
        check(drawn).not((it) => it.contains(RegExp(r'\]\([^)]*$')));
      }
      check(find.textContaining('the table', findRichText: true).evaluate())
          .isNotEmpty();
    } finally {
      await tides.close();
    }
  });
}

/// The words that are not drawn at their full strength yet.
Set<String> _comingIn(WidgetTester tester) {
  final words = <String>{};
  for (final fades in tester.renderObjectList<RenderFadingWords>(
    find.byType(FadingWords),
  )) {
    final texts = <String>[];
    void visit(RenderObject node) {
      if (node is RenderParagraph) {
        texts.add(node.text.toPlainText(includeSemanticsLabels: false));
      } else {
        node.visitChildren(visit);
      }
    }

    fades.visitChildren(visit);
    for (final (index, text) in texts.indexed) {
      for (final word in RegExp(r'word\d+w').allMatches(text)) {
        if (fades.strengthAt(index, word.start) < 1) words.add(word[0]!);
      }
    }
  }
  return words;
}
