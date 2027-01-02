part of 'chat_page_answer_end_test.dart';

/// Turns that Hermes begins by itself in the open chat: a message queued on this device
/// goes to the top as a sent one does, another device's leaves the page where it is.
void _hermesBegins() {
  ChatMessage said(String id, String role, String content) => ChatMessage(
    id: id,
    role: role,
    content: content,
    timestamp: DateTime.utc(2026, 7, 13),
  );
  final messages = [
    said(
      'q',
      'user',
      'markAskedx tides?',
    ).copyWith(metadata: const {kHermesRowIdMeta: 1}),
    said(
      'a',
      'assistant',
      '${_answer(20)}\n\nmarkEndx',
    ).copyWith(metadata: const {kHermesRowIdMeta: 2}),
  ];
  const next = 'markLaterx and tomorrow?';
  Finder toLatest() => find.bySemanticsLabel(_toLatest).hitTestable();

  for (final (what, here, scrolled, ran, touched, visited) in [
    ('queued on this device goes to the top', true, false, false, false, false),
    ('of another device leaves the page where it is',
        false, false, false, false, false),
    ('queued here leaves a reader further up where they are',
        true, true, false, false, false),
    ('leaves a reader where they were as the chat was left before',
        true, true, false, false, true),
    for (final ran in [false, true]) ...[
      if (ran)
        ('goes to the top behind a turn that ran before',
            true, false, true, false, false),
      ('goes to the top also once the page was moved and put back under its row'
          '${ran ? ', behind a turn that ran before' : ''}',
          true, false, ran, true, false),
      if (!ran)
        ('goes to the top also in a chat that was left at its end before',
            true, false, false, false, true),
    ],
  ]) {
    testWidgets('a waiting Hermes message $what', (tester) async {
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
        ],
      );
      try {
        final active = app.read(activeConversationProvider.notifier);
        final tides = markNativeHermesConversation(
                Conversation(
                  id: 'local:hermes_tides',
                  title: 'Tides',
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                  messages: restoreHermesDesktopRunningMessage(
                    messages,
                    sessionId: 'tides',
                    modelId: 'hermes',
                    isRunning: ran,
                  ),
                  metadata: const {'hermesSessionId': 'tides'},
                ),
              );
        active.set(tides);
        await _settle(tester);
        await gateway.service.readQueue('tides');
        await _settle(tester);
        // The text comes down with the composer as the waiting row there goes.
        if (scrolled) {
          await tester.drag(
            find.byType(ChatTimelineViewport),
            const Offset(0, 500),
          );
          await _settle(tester);
        }
        final before = _lines(tester);
        check(before).isNotEmpty();
        if (visited) {
          active.set(
            _chat('other').copyWith(
              messages: [said('o', 'assistant', 'Elsewhere.')],
            ),
          );
          await _settle(tester);
          check(_lines(tester)).isEmpty();
          active.set(tides);
          await _settle(tester);
          check(_lines(tester)).deepEquals(before);
          check(toLatest().evaluate().length).equals(scrolled ? 1 : 0);
        }
        if (!scrolled) check(before).containsKey('markEndx');

        var input = 'theirs';
        if (here) {
          unawaited(gateway.service.queue('tides', next));
          await _settle(tester);
          input = gateway.queued!;
        }
        gateway.info(input, 'queued', running: ran);
        await _settle(tester);
        // The row of what waits lies over the page: that is as far up as before.
        check(find.byType(ChatDraftQueueRow).evaluate()).isNotEmpty();
        check(tester.getSize(find.byType(ChatDraftQueueRow)).height)
            .isGreaterThan(40);
        check({for (final line in before.keys) line: _lines(tester)[line]})
            .deepEquals(before);
        check(toLatest().evaluate().length).equals(scrolled ? 1 : 0);
        if (touched) {
          final finger = await tester.startGesture(
            tester.getCenter(find.byType(ChatTimelineViewport)),
          );
          for (final by in [60.0, -60.0]) {
            for (var i = 0; i < 6; i++) {
              await finger.moveBy(Offset(0, by / 6));
              await tester.pump(const Duration(milliseconds: 16));
            }
          }
          await tester.pump(const Duration(milliseconds: 400));
          await finger.up();
          await _settle(tester);
          check(_lines(tester)['markEndx']).isNotNull()
              .isCloseTo(before['markEndx']!, 20);
          check(toLatest().evaluate()).isEmpty();
        }
        if (ran) gateway.info(input, 'queued', running: false);
        gateway
          ..event('message.start', const {})
          ..info(input, 'started', running: true)
          ..event('message.delta', {'text': _answer(9)});
        await _settle(tester);

        void inPlace(String when) {
          final now = _lines(tester);
          if (here && !scrolled) {
            check(because: when, now['markLaterx']).isNotNull().isLessThan(200);
            check(because: when, now).not((it) => it.containsKey('markEndx'));
          } else {
            check(because: when, {
              for (final line in before.keys) line: now[line],
            }).deepEquals(before);
            check(because: when, toLatest().evaluate()).isNotEmpty();
          }
        }

        check(app.read(chatMessagesProvider)).length.equals(4);
        inPlace('while it is written');
        final asked = _lines(tester)['markLaterx'];

        gateway
          ..event('message.complete', {'text': _answer(9)})
          ..event('session.info', const {
            'running': false,
            'pending': <Object?>[],
          });
        await _settle(tester);
        check(app.read(chatMessagesProvider).last)
          ..has((it) => it.isStreaming, 'is streaming').isFalse()
          ..has((it) => it.content, 'words').equals(_answer(9));
        inPlace('at its end');
        check(_lines(tester)['markLaterx']).equals(asked);
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }

  // The turn before ran as the chat was opened: nothing here told of its answer, which
  // is read only now, and comes in above.
  for (final late in [96, 1504]) {
    testWidgets('the question of a waiting message stays ${late < 300 ? 'on its way to the '
        'top' : 'at the top'} as the long answer before it comes late', (tester) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final gateway = _Gateway()..running = true;
      final (:app, :close) = await _open(
        tester,
        realCore: true,
        model: hermesSyntheticModel(),
        more: [
          hermesApiServiceProvider.overrideWithValue(gateway.service),
          hermesConfigProvider.overrideWith(_GatewayConfig.new),
        ],
      );
      try {
        final first = said('q2', 'user', 'markSecondx and tides?')
            .copyWith(metadata: const {kHermesRowIdMeta: 3});
        app.read(activeConversationProvider.notifier).set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_tides',
              title: 'Tides',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              messages: restoreHermesDesktopRunningMessage(
                [...messages, first],
                sessionId: 'tides', modelId: 'hermes', isRunning: true,
              ),
              metadata: const {'hermesSessionId': 'tides'},
            ),
          ),
        );
        await _settle(tester);
        await gateway.service.readQueue('tides');
        unawaited(gateway.service.queue('tides', next));
        await _settle(tester);
        final input = gateway.queued!;
        gateway.info(input, 'queued', running: true);
        await _settle(tester);
        final answer = '${_answer(45)}\n\nmarkLongx';
        gateway
          ..held = Completer<void>()
          ..running = false
          ..rows = [
            {'id': 1, 'role': 'user', 'content': messages.first.content},
            {'id': 2, 'role': 'assistant', 'content': messages.last.content},
            {'id': 3, 'role': 'user', 'content': first.content},
            {'id': 4, 'role': 'assistant', 'content': answer},
          ]
          ..event('message.complete', {'text': answer})
          ..info(input, 'queued', running: false)
          ..running = true
          ..event('message.start', const {})
          ..info(input, 'started', running: true)
          ..event('message.delta', {'text': _answer(1)});
        double? top;
        for (var t = 0; t <= late + 1500; t += 16) {
          if (t == late) {
            check(app.read(chatMessagesProvider)).length.equals(5);
            gateway.held!.complete();
            await tester.runAsync(pumpEventQueue);
          }
          await tester.pump(const Duration(milliseconds: 16));
          final now = _lines(tester)['markLaterx'];
          check(because: 'after $t ms', now).isNotNull();
          // Up it goes, or it stands.
          if (top != null) check(because: 'after $t ms', now!).isLessOrEqual(top);
          if (t >= late && late > 300) check(now).equals(top);
          top = now;
        }
        final shown = app.read(chatMessagesProvider);
        check(shown).length.equals(6);
        check(shown[3].content).equals(answer);
        check(top).isNotNull().isLessThan(200);
        check(toLatest().evaluate()).isEmpty();
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }

  // What came below since the chat was left at its end: a little, as the page shows no
  // way to it, or more.
  // Hermes's messages have other ids with each read: then the place it was left at isn't
  // found, and the chat opens at its end.
  for (final (lines, toTop, renamed) in [
    (10, true, 'none'),
    (11, false, 'none'),
    (10, true, 'the last'),
    (11, true, 'all'),
    (30, true, 'all'),
  ]) {
    testWidgets('a waiting message in a chat that was left at its end, and has '
        '${lines < 11 ? 'a little' : 'more'} below now, ${toTop ? 'goes to the top' : 'leaves '
        'the page'}${renamed == 'none' ? '' : ', $lines lines, $renamed read anew'}', (tester) async {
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
        ],
      );
      final active = app.read(activeConversationProvider.notifier);
      Future<void> shows(List<ChatMessage> messages) async {
        active.set(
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
        await _settle(tester);
      }

      final left = [
        messages.first,
        said(
          'a',
          'assistant',
          [for (var i = 0; i < lines; i++) 'mark${i}x line.'].join('\n\n'),
        ),
      ];
      try {
        await shows(left);
        active.set(
          _chat('other').copyWith(
            messages: [said('o', 'assistant', 'Elsewhere.')],
          ),
        );
        await _settle(tester);
        await shows([
          for (final message in left)
            renamed == 'all' || renamed == 'the last' && message.id == 'a'
                ? message.copyWith(id: 'new-${message.id}')
                : message,
          said('q2', 'user', 'markSecondx and tides?'),
        ]);
        final list = tester.widget<ChatTimelineViewport>(
          find.byType(ChatTimelineViewport),
        );
        final below = list.controller.liveDistanceFromLatest;
        check(below).which(
          (it) => renamed == 'all' ? it.equals(0) : it.isGreaterThan(12),
        );
        check(toLatest().evaluate().length).equals(toTop ? 0 : 1);

        final before = _lines(tester);
        await gateway.service.readQueue('tides');
        unawaited(gateway.service.queue('tides', next));
        await _settle(tester);
        gateway
          ..info(gateway.queued!, 'queued', running: false)
          ..event('message.start', const {})
          ..info(gateway.queued!, 'started', running: true)
          ..event('message.delta', {'text': _answer(9)});
        await _settle(tester);
        final now = _lines(tester);
        if (toTop) {
          check(now['markLaterx']).isNotNull().isLessThan(200);
        } else {
          check({for (final line in before.keys) line: now[line]})
              .deepEquals(before);
        }
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }

  // Where the chat was opened again, more stood below than there is a moment later.
  testWidgets('a chat left at its end is there again once what stood below is gone, and '
      'a waiting message goes to the top', (tester) async {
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
      ],
    );
    final active = app.read(activeConversationProvider.notifier);
    Conversation tides(List<ChatMessage> messages) =>
        markNativeHermesConversation(
          Conversation(
            id: 'local:hermes_tides',
            title: 'Tides',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            messages: messages,
            metadata: const {'hermesSessionId': 'tides'},
          ),
        );
    final left = [
      messages.first,
      said(
        'a',
        'assistant',
        [for (var i = 0; i < 40; i++) 'mark${i}x line.'].join('\n\n'),
      ),
    ];
    try {
      active.set(tides(left));
      await _settle(tester);
      active.set(
        _chat('other').copyWith(
          messages: [said('o', 'assistant', 'Elsewhere.')],
        ),
      );
      await _settle(tester);
      active.set(
        tides([...left, said('n', 'assistant', _answer(3))]),
      );
      await _settle(tester);
      check(toLatest().evaluate()).isNotEmpty();
      active.set(tides(left));
      await _settle(tester);
      check(_lines(tester)).containsKey('mark39x');
      check(toLatest().evaluate()).isEmpty();

      await gateway.service.readQueue('tides');
      unawaited(gateway.service.queue('tides', next));
      await _settle(tester);
      gateway
        ..info(gateway.queued!, 'queued', running: false)
        ..event('message.start', const {})
        ..info(gateway.queued!, 'started', running: true)
        ..event('message.delta', {'text': _answer(9)});
      await _settle(tester);
      check(_lines(tester)['markLaterx']).isNotNull().isLessThan(200);
    } finally {
      await close();
      gateway.close();
      await tester.pump(const Duration(minutes: 1));
    }
  });

  // Hermes's messages have other ids with each read. An answer written here has no row of
  // its own before the chat is read again.
  for (final (what, hasRow, isThere) in [
    ('is where they were', true, true),
    ('is where they were, in an answer written here', false, true),
    ('is at the end where Hermes has the message no more', true, false),
  ]) {
    testWidgets('a reader further up in a Hermes chat that is read anew $what', (tester) async {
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
        ],
      );
      final active = app.read(activeConversationProvider.notifier);
      Future<void> shows(List<ChatMessage> messages) async {
        active.set(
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
        await _settle(tester);
      }

      final left = [
        for (var i = 0; i < 3; i++) ...[
          said('q$i', 'user', 'markAsked${i}x tides?')
              .copyWith(metadata: {kHermesRowIdMeta: 2 * i + 1}),
          said(
            'a$i',
            'assistant',
            [for (var j = 0; j < 40; j++) 'mark${i}l${j}x line.'].join('\n\n'),
          ).copyWith(metadata: {if (hasRow) kHermesRowIdMeta: 2 * i + 2}),
        ],
      ];
      try {
        await shows(left);
        await tester.drag(
          find.byType(ChatTimelineViewport),
          const Offset(0, 1700),
        );
        await _settle(tester);
        final place = _lines(tester);
        check(place.keys).any((it) => it.startsWith('mark1l'));
        check(toLatest().evaluate()).isNotEmpty();
        active.set(
          _chat('other').copyWith(
            messages: [said('o', 'assistant', 'Elsewhere.')],
          ),
        );
        await _settle(tester);
        await shows([
          for (final (at, message) in left.indexed)
            message.copyWith(
              id: 'new-${message.id}',
              metadata: {kHermesRowIdMeta: at + (isThere ? 1 : 101)},
            ),
        ]);
        if (isThere) {
          check(_lines(tester)).deepEquals(place);
          check(toLatest().evaluate()).isNotEmpty();
        } else {
          check(_lines(tester)).containsKey('mark2l39x');
          check(toLatest().evaluate()).isEmpty();
        }
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }

  // A chat begun here has its connection only with its id, or later still. An answer with
  // steps, written here as one message, is read as several.
  for (final what in [
    'begun here',
    'on a connection that came while another page covered it',
    'in a later step of an answer written here',
  ]) {
    final inSteps = what.startsWith('in a later step');
    final covered = what.contains('covered');
    testWidgets('a reader further up in a Hermes chat $what is where they were', (tester) async {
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
        ],
      );
      final active = app.read(activeConversationProvider.notifier);
      Conversation tides(List<ChatMessage> messages, {bool connected = true}) =>
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_tides',
              title: 'Tides',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              messages: messages,
              metadata: {
                'hermesSessionId': 'tides',
                if (connected) kHermesConnectionIdentityMetadataKey: 'pier',
              },
            ),
          );
      String step(int n) =>
          [for (var j = 0; j < 30; j++) 'mark${n}l${j}x line.'].join('\n\n');
      final question = said('q', 'user', 'markAskedx tides?')
          .copyWith(metadata: const {kHermesRowIdMeta: 1});
      final written = said('a', 'assistant', [for (var n = 0; n < 3; n++) step(n)].join('\n\n'));
      try {
        if (what == 'begun here') {
          // New Chat: its messages are on screen before it has an id.
          active.clear();
          await _settle(tester);
          app.read(chatMessagesProvider.notifier).setMessages([question, written]);
          await _settle(tester);
        }
        active.set(tides([question, written], connected: !covered));
        await _settle(tester);
        await tester.drag(
          find.byType(ChatTimelineViewport),
          const Offset(0, 900),
        );
        await _settle(tester);
        // Under each step stands what stands under an answer, so the next is lower.
        Map<String, double> reading() => {
          for (final MapEntry(:key, :value) in _lines(tester).entries)
            if (key.startsWith('mark1l')) key: value,
        };
        final place = reading();
        check(place).isNotEmpty();
        final pages = Navigator.of(tester.element(find.byType(ChatPage)));
        if (covered) {
          unawaited(
            pages.push(
              MaterialPageRoute<void>(builder: (_) => const Text('Settings')),
            ),
          );
          await _settle(tester);
          check(find.byType(ChatPage).evaluate()).isEmpty();
          active.set(tides([question, written]));
          await _settle(tester);
        }
        active.set(
          _chat('other').copyWith(
            messages: [said('o', 'assistant', 'Elsewhere.')],
          ),
        );
        await _settle(tester);
        if (covered) {
          pages.pop();
          await _settle(tester);
        }
        active.set(
          tides([
            question.copyWith(id: 'new-q'),
            if (!inSteps)
              written.copyWith(
                id: 'new-a',
                metadata: const {kHermesRowIdMeta: 2},
              )
            else
              for (var n = 0; n < 3; n++)
                said('new-$n', 'assistant', step(n))
                    .copyWith(metadata: {kHermesRowIdMeta: n + 2}),
          ]),
        );
        await _settle(tester);
        check(reading()).deepEquals(place);
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }

  // Read again, an answer with steps is less high than it was written here: then the place is
  // in a later step by its distance, or past them all.
  // And the list still stands as far down as the chat before it was scrolled.
  for (final (left, steps, above, other) in [
    (5, 12, 260, 1),
    (4, 12, 90, 1),
    (5, 12, 0, 300),
    (2, 30, 0, 300),
  ]) {
    testWidgets('a reader at the end of step $left of $steps written here is there again as Hermes '
        'has a message for each${other > 1 ? ', after a long chat' : ''}', (tester) async {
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
        ],
      );
      final active = app.read(activeConversationProvider.notifier);
      Conversation tides(List<ChatMessage> messages) =>
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_tides',
              title: 'Tides',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              messages: messages,
              metadata: const {'hermesSessionId': 'tides'},
            ),
          );
      // As the gateway gives them: each step asks for the tool of the next one.
      final rows = [
        {'id': 1, 'role': 'user', 'content': 'markAskedx tides?'},
        for (var n = 0; n <= steps; n++) ...[
          {
            'id': 2 * n + 2,
            'role': 'assistant',
            'content': n == 0
                ? [
                    for (var i = 0; i < 25; i++)
                      '## Pier $i\n\nLow water comes **six hours** later.\n\n'
                          '- Count the ropes\n- Look at the tide table',
                  ].join('\n\n')
                : '### mark${n}l0x\n\n${'Its rope is coiled. ' * 4}\n\n'
                      'Its keeper left a note: *mind rung $n*.',
            if (n < steps)
              'tool_calls': [
                {
                  'id': 'call_$n',
                  'function': {'name': 'terminal', 'arguments': '{}'},
                },
              ],
          },
          if (n < steps)
            {
              'id': 2 * n + 3,
              'role': 'tool',
              'tool_call_id': 'call_$n',
              'content': '{"output": "lamp"}',
            },
        ],
      ];
      final read = hermesMessagesToChatMessages(rows, modelId: 'hermes');
      final written = said(
        'a',
        'assistant',
        ['Before. ' * above, for (final step in read.skip(1)) step.content].join('\n\n'),
      ).copyWith(
        model: 'hermes',
        statusHistory: [for (final step in read) ...step.statusHistory],
      );
      try {
        active.set(
          tides([read.first.copyWith(id: 'asked'), written]),
        );
        await _settle(tester);
        double? top() => _lines(tester)['mark${left + 1}l0x'];
        for (var i = 0; i < 400 && top() == null; i++) {
          await tester.drag(
            find.byType(ChatTimelineViewport),
            const Offset(0, 400),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.drag(
          find.byType(ChatTimelineViewport),
          Offset(0, 150 - (top() ?? 150)),
        );
        await _settle(tester);
        final next = top();
        check(next).isNotNull().isLessThan(200);
        active.set(
          _chat('other').copyWith(
            messages: [said('o', 'assistant', _answer(other))],
          ),
        );
        await _settle(tester);
        active.set(
          tides(read),
        );
        await _settle(tester);
        // The gap between two steps is a little smaller.
        check(top()).isNotNull().isCloseTo(next!, 15);
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }

  testWidgets('a question sent in a chat that was left at its end stays at the top after a '
      'short answer, whatever is measured', (tester) async {
    final (:app, :close) = await _open(tester, realCore: true);
    final active = app.read(activeConversationProvider.notifier);
    final chat = app.read(chatMessagesProvider.notifier);
    final tides = _chat('stored').copyWith(
      messages: [said('q', 'user', 'And?'), said('a', 'assistant', _answer(20))],
    );
    try {
      active.set(tides);
      await _settle(tester);
      active.set(
        _chat('other').copyWith(
          messages: [said('o', 'assistant', 'Elsewhere.')],
        ),
      );
      await _settle(tester);
      active.set(tides);
      await _settle(tester);
      check(toLatest().evaluate()).isEmpty();
      await tester.enterText(find.byType(TextField), 'markAskedx tides?');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await _settle(tester);
      final top = _lines(tester)['markAskedx'];
      check(top).isNotNull().isLessThan(200);
      chat
        ..appendToLastMessage('At nine.')
        ..finishStreaming();
      await _settle(tester);
      check(_lines(tester)['markAskedx']).equals(top);
      final size = tester.view.physicalSize;
      addTearDown(tester.view.resetPhysicalSize);
      for (final by in [-60.0, 0.0]) {
        tester.view.physicalSize = Size(
          size.width,
          size.height + by * tester.view.devicePixelRatio,
        );
        await _settle(tester);
        check(because: 'by $by', _lines(tester)['markAskedx']).equals(top);
      }
    } finally {
      await close();
    }
  });

  testWidgets('a chat left at its end goes along again once the little that stood below is '
      'gone', (tester) async {
    final (:app, :close) = await _open(tester, realCore: true);
    final active = app.read(activeConversationProvider.notifier);
    final chat = app.read(chatMessagesProvider.notifier);
    Conversation stored(List<ChatMessage> messages) =>
        _chat('stored').copyWith(messages: messages);
    final left = [
      said('q', 'user', 'And?'),
      said(
        'a',
        'assistant',
        [for (var i = 0; i < 40; i++) 'mark${i}x line.'].join('\n\n'),
      ),
    ];
    try {
      active.set(stored(left));
      await _settle(tester);
      active.set(
        _chat('other').copyWith(
          messages: [said('o', 'assistant', 'Elsewhere.')],
        ),
      );
      await _settle(tester);
      active.set(
        stored([
          left.first,
          left.last.copyWith(content: '${left.last.content}\n\nMore.'),
        ]),
      );
      await _settle(tester);
      final list = tester
          .widget<ChatTimelineViewport>(find.byType(ChatTimelineViewport))
          .controller;
      check(list.liveDistanceFromLatest).isNotNull()
        ..isGreaterThan(12)
        ..isLessOrEqual(48);
      check(toLatest().evaluate()).isEmpty();
      active.set(stored(left));
      await _settle(tester);
      check(list.liveDistanceFromLatest).isNotNull().isLessThan(12);

      chat.addMessage(said('b', 'assistant', '').copyWith(isStreaming: true));
      await _settle(tester);
      for (var i = 0; i < 4; i++) {
        chat.appendToLastMessage('${_answer(3)}\n\n');
        await _settle(tester);
        check(because: 'piece $i', list.liveDistanceFromLatest)
            .isNotNull().isLessThan(12);
      }
    } finally {
      await close();
    }
  });

  testWidgets('a question sent from further up in a chat that was left there stays at the '
      'top', (tester) async {
    final (:app, :close) = await _open(tester, realCore: true);
    final active = app.read(activeConversationProvider.notifier);
    final chat = app.read(chatMessagesProvider.notifier);
    final tides = _chat('stored').copyWith(
      messages: [said('q', 'user', 'And?'), said('a', 'assistant', _answer(20))],
    );
    try {
      active.set(tides);
      await _settle(tester);
      await tester.drag(find.byType(ChatTimelineViewport), const Offset(0, 500));
      await _settle(tester);
      active.set(
        _chat('other').copyWith(
          messages: [said('o', 'assistant', 'Elsewhere.')],
        ),
      );
      await _settle(tester);
      active.set(tides);
      await _settle(tester);
      check(toLatest().evaluate()).isNotEmpty();
      await tester.enterText(find.byType(TextField), 'markAskedx tides?');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await _settle(tester);
      final top = _lines(tester)['markAskedx'];
      check(top).isNotNull().isLessThan(200);
      for (var i = 0; i < 4; i++) {
        chat.appendToLastMessage('${_answer(5)}\n\n');
        await _settle(tester);
        check(because: 'piece $i', _lines(tester)['markAskedx']).equals(top);
      }
      check(toLatest().evaluate()).isNotEmpty();
    } finally {
      await close();
    }
  });

  // Back in a chat at its end: each way that leads away from there is a reader's.
  for (final way in ['the status bar', 'a part of an answer', 'a page in an answer']) {
    testWidgets('a waiting message leaves a reader that $way took from the end', (tester) async {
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
        ],
      );
      final active = app.read(activeConversationProvider.notifier);
      Future<void> shows(List<ChatMessage> messages) async {
        active.set(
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
        await _settle(tester);
      }

      final left = [
        messages.first,
        said(
          'a',
          'assistant',
          [for (var i = 0; i < 40; i++) 'mark${i}x line.'].join('\n\n'),
        ),
      ];
      try {
        await shows(left);
        active.set(
          _chat('other').copyWith(
            messages: [said('o', 'assistant', 'Elsewhere.')],
          ),
        );
        await _settle(tester);
        await shows(left);
        check(toLatest().evaluate()).isEmpty();
        final list = find.byType(ChatTimelineViewport);
        switch (way) {
          case 'the status bar':
            tester
                .widget<ChatTimelineViewport>(list)
                .onNativeScrollToTop()
                .ignore();
          case 'a part of an answer':
            PagePartNotification(
              tester.getTopLeft(list).dy - 300,
            ).dispatch(tester.element(find.textContaining('mark39x')));
          case _:
            const PageOpenedNotification().dispatch(
              tester.element(find.textContaining('mark39x')),
            );
        }
        await _settle(tester);
        final before = _lines(tester);
        await gateway.service.readQueue('tides');
        unawaited(gateway.service.queue('tides', next));
        await _settle(tester);
        gateway
          ..info(gateway.queued!, 'queued', running: false)
          ..event('message.start', const {})
          ..info(gateway.queued!, 'started', running: true)
          ..event('message.delta', {'text': _answer(9)});
        await _settle(tester);
        final now = _lines(tester);
        check(before).isNotEmpty();
        check({for (final line in before.keys) line: now[line]})
            .deepEquals(before);
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }

  // An older copy of the chat shows first, at its end, and has not the place yet.
  testWidgets('a waiting message leaves a reader where they were, also where an older '
      'copy came first', (tester) async {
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
        ],
      );
      final active = app.read(activeConversationProvider.notifier);
      Future<void> shows(List<ChatMessage> messages) async {
        active.set(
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
        await _settle(tester);
      }

      final left = [
        messages.first,
        said(
          'a',
          'assistant',
          [for (var i = 0; i < 40; i++) 'mark${i}x line.'].join('\n\n'),
        ),
      ];
      try {
        await shows(left);
        await tester.drag(
          find.byType(ChatTimelineViewport),
          const Offset(0, 500),
        );
        await _settle(tester);
        final place = _lines(tester);
        active.set(
          _chat('other').copyWith(
            messages: [said('o', 'assistant', 'Elsewhere.')],
          ),
        );
        await _settle(tester);
        await shows([left.first]);
        check(toLatest().evaluate()).isEmpty();
        await shows(left);
        check(_lines(tester)).deepEquals(place);
        check(toLatest().evaluate()).isNotEmpty();
        final before = _lines(tester);
        await gateway.service.readQueue('tides');
        unawaited(gateway.service.queue('tides', next));
        await _settle(tester);
        gateway
          ..info(gateway.queued!, 'queued', running: false)
          ..event('message.start', const {})
          ..info(gateway.queued!, 'started', running: true)
          ..event('message.delta', {'text': _answer(9)});
        await _settle(tester);
        final now = _lines(tester);
        check({for (final line in before.keys) line: now[line]})
            .deepEquals(before);
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });

  // The chat stands at its end, and the answer before is there in the frame in which
  // the next turn begins, or a little earlier. One that hardly fills the page shows no way
  // to its end, however much of it the message box covers.
  for (final (visited, renamed, hour) in [
    (false, false, 5),
    (true, false, 5),
    (true, false, 0),
    (true, true, 5),
  ]) {
    for (final gap in [0, 320]) {
    testWidgets('a waiting message goes to the top from the end of a chat'
        '${visited ? ' that was left there' : ''}'
        '${renamed ? ' and is read anew' : ''}'
        '${hour == 0 ? ' with more behind the message box' : ''}, ${gap > 0 ? 'just after' : 'together '
        'with'} the long answer before it', (tester) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final gateway = _Gateway()..running = true;
      final (:app, :close) = await _open(
        tester,
        realCore: true,
        model: hermesSyntheticModel(),
        more: [
          hermesApiServiceProvider.overrideWithValue(gateway.service),
          hermesConfigProvider.overrideWith(_GatewayConfig.new),
        ],
      );
      try {
        final at = DateTime(2026, 7, 13, hour, 30);
        final first = said('q2', 'user', 'markSecondx and tides?')
            .copyWith(timestamp: at, metadata: const {kHermesRowIdMeta: 3});
        final history = [
          messages.first.copyWith(timestamp: at),
          said(
            'a',
            'assistant',
            [for (var i = 0; i < 7; i++) 'mark${i}x line.'].join('\n\n'),
          ).copyWith(timestamp: at, metadata: const {kHermesRowIdMeta: 2}),
        ];
        final active = app.read(activeConversationProvider.notifier);
        if (visited) {
          gateway.running = false;
          active.set(
            markNativeHermesConversation(
              Conversation(
                id: 'local:hermes_tides',
                title: 'Tides',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                messages: history,
                metadata: const {'hermesSessionId': 'tides'},
              ),
            ),
          );
          await _settle(tester);
          active.set(
            _chat('other').copyWith(
              messages: [said('o', 'assistant', 'Elsewhere.')],
            ),
          );
          await _settle(tester);
          gateway.running = true;
        }
        active.set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_tides',
              title: 'Tides',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              messages: restoreHermesDesktopRunningMessage(
                [
                  for (final message in history)
                    renamed
                        ? message.copyWith(id: 'new-${message.id}')
                        : message,
                  first,
                ],
                sessionId: 'tides', modelId: 'hermes', isRunning: true,
              ),
              metadata: const {'hermesSessionId': 'tides'},
            ),
          ),
        );
        await _settle(tester);
        check(toLatest().evaluate()).isEmpty();
        if (hour == 0) {
          final list = tester.widget<ChatTimelineViewport>(
            find.byType(ChatTimelineViewport),
          );
          check(list.controller.liveDistanceFromLatest).isNotNull()
              .isGreaterThan(48);
        }
        await gateway.service.readQueue('tides');
        unawaited(gateway.service.queue('tides', next));
        await _settle(tester);
        final input = gateway.queued!;
        gateway.info(input, 'queued', running: true);
        await _settle(tester);
        final answer = '${_answer(45)}\n\nmarkLongx';
        gateway
          ..running = false
          ..rows = [
            {'id': 1, 'role': 'user', 'content': messages.first.content},
            {'id': 2, 'role': 'assistant', 'content': history.last.content},
            {'id': 3, 'role': 'user', 'content': first.content},
            {'id': 4, 'role': 'assistant', 'content': answer},
          ]
          ..event('message.complete', {'text': answer})
          ..info(input, 'queued', running: false);
        for (var t = 0; t < gap; t += 16) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        gateway
          ..running = true
          ..event('message.start', const {})
          ..info(input, 'started', running: true)
          ..event('message.delta', {'text': _answer(1)});
        await _settle(tester);
        final shown = app.read(chatMessagesProvider);
        check(shown).length.equals(6);
        check(shown[3].content).equals(answer);
        check(_lines(tester)['markLaterx']).isNotNull().isLessThan(200);
        check(toLatest().evaluate()).isEmpty();
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
    }
  }

  for (final (what, stops) in [
    ('that refuses the Stop: it goes on, and the page says so', true),
    ('that was away for some of its words: the stored answer is shown', false),
  ]) {
    testWidgets('another device\'s turn at a Hermes $what', (tester) async {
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
        ],
      );
      ChatMessage last() => app.read(chatMessagesProvider).last;
      final refused = find.text("Couldn't stop this response.");
      try {
        app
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
        await _settle(tester);
        await gateway.service.readQueue('tides');
        await _settle(tester);
        gateway
          ..info('theirs', 'queued', running: false)
          ..event('message.start', const {})
          ..info('theirs', 'started', running: true)
          ..event('message.delta', const {'text': 'Bell 1 rings.'});
        await _settle(tester);
        check(last().isStreaming).isTrue();

        if (stops) {
          gateway.refuses = true;
          app.read(stopGenerationProvider)();
          await _settle(tester);
          check(last().isStreaming).isTrue();
          check(refused.evaluate()).length.equals(1);
          gateway
            ..refuses = false
            ..event('message.delta', const {'text': ' Bell 2 rings.'});
          await _settle(tester);
          app.read(stopGenerationProvider)();
          await _settle(tester);
          check(last())
            ..has((it) => it.isStreaming, 'is streaming').isFalse()
            ..has((it) => it.content, 'words')
                .equals('Bell 1 rings. Bell 2 rings.');
          return;
        }
        gateway.running = true;
        // The new socket, and what is read over it, come outside the test's clock.
        Future<void> outside() async {
          for (var i = 0; i < 5; i++) {
            await tester.runAsync(pumpEventQueue);
            await _settle(tester);
          }
        }

        gateway.drop();
        await outside();
        const whole = 'Bell 1 rings. Bell 2 rings. Bell 3 rings.';
        gateway
          ..running = false
          ..event('message.delta', const {'text': ' Bell 3 rings.'})
          ..rows = [
            {'id': 1, 'role': 'user', 'content': messages.first.content},
            {'id': 2, 'role': 'assistant', 'content': messages.last.content},
            {'id': 3, 'role': 'user', 'content': next},
            {'id': 4, 'role': 'assistant', 'content': whole},
          ]
          ..event('message.complete', const {})
          ..event('session.info', const {
            'running': false,
            'pending': <Object?>[],
          });
        await outside();
        check(app.read(chatMessagesProvider)).length.equals(4);
        check(last())
          ..has((it) => it.isStreaming, 'is streaming').isFalse()
          ..has((it) => it.content, 'words').equals(whole);
      } finally {
        await close();
        gateway.close();
        await tester.pump(const Duration(minutes: 1));
      }
    });
  }
}

final _gatewayConfig = HermesConfig(
  enabled: true,
  connectionId: 'harbour',
  baseUrl: 'https://hermes.example',
  mode: HermesBackendMode.desktopGateway,
  desktopAuthKind: HermesDesktopAuthKind.legacyToken,
  desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
);

final class _GatewayConfig extends HermesConfigController {
  @override
  HermesConfig build() => _gatewayConfig;
}

/// A Desktop Gateway with a session authority and one session, `tides`.
final class _Gateway implements WebSocketChannel {
  late final service = HermesDesktopApiService(
    config: _gatewayConfig,
    dio: Dio()..httpClientAdapter = _GatewayStatus(() => rows, () => held?.future),
    rpc: HermesDesktopRpcClient(channelFactory: (_, _, {httpClient}) => this),
  );
  final _frames = StreamController<dynamic>.broadcast();

  /// What it stores, how it answers a Stop, and what it says of its session.
  List<Map<String, Object?>>? rows;

  /// What a read of its [rows] waits for.
  Completer<void>? held;
  var refuses = false;
  var running = false;

  /// Its socket goes; the next one is there at once.
  void drop() => _frames.addError(StateError('gone'));
  var _seq = 0;

  /// The submission id of the message queued here.
  String? queued;

  @override
  Future<void> get ready => Future.value();

  @override
  Stream<dynamic> get stream {
    scheduleMicrotask(
      () => _send('gateway.ready', {'session_authority': true}),
    );
    return _frames.stream;
  }

  @override
  late final WebSocketSink sink = _GatewaySink(_heard);

  void _send(
    String type,
    Object payload, [
    Map<String, Object?> more = const {},
  ]) => _frames.add(
    jsonEncode({
      'jsonrpc': '2.0',
      'method': 'event',
      'params': {'type': type, 'payload': payload, ...more},
    }),
  );

  void event(String type, Map<String, Object?> payload) =>
      _send(type, payload, {
        'session_id': 'tides',
        'replay_epoch': 'epoch-1',
        'admission_id': 'adm-1',
        'seq': ++_seq,
      });

  void info(String input, String status, {required bool running}) =>
      event('session.info', {
        'running': running,
        'pending': [
          {
            'admission_id': 'adm-1',
            'sequence': 2,
            'status': status,
            'input_id': input,
            'text': 'markLaterx and tomorrow?',
            'controls': const <String>[],
            'steering': false,
          },
        ],
      });

  void _heard(dynamic data) {
    final {'id': Object id, 'method': String method} =
        jsonDecode(data as String) as Map;
    final params = (jsonDecode(data) as Map)['params'] as Map? ?? const {};
    if (method == 'prompt.submit') queued = params['submission_id'] as String?;
    final answer = switch (method) {
      'session.resume' => {
        'session_id': 'tides',
        'stored_session_id': 'tides',
        'messages': const <Object?>[],
        'message_count': 0,
        'running': running,
        'authority_epoch': 1,
        'replay_epoch': 'epoch-1',
        'last_sequence': 0,
        'subscription_id': 'sub-1',
        'revision': 3,
        'execution_generation': 2,
        'pending': const <Object?>[],
        'prompts': const <Object?>[],
        'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
      },
      'prompt.submit' => {'admission_id': 'adm-1', 'status': 'queued'},
      'prompt.receipt' => {'status': running ? 'started' : 'terminal'},
      _ => const <String, Object?>{},
    };
    final isRefused = refuses && method == 'prompt.cancel';
    scheduleMicrotask(
      () => _frames.isClosed
          ? null
          : _frames.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': id,
                if (isRefused)
                  'error': {'code': 5000, 'message': 'busy'}
                else
                  'result': answer,
              }),
            ),
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    service.close();
    await _frames.close();
  }

  bool _closed = false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A socket's end, which the app also closes as one is lost.
final class _GatewaySink implements WebSocketSink {
  _GatewaySink(this._heard);

  final void Function(dynamic data) _heard;

  @override
  void add(dynamic data) => _heard(data);

  @override
  Future<void> close([int? code, String? reason]) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Its `/api/status`, which asks for no sign-in, and its [rows].
final class _GatewayStatus implements HttpClientAdapter {
  _GatewayStatus(this.rows, this.held);

  final List<Map<String, Object?>>? Function() rows;
  final Future<void>? Function() held;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final there = options.uri.path == '/api/status';
    final stored = options.uri.path == '/api/sessions/tides/messages'
        ? rows()
        : null;
    if (stored != null) await held();
    return ResponseBody.fromString(
      jsonEncode({
        if (there) 'auth_required': false,
        if (there) 'gateway_running': true,
        'messages': ?stored,
        if (stored != null) 'pagination': {'order': 'latest'},
      }),
      there || stored != null ? 200 : 404,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
