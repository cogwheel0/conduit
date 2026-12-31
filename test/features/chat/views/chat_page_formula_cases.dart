part of 'chat_page_answer_end_test.dart';

void _formulas() {
  group('a formula', () {
    // As the app's engine draws a fraction, three lines tall.
    const svg =
        '<svg xmlns="http://www.w3.org/2000/svg" width="9ex" height="12ex" '
        'viewBox="0 0 900 1200"><path d="M0 0h900v1200H0z"/></svg>';

    setUp(LatexRenderingServer.debugReset);
    tearDown(LatexRenderingServer.debugReset);

    /// Has the engine answer [tex] once the test completes what it gives.
    Completer<String> held(String tex) {
      final answer = Completer<String>();
      TexRenderingCache.render(
        math: tex,
        mathInputType: MathInputType.teX,
        onMissing: () =>
            TexRenderingRequest(future: answer.future, cancel: () {}),
      ).future.ignore();
      return answer;
    }

    Future<void> endWith(
      WidgetTester tester,
      ChatMessagesNotifier chat,
      String tex,
    ) async {
      await tester.enterText(find.byType(TextField), 'markAskedx tides?');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await _settle(tester);
      chat.appendToLastMessage('markBeforex\n\n\$\$$tex\$\$\n\nmarkAfterx');
      await tester.pump(const Duration(milliseconds: 400));
      chat.finishStreaming();
      await tester.pump(const Duration(milliseconds: 16));
    }

    final buttons = find.byKey(const ValueKey('actions'));
    final drawn = find.descendant(
      of: find.byType(FormulaPicture),
      matching: find.byType(CustomPaint),
    );

    /// The engine's answer has arrived; its picture is decoded now.
    Future<void> decoded(WidgetTester tester) async {
      await tester.pump(const Duration(milliseconds: 16));
      await tester.runAsync(() => FormulaPicture.settled);
    }

    for (final (name, started) in [
      ('when the engine starts late', false),
      ('when the engine draws late', true),
    ]) {
      testWidgets('is drawn without a touch, with its answer\'s others and '
          'nothing above it moved, $name', (tester) async {
        final start = Completer<void>();
        LatexRenderingServer.debugStartOverride = () => start.future;
        if (started) start.complete();
        final (:app, :close) = await _open(tester);
        try {
          final first = held('\\frac{a}{${started ? 1 : 2}}');
          final second = held('\\frac{c}{${started ? 1 : 2}}');
          await endWith(
            tester,
            app.read(chatMessagesProvider.notifier),
            '\\frac{a}{${started ? 1 : 2}}\$\$\n\nmarkBetweenx\n\n'
            '\$\$\\frac{c}{${started ? 1 : 2}}',
          );
          final pictures = drawn.evaluate().length;
          for (var i = 0; i < 70; i++) {
            await tester.pump(const Duration(milliseconds: 16));
          }
          check(buttons.evaluate()).isNotEmpty();
          final before = _lines(tester);
          check(before.keys).deepEquals([
            'markAskedx',
            'markBeforex',
            'markBetweenx',
            'markAfterx',
          ]);

          if (!started) start.complete();
          first.complete(svg);
          await decoded(tester);
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'one of two', _lines(tester)).deepEquals(before);
          }
          final finger = await tester.startGesture(const Offset(200, 600));
          second.complete(svg);
          await decoded(tester);
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'under a finger', _lines(tester)).deepEquals(before);
          }
          await finger.up();
          final places = <String>{};
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            places.add('${_lines(tester)}');
          }
          final after = _lines(tester);
          check(
            because: 'at most two pictures of the page',
            places.length,
          ).isLessOrEqual(2);
          check(drawn.evaluate().length).equals(pictures + 2);
          check(after['markBeforex']).equals(before['markBeforex']);
          check(after['markBetweenx']!)
              .isGreaterThan(before['markBetweenx']! + 20);
        } finally {
          await close();
        }
      });
    }

    testWidgets('above the page as it is drawn moves nothing on it', (
      tester,
    ) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        final answer = held(r'\frac{d}{1}');
        await endWith(
          tester,
          chat,
          '\\frac{d}{1}\$\$\n\n${_answer(6)}\n\n\$\$\\frac{d}{1}',
        );
        await _settle(tester);
        await tester.fling(
          find.byType(ChatTimelineViewport),
          const Offset(0, -500),
          1500,
        );
        await _settle(tester);
        final before = _lines(tester);
        check(before).isNotEmpty();
        check(before).not((it) => it.containsKey('markBeforex'));
        check(before).not((it) => it.containsKey('markAfterx'));

        start.complete();
        answer.complete(svg);
        await decoded(tester);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'frame $i', _lines(tester)).deepEquals(before);
        }
        check(drawn.evaluate()).isNotEmpty();
      } finally {
        await close();
      }
    });

    testWidgets('of a chat that is opened is drawn without a touch, and the '
        'chat stays at its end', (tester) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        final answer = held(r'\frac{e}{1}');
        chat.addMessages([
          for (final role in ['user', 'assistant'])
            ChatMessage(
              id: role,
              role: role,
              content: role == 'user'
                  ? 'markAskedx tides?'
                  : '${_answer(6)}\n\n\$\$\\frac{e}{1}\$\$\n\nmarkAfterx',
              timestamp: DateTime.utc(2026, 7, 13),
            ),
        ]);
        await _settle(tester);
        check(LatexRenderingServer.debugStartInvocationCount).equals(1);
        check(buttons.evaluate()).isNotEmpty();
        final pictures = drawn.evaluate().length;
        final at = _lines(tester)['markAfterx'];
        check(at).isNotNull();

        start.complete();
        answer.complete(svg);
        await decoded(tester);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'frame $i', _lines(tester)['markAfterx']).equals(at);
        }
        check(drawn.evaluate().length).equals(pictures + 1);
      } finally {
        await close();
      }
    });

    testWidgets('comes with the buttons when the engine runs', (tester) async {
      LatexRenderingServer.debugStartOverride = () async {};
      await LatexRenderingServer.ensureStarted();
      final (:app, :close) = await _open(tester);
      try {
        final answer = held(r'\frac{b}{3}');
        await endWith(
          tester,
          app.read(chatMessagesProvider.notifier),
          r'\frac{b}{3}',
        );
        await tester.pump(const Duration(milliseconds: 100));
        check(buttons.evaluate()).isEmpty();
        answer.complete(svg);
        await decoded(tester);
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 16));
        check(buttons.evaluate()).isNotEmpty();
        final before = _lines(tester);
        check(before).containsKey('markAfterx');
        for (var frame = 0; frame < 30; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'frame $frame', _lines(tester)).deepEquals(before);
        }
      } finally {
        await close();
      }
    });

    testWidgets('one of two is drawn at once while the answer runs, and with '
        'the other and the buttons once it has ended', (tester) async {
      LatexRenderingServer.debugStartOverride = () async {};
      await LatexRenderingServer.ensureStarted();
      final (:app, :close) = await _open(tester);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        final [early, first, second] = [
          for (final n in [1, 2, 3]) held('\\frac{h}{$n}'),
        ];
        await tester.enterText(find.byType(TextField), 'markAskedx tides?');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
        await _settle(tester);
        final none = drawn.evaluate().length;
        chat.appendToLastMessage(
          'markBeforex\n\n\$\$\\frac{h}{1}\$\$\n\nmarkBetweenx\n\n'
          '\$\$\\frac{h}{2}\$\$\n\nmarkUnderx\n\n'
          '\$\$\\frac{h}{3}\$\$\n\nmarkAfterx',
        );
        await tester.pump(const Duration(milliseconds: 400));
        early.complete(svg);
        await decoded(tester);
        await tester.pump(const Duration(milliseconds: 16));
        check(because: 'it runs', drawn.evaluate().length).equals(none + 1);

        chat.finishStreaming();
        await tester.pump(const Duration(milliseconds: 16));
        final before = _lines(tester);
        check(before).containsKey('markAfterx');
        first.complete(svg);
        await decoded(tester);
        for (var ms = 0; ms < 200; ms += 16) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'one, $ms ms', _lines(tester)).deepEquals(before);
          check(because: 'one, $ms ms', buttons.evaluate()).isEmpty();
        }
        second.complete(svg);
        await decoded(tester);
        final frames = <(int, bool)>{};
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          frames.add((
            drawn.evaluate().length - none,
            buttons.evaluate().isNotEmpty,
          ));
        }
        check(frames.difference({(1, false)})).deepEquals({(3, true)});
        check(_lines(tester)['markBeforex']).equals(before['markBeforex']);
      } finally {
        await close();
      }
    });

    testWidgets('of an answer being written waits for the finger, not for the '
        'answer\'s others', (tester) async {
      LatexRenderingServer.debugStartOverride = () async {};
      await LatexRenderingServer.ensureStarted();
      final (:app, :close) = await _open(tester);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        final first = held(r'\frac{n}{1}');
        held(r'\frac{n}{2}');
        await tester.enterText(find.byType(TextField), 'markAskedx tides?');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
        await _settle(tester);
        final none = drawn.evaluate().length;
        chat.appendToLastMessage(
          'markBeforex\n\n\$\$\\frac{n}{1}\$\$\n\nmarkBetweenx\n\n'
          '\$\$\\frac{n}{2}\$\$\n\nmarkAfterx',
        );
        await _settle(tester);
        final before = _lines(tester);
        check(before).containsKey('markBetweenx');

        final finger = await tester.startGesture(const Offset(200, 600));
        first.complete(svg);
        await decoded(tester);
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'under a finger', _lines(tester)).deepEquals(before);
        }
        await finger.up();
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 16));
        check(drawn.evaluate().length).equals(none + 1);
        check(_lines(tester)['markBeforex']).equals(before['markBeforex']);
      } finally {
        await close();
      }
    });

    for (final upperFirst in [true, false]) {
      testWidgets('in each of two answers in view: nothing above the upper one '
          'moves, the ${upperFirst ? 'upper' : 'lower'} ready first', (
        tester,
      ) async {
        final start = Completer<void>();
        LatexRenderingServer.debugStartOverride = () => start.future;
        final (:app, :close) = await _open(tester);
        try {
          final n = upperFirst ? 1 : 2;
          final upper = held('\\frac{k}{$n}');
          final lower = held('\\frac{m}{$n}');
          app.read(chatMessagesProvider.notifier).addMessages([
            for (final (id, role, content) in [
              ('q1', 'user', 'markAskedx tides?'),
              ('a1', 'assistant', 'markBeforex\n\n\$\$\\frac{k}{$n}\$\$'),
              ('q2', 'user', 'markAgainx and then?'),
              (
                'a2',
                'assistant',
                'markSecondx\n\n\$\$\\frac{m}{$n}\$\$\n\n${_answer(8)}',
              ),
            ])
              ChatMessage(
                id: id,
                role: role,
                content: content,
                timestamp: DateTime.utc(2026, 7, 13),
              ),
          ]);
          await _settle(tester);
          for (var i = 0; i < 6; i++) {
            await tester.fling(
              find.byType(ChatTimelineViewport),
              const Offset(0, 500),
              4000,
            );
            await _settle(tester);
          }
          final before = _lines(tester);
          check(before)
            ..containsKey('markBeforex')
            ..containsKey('markSecondx');
          final pictures = drawn.evaluate().length;

          final finger = await tester.startGesture(const Offset(200, 600));
          start.complete();
          for (final answer in upperFirst ? [upper, lower] : [lower, upper]) {
            answer.complete(svg);
            await decoded(tester);
            await tester.pump(const Duration(milliseconds: 16));
          }
          check(_lines(tester)).deepEquals(before);
          await finger.up();
          await _settle(tester);

          check(drawn.evaluate().length).equals(pictures + 2);
          final after = _lines(tester);
          check(after['markBeforex']).equals(before['markBeforex']);
          check(after['markSecondx']!).isGreaterThan(before['markSecondx']!);
        } finally {
          await close();
        }
      });
    }

    for (final (where, pinned) in [
      ('a pinned question', true),
      ('the place a finger left', false),
    ]) {
      testWidgets('in each of two answers above the page moves nothing under '
          '$where', (tester) async {
        final start = Completer<void>();
        LatexRenderingServer.debugStartOverride = () => start.future;
        final (:app, :close) = await _open(tester);
        final chat = app.read(chatMessagesProvider.notifier);
        try {
          final n = pinned ? 1 : 2;
          final answers = [held('\\frac{u}{$n}'), held('\\frac{v}{$n}')];
          chat.addMessages([
            for (final (i, letter) in ['u', 'v'].indexed) ...[
              ChatMessage(
                id: 'q$i',
                role: 'user',
                content: 'And then?',
                timestamp: DateTime.utc(2026, 7, 13),
              ),
              ChatMessage(
                id: 'a$i',
                role: 'assistant',
                content: 'So.\n\n\$\$\\frac{$letter}{$n}\$\$\n\nThere.',
                timestamp: DateTime.utc(2026, 7, 13),
              ),
            ],
          ]);
          await _settle(tester);
          await tester.enterText(find.byType(TextField), 'markAskedx tides?');
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
          await _settle(tester);
          chat
            ..appendToLastMessage(_answer(20))
            ..finishStreaming();
          await _settle(tester);
          if (!pinned) {
            await tester.timedDragFrom(
              const Offset(200, 400),
              const Offset(0, -90),
              const Duration(milliseconds: 160),
            );
            await _settle(tester);
          }
          final before = _lines(tester);
          check(before).isNotEmpty();
          final pictures = drawn.evaluate().length;

          start.complete();
          for (final answer in answers) {
            answer.complete(svg);
          }
          await decoded(tester);
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'frame $frame', _lines(tester)).deepEquals(before);
          }
          for (final letter in ['u', 'v']) {
            check(
              find.text('\\frac{$letter}{$n}', skipOffstage: false).evaluate(),
            ).isEmpty();
          }
          check(
            find
                .descendant(
                  of: find.byType(FormulaPicture, skipOffstage: false),
                  matching: find.byType(CustomPaint, skipOffstage: false),
                  skipOffstage: false,
                )
                .evaluate(),
          ).length.equals(2);
          check(pictures).equals(0);
        } finally {
          await close();
        }
      });
    }

    testWidgets('within a line that stood on the next one as its source moves '
        'nothing above it', (tester) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      try {
        const tex = r'\frac{wwwwwwwwww}{wwwwwwwwww}';
        final answer = held(tex);
        app.read(chatMessagesProvider.notifier).addMessages([
          for (final (id, role, content) in [
            ('q1', 'user', 'markAskedx tides?'),
            (
              'a1',
              'assistant',
              '${_answer(9)}\n\nmarkBeforex\n\nmarkIx tide '
                  '\$$tex\$ turns.\n\nmarkAfterx\n\n${_answer(9)}',
            ),
          ])
            ChatMessage(
              id: id,
              role: role,
              content: content,
              timestamp: DateTime.utc(2026, 7, 13),
            ),
        ]);
        await _settle(tester);
        for (var i = 0; i < 40; i++) {
          final at = _lines(tester)['markIx'];
          if (at != null && at > 250) break;
          await tester.timedDragFrom(
            const Offset(200, 300),
            const Offset(0, 200),
            const Duration(milliseconds: 160),
          );
          await _settle(tester);
        }
        final before = _lines(tester);
        check(before)
          ..containsKey('markBeforex')
          ..containsKey('markIx')
          ..containsKey('markAfterx');
        double left(Finder of) => tester.getTopLeft(of).dx;
        // The source is too wide to stand beside the words.
        check(left(find.text(tex))).isLessThan(40);

        start.complete();
        answer.complete(svg);
        await decoded(tester);
        for (var frame = 0; frame < 10; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          final now = _lines(tester);
          check(
            because: 'frame $frame',
            {for (final line in ['markBeforex', 'markIx']) line: now[line]},
          ).deepEquals({
            for (final line in ['markBeforex', 'markIx'])
              line: before[line],
          });
        }
        await _settle(tester);
        check(find.text(tex).evaluate()).isEmpty();
        check(left(drawn.last)).isGreaterThan(60);
      } finally {
        await close();
      }
    });

    testWidgets('once drawn stays drawn, whatever builds it anew', (
      tester,
    ) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      try {
        final answer = held(r'\frac{f}{1}');
        await endWith(
          tester,
          app.read(chatMessagesProvider.notifier),
          '\\frac{f}{1}\$\$\n\n${_answer(12)}\n\n\$\$\\frac{f}{1}',
        );
        await _settle(tester);
        start.complete();
        await tester.pump(const Duration(milliseconds: 16));
        answer.complete(svg);
        await decoded(tester);
        await _settle(tester);
        final source = find.text(r'\frac{f}{1}');
        final pictures = drawn.evaluate().length;
        check(pictures).isGreaterThan(0);
        check(source.evaluate()).isEmpty();

        void stays(String because) {
          check(because: because, source.evaluate()).isEmpty();
          check(because: because, drawn.evaluate().length).equals(pictures);
        }

        // Rests on words: a selection starts, and the text is built again.
        for (final at in [
          tester.getCenter(find.textContaining('markBeforex')),
          const Offset(200, 600),
        ]) {
          final finger = await tester.startGesture(at);
          for (var i = 0; i < 70; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            stays('a finger is down at $at, frame $i');
          }
          await finger.up();
          await _settle(tester);
          stays('the finger is up');
        }

        tester.platformDispatcher.textScaleFactorTestValue = 1.1;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.pump(const Duration(milliseconds: 16));
        stays('the text has another size');

        app.read(_client.notifier).set(_Api(url: 'https://other.test'));
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          stays('the server is reached another way, frame $i');
        }

        final list = find.byType(ChatTimelineViewport);
        for (final way in [-3000.0, 6000.0]) {
          await tester.fling(list, Offset(0, way.sign * 500), way.abs());
          for (var i = 0; i < 120; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'scrolling, frame $i', source.evaluate()).isEmpty();
          }
        }
        stays('scrolled out and in');
      } finally {
        await close();
      }
    });

    testWidgets('takes the place of its source in one frame', (tester) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      try {
        final answer = held(r'\frac{g}{1}');
        await endWith(
          tester,
          app.read(chatMessagesProvider.notifier),
          r'\frac{g}{1}',
        );
        await _settle(tester);
        final source = find.text(r'\frac{g}{1}');
        final pictures = drawn.evaluate().length;
        start.complete();
        await tester.pump(const Duration(milliseconds: 16));
        // One not decoded by an earlier test.
        answer.complete(
          svg.replaceFirst('900v', '899v').replaceFirst('h900', 'h899'),
        );
        var both = 0;
        Future<void> frames() async {
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            final isDrawn = drawn.evaluate().length > pictures;
            check(
              because: 'one of the two',
              source.evaluate().isEmpty,
            ).equals(isDrawn);
            if (isDrawn) both++;
          }
        }

        await frames();
        await tester.runAsync(() => FormulaPicture.settled);
        await frames();
        check(both).isGreaterThan(5);
      } finally {
        await close();
      }
    });
  });
}
