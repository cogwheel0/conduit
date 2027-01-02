part of 'chat_page_answer_end_test.dart';

typedef _Step = ({String? thought, String words, String? tool});

/// A Hermes answer is one message while it is written here, and a message for each step
/// once the chat is read again. It is the same answer, so nothing of it moves.
void _readAgainMovesNothing() {
  const words = 'mark1x I look at the tide table.';
  const end = 'mark9x High water is at six.';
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
    for (final (what, above, below) in const [
      ('a list after a list', '- mark2x bell\n- buoy', '- mark3x lamp\n- pier'),
      (
        'numbers after numbers',
        '1. mark2x bell\n2. buoy',
        '1. mark3x lamp\n2. pier',
      ),
      (
        'numbers that go on',
        '1. mark2x bell\n2. buoy',
        '3. mark3x lamp\n4. pier',
      ),
      ('a list after numbers', '1. mark2x bell\n2. buoy', '- mark3x lamp'),
      (
        'a table after a table',
        '| mark2x | b |\n|---|---|\n| 1 | 2 |',
        '| mark3x | d |\n|---|---|\n| 3 | 4 |',
      ),
      ('a quote after a quote', '> mark2x said', '> mark3x asked'),
      ('code left open', '```\nmark2x bell', 'mark3x After it.'),
      (
        'a section left open',
        '<details>\n<summary>mark2x</summary>\n\nbell',
        'mark3x After it.',
      ),
      (
        'a link named before its address',
        'mark2x See [the table][t].',
        '[t]: https://tides.example\n\nmark3x There.',
      ),
      (
        'a link named after its address',
        '[t]: https://tides.example\n\nmark2x There.',
        'mark3x See [the table][t].',
      ),
      (
        'lists, with a drawing\'s marker named',
        'mark1ax Of `@@@VIZ-START`:\n\n- mark2x bell',
        '- mark3x lamp\n- pier',
      ),
      (
        'a drawing in a step',
        'mark2x Look:\n\n@@@VIZ-START\n<svg></svg>\n@@@VIZ-END\n\n- mark2ax bell',
        '- mark3x lamp',
      ),
      (
        'a footnote of a later step',
        'mark2x Low at five.[^n]',
        'mark3x High.\n\n[^n]: markNotex Checked.',
      ),
    ])
      (
        what,
        [
          (thought: null, words: above, tool: 'read_file'),
          (thought: null, words: below, tool: 'read_file'),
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
            words:
                '${'#' * level} mark${level}hx Pier\n\nmark${level}x It is lit.',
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
        (
          thought: null,
          words: '## mark3hx Bell\n\nmark4x Rings.',
          tool: 'terminal',
        ),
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
      final tides = await _Tides.open(tester, steps);
      try {
        for (var n = 0; n < steps.length; n++) {
          tides.say(n);
          await _settle(tester);
        }
        tides.end();
        await _settle(tester);
        check(tides.messages).length.equals(2);
        final before = _places(tester);
        check(before.map((it) => it.$1)).any((it) => it.contains('mark9x'));
        if (steps.any((step) => step.tool == 'write_file')) {
          check(before.map((it) => it.$1))
            ..contains(AppLocalizationsEn().hermesChangedFiles(1))
            ..contains(AppLocalizationsEn().hermesWantedToShow);
        }
        tides.readAgain();
        await _settle(tester);
        check(tides.messages).length.equals(steps.length + 1);
        check(_places(tester)).deepEquals(before);
      } finally {
        await tides.close();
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
            _asked,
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
