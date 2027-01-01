part of 'hermes_switch_while_writing_test.dart';

/// When another connection is chosen.
enum _Switched {
  /// Hermes has nothing of the question yet.
  before,

  /// It has cut its session for the question, which isn't there yet.
  cut,

  /// It has the question, and has said nothing.
  asked,

  /// It writes the answer.
  writing,
}

const _was = ['Snacks?', 'Rolls.', 'Drinks?', 'Lemonade.'];

List<Map<String, Object?>> _wasThere() => [
  for (final (at, words) in _was.indexed)
    {
      'id': 11 + at,
      'role': at.isEven ? 'user' : 'assistant',
      'content': words,
    },
];

extension on _App {
  /// A chat of Hermes's own list.
  void _opensHermesChat() => app.read(activeConversationProvider.notifier).set(
    markNativeHermesConversation(
      Conversation(
        id: 'local:hermes_stored-1',
        title: 'Synthetic picnic',
        createdAt: DateTime(2026, 11, 7),
        updatedAt: DateTime(2026, 11, 7),
        metadata: {
          'backend': 'hermes',
          'hermesSessionId': 'stored-1',
          kHermesConnectionIdentityMetadataKey:
              ?hermesConnectionIdentityInUse(app),
        },
        messages: [
          for (final (at, words) in _was.indexed)
            ChatMessage(
              id: 'm$at',
              role: at.isEven ? 'user' : 'assistant',
              content: words,
              timestamp: DateTime(2026, 11, 7),
            ),
        ],
      ),
    ),
  );
}

/// An answer asked for again, or its question edited, as another connection is chosen.
void _askedAgainCases(String wire, _Hermes Function() hermes) {
  final overApi = wire == 'an API server';
  for (final edits in [false, true]) {
    for (final when in _Switched.values) {
      // The older wire cuts with the question itself, an API server not at all.
      if (when == _Switched.cut && wire != 'a session authority') continue;
      fakeTimeTest('over $wire, ${edits ? 'an edited question' : 'a Regenerate'}, and '
          'another connection chosen ${when.name}', () async {
        final it = _App(hermes());
        final gateway = it.hermes is _Gateway ? it.hermes as _Gateway : null;
        gateway?.stored.transcript = _wasThere();
        await it._start();
        it._opensHermesChat();
        await pumpEventQueue();
        final held = Completer<void>();
        switch (when) {
          case _Switched.before:
            gateway?.stored.hold = held;
            if (overApi) (it.hermes as _ApiServer).making = held;
          case _Switched.cut:
            gateway!.cutting = held;
          case _Switched.asked || _Switched.writing:
        }
        Object? told;
        final asked = (edits
                ? resendEditedUserMessage(
                    it.app,
                    messageId: 'm2',
                    newText: 'Juice?',
                  )
                : regenerateHistoricalMessageById(it.app, 'm3'))
            .then<void>((_) {}, onError: (Object error) => told = error);
        await pumpEventQueue();
        if (when == _Switched.writing) {
          it.hermes.says('Half ');
          await pumpEventQueue();
        }
        final question = edits ? 'Juice?' : 'Drinks?';
        final hasIt = when != _Switched.before;
        check(it.hermes.asked.length).equals(
          when == _Switched.asked || when == _Switched.writing ? 1 : 0,
        );

        final harbour = it.connections.connections.first;
        final switching = it.switchTo(_pier);
        await pumpEventQueue();
        if (!held.isCompleted) held.complete();
        await switching;
        await asked;
        await pumpEventQueue();

        check(it.hermes.wasStopped).isFalse();
        check(it.hermes.asked).deepEquals([if (hasIt) question]);
        // Nobody asked for it on the other connection.
        check(told).isNull();
        // A chat of the other Hermes's list closes, whatever goes on in it.
        check(it.app.read(activeConversationProvider)).isNull();
        final (:scope, :store) = hermesChatDrafts(
          it.app.read,
          HermesConnectionStore.draftOwner(harbour)!,
        );
        final draft = await store.read(scope, 'local:hermes_stored-1');
        edits && !hasIt
            ? check(draft).isNotNull().contains(question)
            : check(draft).isNull();
        if (gateway == null) return;
        List<Object?> rows() => [
          for (final row in gateway.stored.transcript) row['content'],
        ];
        if (!hasIt) {
          check(rows()).deepEquals(_was);
          return;
        }
        it.hermes
          ..says('a glass of water.')
          ..ends();
        check(rows()).deepEquals([
          'Snacks?',
          'Rolls.',
          question,
          '${when == _Switched.writing ? 'Half ' : ''}a glass of water.',
        ]);
      });
    }
  }
  for (final ended in [false, if (!overApi) true]) {
    fakeTimeTest("over $wire, an answer left in a chat of Hermes's own list is "
        '${ended ? 'let be, ended by then,' : 'stopped'} once its connection is deleted',
        () async {
      final it = _App(hermes());
      if (it.hermes case final _Gateway gateway) {
        gateway.stored.transcript = _wasThere();
      }
      await it._start();
      it._opensHermesChat();
      await pumpEventQueue();
      regenerateHistoricalMessageById(it.app, 'm3').ignore();
      await pumpEventQueue();
      it.hermes.says('Half ');
      await pumpEventQueue();
      await it.switchTo(_pier);
      if (ended) it.hermes.ends();
      check(it.hermes.wasStopped).isFalse();
      await it.connections.deleteConnection(_harbour);
      await pumpEventQueue();
      check(it.hermes.wasStopped).equals(!ended);
    });
  }
}
