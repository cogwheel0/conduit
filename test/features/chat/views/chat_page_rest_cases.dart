part of 'chat_page_answer_end_test.dart';

/// Whether the page rests at the chat's end or goes along with what grows there.
void _restsOrGoesAlong() {
  // The server's newer copy comes after the chat was opened from what is stored.
  group('a stored chat open at its end', () {
    ChatMessage said(String id, String role, String content) => ChatMessage(
      id: id,
      role: role,
      content: content,
      timestamp: DateTime.utc(2026, 7, 13),
    );
    final asked = said('q', 'user', 'markAskedx tides?');
    final answered = said('a', 'assistant', '${_answer(20)}\n\nmarkEndx');
    final later = said('q2', 'user', 'markLaterx and tomorrow?');

    Future<Map<String, double>> opened(
      WidgetTester tester,
      ProviderContainer app,
      List<ChatMessage> messages,
    ) async {
      app
          .read(activeConversationProvider.notifier)
          .set(_chat('read').copyWith(messages: messages));
      await _settle(tester);
      return _lines(tester);
    }

    Finder toLatest() => find.bySemanticsLabel(_toLatest).hitTestable();
    for (final (what, copy) in <(String, List<ChatMessage>)>[
      (
        'suggestions',
        [
          asked,
          answered.copyWith(
            followUps: const ['When is low tide?', 'And in winter?', 'Why?'],
          ),
        ],
      ),
      (
        'a longer answer',
        [
          asked,
          answered.copyWith(content: '${answered.content}\n\n${_answer(9)}'),
        ],
      ),
      (
        'one more turn',
        [asked, answered, later, said('a2', 'assistant', _answer(9))],
      ),
      (
        'a question from another device, whose answer is being written',
        [
          asked,
          answered,
          later,
          said('a2', 'assistant', _answer(1)).copyWith(isStreaming: true),
        ],
      ),
    ]) {
      testWidgets('stays with $what, and has the way down', (tester) async {
        final (:app, :close) = await _open(tester, realCore: true);
        final chat = app.read(chatMessagesProvider.notifier);
        try {
          final before = await opened(tester, app, [asked, answered]);
          check(before).containsKey('markEndx');
          check(toLatest().evaluate()).isEmpty();

          app
              .read(activeConversationProvider.notifier)
              .set(
                _chat('read').copyWith(
                  messages: copy,
                  updatedAt: DateTime.utc(2026, 7, 14),
                ),
              );
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            final now = _lines(tester);
            check(
              because: 'frame $frame',
              {for (final line in before.keys) line: now[line]},
            ).deepEquals(before);
          }
          check(chat.state).length.equals(copy.length);
          if (copy.last.isStreaming) {
            chat.appendToLastMessage('\n\n${_answer(9)}');
            await _settle(tester);
            check(_lines(tester)['markEndx']).equals(before['markEndx']);
          }
          await _settle(tester);
          check(toLatest().evaluate()).isNotEmpty();

          await tester.tap(toLatest());
          await _settle(tester);
          check(toLatest().evaluate()).isEmpty();
          if (copy.last.isStreaming) {
            // At the end again, it goes along.
            chat.appendToLastMessage('\n\nmarkNowx');
            await _settle(tester);
            check(_lines(tester)).containsKey('markNowx');
          }
        } finally {
          await close();
        }
      });
    }

    // As the buttons under a message ask for it, with the server writing on.
    final failed = answered.copyWith(
      error: const ChatMessageError(content: 'It broke off.'),
    );
    for (final (what, last, start)
        in <(String, ChatMessage, FutureOr<void> Function(ProviderContainer))>[
          (
            'the answer is asked for again',
            answered,
            (app) => regenerateHistoricalMessageById(app, 'a'),
          ),
          (
            'a failed answer is asked for again',
            failed,
            (app) => regenerateHistoricalMessageById(app, 'a'),
          ),
          (
            'the answer is to go on',
            answered,
            (app) => app
                .read(chatMessagesProvider.notifier)
                .updateMessageById(
                  'a',
                  (answer) => answer.copyWith(isStreaming: true),
                ),
          ),
          (
            'the question is edited and sent',
            answered,
            (app) => resendEditedUserMessage(
              app,
              messageId: 'q',
              newText: 'markEditedx and in winter?',
              isCancelled: () => false,
            ),
          ),
        ]) {
      testWidgets('goes along with the new words where $what', (tester) async {
        final (:app, :close) = await _open(tester, realCore: true);
        final chat = app.read(chatMessagesProvider.notifier);
        final server = _WritingServer();
        app.read(_client).dio
          ..httpClientAdapter = server
          ..interceptors.clear();
        try {
          app
              .read(activeConversationProvider.notifier)
              .set(_chat('stored').copyWith(messages: [asked, last]));
          await _settle(tester);
          check(_lines(tester)).containsKey('markEndx');

          Future.sync(() => start(app)).ignore();
          await _settle(tester);
          check(chat.state.last.isStreaming).isTrue();
          chat.appendToLastMessage('\n\n${_answer(12)}\n\nmarkNowx');
          await _settle(tester);
          check(_lines(tester)).containsKey('markNowx');
        } finally {
          server.end();
          await _settle(tester);
          chat.finishStreaming();
          await _settle(tester);
          await close();
        }
      });
    }

    for (final frames in [1, 40]) {
      testWidgets('opens at the place it was left at, where '
          'the turn comes $frames frames after an older copy', (tester) async {
        final (:app, :close) = await _open(tester, realCore: true);
        final active = app.read(activeConversationProvider.notifier);
        final running = said('a2', 'assistant', _answer(9)).copyWith(
          isStreaming: true,
        );
        app.read(chatMessagesProvider.notifier).answersAskedHere.add(running);
        try {
          await opened(tester, app, [asked, answered, later, running]);
          final list = find.byType(ChatTimelineViewport);
          for (var i = 0; !_lines(tester).containsKey('markLaterx'); i++) {
            check(i).isLessThan(60);
            await tester.timedDragFrom(
              tester.getCenter(list),
              const Offset(0, 150),
              const Duration(milliseconds: 160),
            );
            await _settle(tester);
          }
          final finger = await tester.startGesture(tester.getCenter(list));
          // What a drag needs to begin with moves nothing.
          await finger.moveBy(const Offset(0, -20));
          await tester.pump(const Duration(milliseconds: 16));
          await finger.moveBy(
            Offset(0, 118 - _lines(tester)['markLaterx']!),
          );
          await tester.pump(const Duration(milliseconds: 400));
          await finger.up();
          await _settle(tester);
          check(_lines(tester)['markLaterx']!).isCloseTo(118, 1);
          final left = _lines(tester);

          active.set(
            _chat('next').copyWith(
              messages: [said('n', 'assistant', 'markNextx At noon.')],
            ),
          );
          await _settle(tester);
          void back(List<ChatMessage> messages, int day) => active.set(
            _chat('read').copyWith(
              messages: messages,
              updatedAt: DateTime.utc(2026, 7, day),
            ),
          );
          back([asked, answered], 14);
          for (var i = 0; i < frames; i++) {
            await tester.pump(const Duration(milliseconds: 16));
          }
          back([asked, answered, later, running], 15);
          await tester.pump(const Duration(milliseconds: 16));
          for (var i = 0; i < 30; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            final now = _lines(tester);
            if (now.isEmpty) {
              check(because: 'hidden for a moment only', i).isLessThan(8);
            } else {
              check(
                because: 'frame $i',
                now['markLaterx'],
              ).equals(left['markLaterx']);
            }
          }
        } finally {
          app.read(chatMessagesProvider.notifier).finishStreaming();
          await close();
        }
      });
    }

    testWidgets('stays at its end in every frame, where an earlier answer gets '
        'its height only then, and in pieces', (tester) async {
      final (:app, :close) = await _open(tester, realCore: true);
      void show(String earlier, int day) => app
          .read(activeConversationProvider.notifier)
          .set(
            _chat('read').copyWith(
              updatedAt: DateTime.utc(2026, 7, day),
              messages: [
                asked,
                said('a', 'assistant', earlier),
                for (var i = 0; i < 5; i++) ...[
                  said('q$i', 'user', 'And then?'),
                  said('a$i', 'assistant', 'markShort${i}x At six.'),
                ],
              ],
            ),
          );
      double height() {
        final metrics = tester
            .widget<ChatTimelineViewport>(find.byType(ChatTimelineViewport))
            .controller
            .metrics!;
        return metrics.maxScrollExtent - metrics.minScrollExtent;
      }

      try {
        show('So.', 14);
        await _settle(tester);
        final before = _lines(tester);
        check(before).containsKey('markShort4x');

        show(_answer(137), 15);
        final heights = <double>{};
        for (var frame = 0; frame < 40; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          heights.add(height());
          final now = _lines(tester);
          check(
            because: 'frame $frame',
            {for (final line in before.keys) line: now[line]},
          ).deepEquals(before);
        }
        check(because: 'it comes in pieces', heights.length).isGreaterThan(3);
      } finally {
        await close();
      }
    });

    for (final (whose, begin) in <(String, void Function(WidgetTester, ProviderContainer))>[
      ('the sidebar\'s', (_, app) => startNewChat(app)),
      (
        'the page\'s',
        (tester, _) =>
            (tester.state(find.byType(ChatPage)) as dynamic).startNewChat(),
      ),
    ]) {
      testWidgets('is as it was left where $whose New Chat came between', (
        tester,
      ) async {
        final (:app, :close) = await _open(tester, realCore: true);
        try {
          await opened(tester, app, [asked, answered]);
          for (final up in [false, true, false]) {
            if (up) {
              await tester.timedDragFrom(
                tester.getCenter(find.byType(ChatTimelineViewport)),
                const Offset(0, 300),
                const Duration(milliseconds: 160),
              );
              await _settle(tester);
            } else if (toLatest().evaluate().isNotEmpty) {
              await tester.tap(toLatest());
              await _settle(tester);
            }
            final left = _lines(tester);
            check(left.containsKey('markEndx')).equals(!up);

            begin(tester, app);
            await _settle(tester);
            check(app.read(activeConversationProvider)).isNull();
            check(_lines(tester)).isEmpty();

            check(await opened(tester, app, [asked, answered])).deepEquals(left);
            await _settle(tester);
            check(toLatest().evaluate().length).equals(up ? 1 : 0);
          }
        } finally {
          await close();
        }
      });
    }

    testWidgets('is as it was left where a chat without messages came between, '
        'the way down as well', (tester) async {
      final (:app, :close) = await _open(tester, realCore: true);
      final active = app.read(activeConversationProvider.notifier);
      final chat = app.read(chatMessagesProvider.notifier);
      final running = answered.copyWith(isStreaming: true);
      chat.answersAskedHere.add(running);
      try {
        await opened(tester, app, [asked, running]);
        await tester.timedDragFrom(
          tester.getCenter(find.byType(ChatTimelineViewport)),
          const Offset(0, 300),
          const Duration(milliseconds: 160),
        );
        await _settle(tester);
        for (final goesAlong in [false, true]) {
          if (goesAlong) {
            await tester.tap(toLatest());
            await _settle(tester);
          }
          final left = _lines(tester);
          check(left.containsKey('markEndx')).equals(goesAlong);
          active.set(_chat('empty'));
          await _settle(tester);
          check(_lines(tester)).isEmpty();
          await opened(tester, app, [asked, running]);
          check(_lines(tester)).deepEquals(left);
          check(toLatest().evaluate().length).equals(goesAlong ? 0 : 1);
        }
      } finally {
        chat.finishStreaming();
        await close();
      }
    });

    testWidgets('stays as a list of tasks comes over its end and goes', (
      tester,
    ) async {
      final (:app, :close) = await _open(tester, realCore: true);
      double field() => tester.getTopLeft(find.byType(TextField)).dy;
      try {
        final before = await opened(tester, app, [asked, answered]);
        final at = field();
        for (final tasks in [
          for (final count in [3, 0, 5, 1, 0]) [
            for (var i = 0; i < count; i++)
              {'id': '$i', 'content': 'Look at the tide', 'status': 'pending'},
          ],
        ]) {
          app
              .read(activeConversationProvider.notifier)
              .set(
                _chat('read').copyWith(
                  messages: [asked, answered],
                  metadata: {
                    ..._chat('read').metadata,
                    kOpenWebUiTasksMetadataKey: tasks,
                  },
                ),
              );
          await _settle(tester);
          check(find.byType(ExpansionTile).evaluate().length)
              .equals(tasks.isEmpty ? 0 : 1);
          check(field()).equals(at);
          check(because: '${tasks.length} tasks', _lines(tester))
              .deepEquals(before);
          check(because: '${tasks.length} tasks', toLatest().evaluate())
              .isEmpty();
        }
      } finally {
        await close();
      }
    });

    testWidgets('goes along again with an answer it was left going along with', (
      tester,
    ) async {
      final (:app, :close) = await _open(tester, realCore: true);
      final active = app.read(activeConversationProvider.notifier);
      final chat = app.read(chatMessagesProvider.notifier);
      final running = answered.copyWith(isStreaming: true);
      chat.answersAskedHere.add(running);
      try {
        final left = await opened(tester, app, [asked, running]);
        check(left).containsKey('markEndx');
        active.set(
          _chat('next').copyWith(
            messages: [said('n', 'assistant', 'markNextx At noon.')],
          ),
        );
        await _settle(tester);
        await opened(tester, app, [
          asked,
          running.copyWith(
            content: '${running.content}\n\n${_answer(9)}\n\nmarkMorex',
          ),
        ]);
        check(_lines(tester)).containsKey('markMorex');
        chat.appendToLastMessage('\n\n${_answer(9)}\n\nmarkNowx');
        await _settle(tester);
        check(_lines(tester)).containsKey('markNowx');
      } finally {
        chat.finishStreaming();
        await close();
      }
    });

    testWidgets('brings a question that is edited here to the top, as one that '
        'is sent, and it stays there', (tester) async {
      final (:app, :close) = await _open(tester, realCore: true);
      final chat = app.read(chatMessagesProvider.notifier);
      final server = _WritingServer();
      app.read(_client).dio
        ..httpClientAdapter = server
        ..interceptors.clear();
      final list = find.byType(ChatTimelineViewport);
      double top(String mark) => _lines(tester)[mark]!;
      try {
        // Where a question that is sent goes.
        await tester.enterText(find.byType(TextField), 'markSentx tides?');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
        await _settle(tester);
        final sent = top('markSentx');
        chat.finishStreaming();
        await _settle(tester);

        app
            .read(activeConversationProvider.notifier)
            .set(
              _chat('stored').copyWith(
                messages: [
                  said('q0', 'user', 'And before?'),
                  said('a0', 'assistant', _answer(9)),
                  asked,
                  answered,
                ],
              ),
            );
        await _settle(tester);
        for (var i = 0; !_lines(tester).containsKey('markAskedx'); i++) {
          check(i).isLessThan(40);
          await tester.timedDragFrom(
            tester.getCenter(list),
            const Offset(0, 200),
            const Duration(milliseconds: 160),
          );
          await _settle(tester);
        }
        await tester
            .widget<ConduitContextMenu>(
              find
                  .ancestor(
                    of: find.text(asked.content),
                    matching: find.byType(ConduitContextMenu),
                  )
                  .first,
            )
            .actions
            .singleWhere((it) => it.label == AppLocalizationsEn().edit)
            .onSelected();
        await _settle(tester);
        final editor = find.descendant(
          of: list,
          matching: find.byType(TextField),
        );
        await tester.enterText(editor, 'markEditedx and in winter?');
        await tester.tap(find.text(AppLocalizationsEn().save));
        await _settle(tester);
        check(chat.state.last.isStreaming).isTrue();
        check(top('markEditedx')).isCloseTo(sent, 1);

        chat.appendToLastMessage(_answer(20));
        await _settle(tester);
        check(top('markEditedx')).isCloseTo(sent, 1);
      } finally {
        server.end();
        await _settle(tester);
        chat.finishStreaming();
        await _settle(tester);
        await close();
      }
    });

    testWidgets('shows the end of another version of its answer, and stays there '
        'with a question from another device', (tester) async {
      final (:app, :close) = await _open(tester, realCore: true);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        await opened(tester, app, [asked, answered]);
        final other = said('b', 'assistant', '${_answer(14)}\n\nmarkOtherx');
        chat.setMessages([asked, other]);
        await _settle(tester);
        final before = _lines(tester);
        check(before).containsKey('markOtherx');

        app
            .read(activeConversationProvider.notifier)
            .set(
              _chat('read').copyWith(
                messages: [
                  asked,
                  other,
                  later,
                  said('a2', 'assistant', _answer(9)).copyWith(
                    isStreaming: true,
                  ),
                ],
                updatedAt: DateTime.utc(2026, 7, 14),
              ),
            );
        await _settle(tester);
        check(_lines(tester)['markOtherx']).equals(before['markOtherx']);
      } finally {
        await close();
      }
    });

    // The rows come from the store, and the server's task list says a moment
    // later that the answer is being written.
    testWidgets('stays with a question from another device whose answer is only '
        'then known to be written', (tester) async {
      final (:app, :close) = await _open(tester, realCore: true);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        final before = await opened(tester, app, [asked, answered]);
        void copy(ChatMessage answer) => app
            .read(activeConversationProvider.notifier)
            .set(
              _chat('read').copyWith(
                messages: [asked, answered, later, answer],
                updatedAt: DateTime.utc(2026, 7, 14),
              ),
            );
        final answer = said('a2', 'assistant', '');
        copy(answer);
        await tester.pump(const Duration(milliseconds: 100));
        copy(answer.copyWith(isStreaming: true));
        await tester.pump(const Duration(milliseconds: 100));
        check(chat.state.last.isStreaming).isTrue();
        chat.appendToLastMessage(_answer(9));
        await _settle(tester);
        check(_lines(tester)['markEndx']).equals(before['markEndx']);
        check(toLatest().evaluate()).isNotEmpty();
      } finally {
        await close();
      }
    });

    // In a test a stored text is prepared at once: the row's word for it is
    // given here.
    testWidgets('goes to the end of an answer whose text comes after it opened, '
        'and stays there', (tester) async {
      final (:app, :close) = await _open(tester, realCore: true);
      void copy(ChatMessage answer) => app
          .read(activeConversationProvider.notifier)
          .set(
            _chat('read').copyWith(
              messages: [asked, answer],
              updatedAt: DateTime.utc(2026, 7, 14),
            ),
          );
      BuildContext answer() =>
          tester.element(find.byType(AssistantMessageWidget).last);
      try {
        await opened(tester, app, [asked, answered.copyWith(content: 'So.')]);
        AnswerComesNotification(answer()).dispatch(answer());
        await tester.pump();
        copy(answered);
        await _settle(tester);
        final before = _lines(tester);
        check(before).containsKey('markEndx');

        AnswerWholeNotification(answer()).dispatch(answer());
        await tester.pump();
        copy(answered.copyWith(followUps: const ['Why?', 'And in winter?']));
        await _settle(tester);
        check(find.text('Why?', skipOffstage: false).evaluate()).isNotEmpty();
        check(_lines(tester)['markEndx']).equals(before['markEndx']);
      } finally {
        await close();
      }
    });

    testWidgets('shows what was said to the voice and its reply', (
      tester,
    ) async {
      final (:app, :close) = await _open(tester, realCore: true);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        await opened(tester, app, [asked, answered]);
        final reply = said('a2', 'assistant', 'markReplyx At six.');
        chat
          ..answersAskedHere.add(reply.copyWith(isStreaming: true))
          ..addMessages([later, reply]);
        await _settle(tester);
        check(_lines(tester)).containsKey('markReplyx');

        final before = _lines(tester);
        chat.addMessage(said('q3', 'user', 'And then?'));
        await _settle(tester);
        check(_lines(tester)['markReplyx']).equals(before['markReplyx']);
      } finally {
        await close();
      }
    });

    testWidgets('goes along with an answer that is being written as it opens', (
      tester,
    ) async {
      final (:app, :close) = await _open(tester, realCore: true);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        await opened(tester, app, [
          asked,
          answered.copyWith(isStreaming: true),
        ]);
        chat.appendToLastMessage('\n\n${_answer(9)}\n\nmarkNowx');
        await _settle(tester);
        check(_lines(tester)).containsKey('markNowx');
      } finally {
        await close();
      }
    });
  });
}

/// Leaves the request for an answer open, as a server that writes one does.
class _WritingServer implements HttpClientAdapter {
  final _over = Completer<ResponseBody>();

  void end() => _over.complete(ResponseBody.fromString('{}', 503));

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async => options.path.contains('completions')
      ? _over.future
      : ResponseBody.fromString(
          '{}',
          200,
          headers: {
            'content-type': ['application/json'],
          },
        );

  @override
  void close({bool force = false}) {}
}
