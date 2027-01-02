part of 'hermes_session_parity_test.dart';

/// A whole answer as the gateway's events tell it, be there a drop or not.
void _answerSegmentCases() {
  group('an answer with tools in it keeps the words before them, and each '
      'thought at its place', () {
    final cases = [
      for (final entry
          in (jsonDecode(
                File('test/fixtures/hermes_answer_segments.json')
                    .readAsStringSync(),
              ) as Map)['cases']
              as List)
        entry as Map,
    ];

    /// The message at the end of [entry]'s turn. With [dropAfter],
    /// the socket drops after that many events, and the gateway replays the
    /// rest on the next one, or says that it no longer has them ([lost]).
    Future<ChatMessage> answer(Map entry, {int? dropAfter, int lost = 0}) async {
      final gateway = _Gateway(epoch: 'ep-1')..running = true;
      final service = _service(gateway);
      final acknowledged = Completer<void>();
      gateway.handler = (method, _) {
        if (method == 'prompt.submit') {
          scheduleMicrotask(() => scheduleMicrotask(acknowledged.complete));
        }
        return method == 'config.get'
            ? const {'value': 'medium', 'display': 'show'}
            : null;
      };
      final response = await service.streamDesktopResponse(
        HermesChatInput.text('When do the boats leave?'),
        sessionId: 'stored-1',
        options: const HermesDesktopSessionOptions(),
      );
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026),
      );
      final done = dispatchHermesTurn(
        startTurn: (_) async => response,
        sensitiveValues: const [],
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        appendContent: (text) =>
            message = message.copyWith(content: message.content + text),
        replaceContent: (text) => message = withCorrectedText(message, text),
        appendStatus: (_) {},
        updateMessage: (update) => message = update(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );
      await acknowledged.future;
      final events = [
        gateway.numbered('message.start', {'turn_id': 'turn-1'}),
        for (final event in entry['events'] as List)
          gateway.numbered(
            (event as List).first as String,
            Map<String, Object?>.from(event.last as Map),
          ),
        gateway.numbered('session.info', {'running': false}),
      ];
      final live = dropAfter == null ? events.length : dropAfter + 1;
      events.take(live).forEach(gateway.send);
      if (dropAfter != null) {
        final rest = events.skip(live + lost).toList();
        gateway.handler = (method, _) => method == 'session.events.since'
            ? {
                'events': lost > 0 ? <Object?>[] : rest,
                'truncated': lost > 0,
                'epoch': 'ep-1',
              }
            : null;
        await gateway.drop();
        if (lost > 0) {
          while (gateway.calls('session.events.since').isEmpty) {
            await pumpEventQueue();
          }
          await pumpEventQueue();
          rest.forEach(gateway.send);
        }
      }
      await done;
      check(message.error).isNull();
      // What an older gateway is asked would be written to the user's settings.
      check(gateway.calls('config.set').map((params) => params['key']))
          .not((keys) => keys.contains('show_reasoning'));
      return message;
    }

    for (final entry in cases) {
      test('${entry['name']}', () async {
        final events = (entry['events'] as List).length;
        for (final at in [null, for (var i = 0; i < events; i++) i]) {
          final message = await answer(entry, dropAfter: at);
          final because = at == null ? 'no drop' : 'a drop after event $at';
          check(because: because, message.content)
              .equals(entry['answer'] as String);
          check(because: because, [
            for (final piece
                in HermesAnswerPieces()
                    .of([message], chatId: 'local:hermes_s1', shown: false)
                    .single)
              piece.text,
          ]).deepEquals(
            entry['pieces'] as List? ??
                (entry['answer'] as String).split('\n\n'),
          );
          check(because: because, [
            for (final thought in hermesThoughtsOf(message.metadata))
              [thought.at, thought.text],
          ]).deepEquals(entry['thoughts'] as List? ?? const []);
        }
      });
    }

    test('and a last sentence whose start was lost with the socket', () async {
      final entry = cases.first;
      // Lost: the second sentence's only delta, or the tool before it too.
      check((await answer(entry, dropAfter: 5, lost: 1)).content)
          .equals(entry['answer'] as String);
      check((await answer(entry, dropAfter: 3, lost: 3)).content)
          .equals(entry['answer'] as String);
    });
  });
}
