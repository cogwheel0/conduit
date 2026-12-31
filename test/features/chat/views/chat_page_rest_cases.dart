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
