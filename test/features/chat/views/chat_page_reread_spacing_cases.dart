part of 'chat_page_answer_end_test.dart';

typedef _Step = ({String? thought, String words, String? tool});

/// A Hermes answer is one message while it is written here, and a message for each step
/// once the chat is read again. It is the same answer, so nothing of it moves.
void _readAgainMovesNothing() {
  // As [_Gateway.info] names the question.
  const asked = {
    'id': 1,
    'role': 'user',
    'content': 'markLaterx and tomorrow?',
  };
  const words = 'mark1x I look at the tide table.';
  const end = 'mark9x High water is at six.';
  Map<String, Object?> argumentsOf(String tool) => tool == 'desktop_preview'
      ? const {'action': 'open', 'url': 'https://tides.example'}
      : const {};
  Map<String, Object?> resultOf(String tool) => tool == 'desktop_preview'
      ? const {'success': true, 'url': 'https://tides.example'}
      : const {'output': 'lamp'};
  Map<String, Object?> changedBy(String tool) => {
    if (tool == 'write_file')
      'inline_diff':
          '--- a/tides.txt\n+++ b/tides.txt\n@@ -1 +1 @@\n-five\n+six',
  };
  for (final (what, steps) in <(String, List<_Step>)>[
    (
      'a tool, then words',
      [
        (thought: null, words: '', tool: 'read_file'),
        (thought: null, words: end, tool: null),
      ],
    ),
    (
      'words, a tool, words',
      [
        (thought: null, words: words, tool: 'read_file'),
        (thought: null, words: end, tool: null),
      ],
    ),
    (
      'several tools',
      [
        (thought: null, words: '', tool: 'read_file'),
        (thought: null, words: '', tool: 'search_files'),
        (thought: null, words: words, tool: 'terminal'),
        (thought: null, words: '', tool: 'read_file'),
        (thought: null, words: end, tool: null),
      ],
    ),
    (
      'words of every kind between tools',
      [
        (
          thought: null,
          words: '$words\n\n- mark2x bell\n- mark3x buoy',
          tool: 'read_file',
        ),
        (
          thought: null,
          words: '## mark4x Harbour\n\n```\nmark5x\n```',
          tool: 'terminal',
        ),
        (
          thought: null,
          words: '## mark6x Pier\n\n> mark7x said',
          tool: 'terminal',
        ),
        (thought: null, words: end, tool: null),
      ],
    ),
    (
      'a heading of each level begins a step',
      [
        (thought: null, words: words, tool: 'read_file'),
        for (var level = 1; level <= 6; level++)
          (
            thought: null,
            words: '${'#' * level} mark${level}hx Pier\n\nmark${level}x It is lit.',
            tool: 'read_file',
          ),
        (thought: null, words: end, tool: null),
      ],
    ),
    (
      'a heading after a thought, a heading and a rule',
      [
        (thought: 'Where?', words: '# mark1hx Pier', tool: 'read_file'),
        (thought: 'Here.', words: '### mark2hx Lamps\n\n---', tool: 'terminal'),
        (thought: null, words: '## mark3hx Bell\n\nmark4x Rings.', tool: 'terminal'),
        (thought: null, words: '---\n\n$end', tool: null),
      ],
    ),
    (
      'a thought before the tool',
      [
        (thought: 'Where is the table?', words: '', tool: 'read_file'),
        (thought: null, words: end, tool: null),
      ],
    ),
    (
      'a thought before every step',
      [
        (thought: 'Where is the table?', words: words, tool: 'read_file'),
        (thought: 'Is it the right one?', words: '', tool: 'terminal'),
        (thought: 'It is.', words: end, tool: null),
      ],
    ),
    (
      'a page it wanted to show, and a file it changed',
      [
        (thought: null, words: words, tool: 'desktop_preview'),
        (thought: null, words: 'mark2x I note it.', tool: 'write_file'),
        (thought: null, words: end, tool: null),
      ],
    ),
  ]) {
    testWidgets('read again, an answer of Hermes moves nothing: $what', (
      tester,
    ) async {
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
      void open(List<Map<String, Object?>> rows) {
        // Read again, a question has the time it had: the line over it shows it.
        final at =
            app.read(chatMessagesProvider).firstOrNull?.timestamp ??
            DateTime.now();
        app
            .read(activeConversationProvider.notifier)
            .set(
              markNativeHermesConversation(
                Conversation(
                  id: 'local:hermes_tides',
                  title: 'Tides',
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                  messages: [
                    for (final message in hermesMessagesToChatMessages(
                      rows,
                      modelId: hermesSyntheticModel().id,
                    ))
                      message.copyWith(
                        timestamp: at,
                        metadata: {
                          ...?message.metadata,
                          'modelName': 'Hermes Agent',
                        },
                      ),
                  ],
                  metadata: const {'hermesSessionId': 'tides'},
                ),
              ),
            );
      }

      final rows = [
        asked,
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
                    'arguments': jsonEncode(argumentsOf(tool)),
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
              'content': jsonEncode(resultOf(tool)),
              ...changedBy(tool),
            },
        ],
      ];
      try {
        open(const []);
        await _settle(tester);
        await gateway.service.readQueue('tides');
        await _settle(tester);
        gateway
          ..info('theirs', 'queued', running: false)
          ..event('message.start', const {})
          ..info('theirs', 'started', running: true);
        await _settle(tester);
        for (final (n, step) in steps.indexed) {
          if (step.thought case final thought?) {
            gateway.event('reasoning.delta', {'text': thought});
          }
          if (step.words.isNotEmpty) {
            gateway.event('message.delta', {
              'text':
                  '${steps.take(n).any((it) => it.tool != null) ? '\n\n' : ''}${step.words}',
            });
          }
          if (step.tool case final tool?) {
            final call = {
              'tool_id': 'call_$n',
              'name': tool,
              'args': argumentsOf(tool),
            };
            gateway
              ..event('tool.start', call)
              ..event('tool.complete', {
                ...call,
                'result': resultOf(tool),
                ...changedBy(tool),
              });
          }
          await _settle(tester);
        }
        gateway
          ..event('message.complete', {'text': steps.last.words})
          ..event('session.info', const {
            'running': false,
            'pending': <Object?>[],
          });
        await _settle(tester);
        check(app.read(chatMessagesProvider)).length.equals(2);
        final before = _places(tester);
        check(before.map((it) => it.$1))
            .contains('mark9x High water is at six.');
        if (steps.any((step) => step.tool == 'write_file')) {
          check(before.map((it) => it.$1))
            ..contains(AppLocalizationsEn().hermesChangedFiles(1))
            ..contains(AppLocalizationsEn().hermesWantedToShow);
        }
        open(rows);
        await _settle(tester);
        check(app.read(chatMessagesProvider)).length.equals(steps.length + 1);
        check(_places(tester)).deepEquals(before);
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }

  for (final (silent, atTop, hasMore) in [
    (false, false, true),
    (true, false, true),
    // Where the older page is asked for.
    (false, true, true),
    (true, true, true),
    (false, true, false),
  ]) {
    testWidgets(
      'an older page above the steps of an answer moves none of them: '
      '${silent ? 'steps without words' : 'words in each'}, '
      '${atTop ? 'from the top of what was there' : 'further down'}'
      '${hasMore ? '' : ', and it is the last'}',
      (tester) async {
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
        final all = [
          for (final message in hermesMessagesToChatMessages([
            asked,
            for (var n = 0; n < 40; n++) ...[
              {
                'id': 2 * n + 2,
                'role': 'assistant',
                'content': silent && n > 15 && n < 24
                    ? ''
                    : '## mark${n}hx Step\n\nmark${n}x I look at the table.',
                'reasoning': 'Thought $n.',
                'tool_calls': [
                  {
                    'id': 'call_$n',
                    'function': {'name': 'read_file', 'arguments': '{}'},
                  },
                ],
              },
              {
                'id': 2 * n + 3,
                'role': 'tool',
                'tool_call_id': 'call_$n',
                'tool_name': 'read_file',
                'content': '{"output": "lamp"}',
              },
            ],
            {'id': 90, 'role': 'assistant', 'content': end},
          ], modelId: hermesSyntheticModel().id))
            message.copyWith(timestamp: DateTime.now()),
        ];
        void open(List<ChatMessage> messages) => app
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
        void pages({required bool hasOlder}) => app
            .read(hermesTranscriptPagingProvider.notifier)
            .set(
              HermesTranscriptPagingState(
                sessionId: 'tides',
                loadedRaw: const [],
                hasOlder: hasOlder,
              ),
            );
        try {
          open(all.sublist(20));
          pages(hasOlder: true);
          await _settle(tester);
          for (var i = 0; i < 12; i++) {
            await tester.drag(
              find.byType(ChatTimelineViewport),
              const Offset(0, 400),
            );
            await tester.pump(const Duration(milliseconds: 50));
          }
          check(
            find.byKey(const ValueKey('chat-show-earlier-button')).evaluate(),
          ).isNotEmpty();
          if (!atTop) {
            // The steps it joins begin above the screen.
            await tester.drag(
              find.byType(ChatTimelineViewport),
              const Offset(0, -500),
            );
          }
          await _settle(tester);
          final before = _lines(tester);
          check(before).length.isGreaterThan(4);
          pages(hasOlder: hasMore);
          open(all);
          for (var frame = 0; frame < 20; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            final now = _lines(tester);
            check(because: 'frame $frame', {
              for (final line in before.keys) line: now[line],
            }).deepEquals(before);
          }
        } finally {
          await close();
          gateway.close();
          await tester.pump(const Duration(minutes: 1));
        }
      },
    );
  }

  testWidgets('read again, an answer of Open WebUI with tools moves nothing', (
    tester,
  ) async {
    final (:app, :close) = await _open(tester);
    final chat = app.read(chatMessagesProvider.notifier);
    String tool(String id) =>
        '<details type="tool_calls" done="true" id="$id" name="tide_table" '
        'arguments="{}" result="&quot;six&quot;"><summary>Tool</summary></details>';
    ChatMessage said(String id, String role, String content) => ChatMessage(
      id: id,
      role: role,
      content: content,
      timestamp: DateTime.utc(2026, 7, 13),
      model: role == 'user' ? null : 'alpha',
    );
    try {
      chat.setMessages([
        said('q', 'user', 'markAskedx tides?'),
        said(
          'a',
          'assistant',
          '${tool('1')}\n\n$words\n\n${tool('2')}\n\n$end',
        ),
        said('b', 'assistant', '${tool('3')}\n\nmark3x It falls at noon.'),
      ]);
      await _settle(tester);
      final before = _places(tester);
      check(before.map((it) => it.$1)).contains('mark3x It falls at noon.');
      chat.setMessages(_reread(chat.state));
      await _settle(tester);
      check(_places(tester)).deepEquals(before);
    } finally {
      await close();
    }
  });
}

/// Every text of the transcript with its top, and the top of an answer's buttons.
List<(String, double)> _places(WidgetTester tester) {
  final places = <(String, double)>[];
  void visit(RenderObject node) {
    if (node is RenderParagraph && node.hasSize) {
      places.add((
        node.text.toPlainText(),
        node.localToGlobal(Offset.zero).dy.roundToDouble(),
      ));
    }
    node.visitChildrenForSemantics(visit);
  }

  visit(find.byType(ChatTimelineViewport).evaluate().single.renderObject!);
  return places;
}
