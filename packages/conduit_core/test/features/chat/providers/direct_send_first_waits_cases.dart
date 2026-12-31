part of 'direct_send_turn_started_test.dart';

/// The end of a stopped answer that is still to be stored.
final class _OwesAStop extends ChatMessagesNotifier {
  Completer<bool>? owed;

  @override
  Future<bool>? settlePendingStoppedAnswers({
    required String chatId,
    required Object? database,
    required Object? api,
    required Object? authSessionEpoch,
  }) => owed?.future;
}

/// What becomes of a message to a Direct model when something changes in the
/// waits before its connection is looked up.
void _firstWaitsCases() {
  const harbor = Model(id: 'harbor', name: 'Harbor');

  DirectConnectionProfile connection({
    String name = 'Local provider',
    String baseUrl = 'http://localhost:11434',
  }) => DirectConnectionProfile(
    id: 'profile-one',
    name: name,
    adapterKey: kOllamaAdapterKey,
    baseUrl: baseUrl,
  );

  /// A chat whose first question is answered.
  Future<ProviderContainer> answered(
    _WaitingAdapter adapter,
    _OwesAStop messages,
  ) async {
    final container = _directContainer(adapter, messages: () => messages);
    await container.read(directConnectionProfilesProvider.future);
    final sent = durableSend(container, 'Any herons?', null);
    await adapter.asked.future;
    adapter.events
      ..add(const DirectContentDelta('Two.'))
      ..add(const DirectStreamDone());
    await adapter.finish();
    await sent;
    adapter.prepareNextRun();
    return container;
  }

  final waits =
      <
        (
          String,
          void Function() Function(
            ProviderContainer,
            _WaitingAdapter,
            _OwesAStop,
          ),
        )
      >[
        (
          'the connection lists its models',
          (container, adapter, _) {
            // As after a start: the chat names its model, and nobody listed it.
            container
                .read(directModelRegistryProvider)
                .removeProfile('profile-one');
            container.read(selectedModelProvider.notifier).set(null);
            final listing = adapter.listing = Completer();
            return () => listing.complete([DirectRemoteModel(id: 'model-one')]);
          },
        ),
        (
          'a stopped answer is stored',
          (_, _, messages) {
            final owed = messages.owed = Completer();
            return () {
              messages.owed = null;
              owed.complete(true);
            };
          },
        ),
      ];

  // A queued message has none of these waits: it goes once they are over, to
  // the model shown then.
  final ways = <(String, Future<void> Function(ProviderContainer))>[
    ('a message', (c) => durableSend(c, 'And egrets?', null)),
    (
      'an edit',
      (c) => resendEditedUserMessage(
        c,
        messageId: c.read(chatMessagesProvider).first.id,
        newText: 'Any egrets?',
      ),
    ),
    (
      'Regenerate',
      (c) => regenerateHistoricalMessageById(
        c,
        c.read(chatMessagesProvider).last.id,
      ),
    ),
  ];

  Future<void> save(ProviderContainer container, DirectConnectionProfile to) =>
      container.read(directConnectionProfilesProvider.notifier).upsert(to);

  final changes = <(String, bool, Future<void> Function(ProviderContainer))>[
    (
      'another model is picked',
      true,
      (c) async {
        c.read(selectedModelProvider.notifier).set(harbor);
        c.read(isManualModelSelectionProvider.notifier).set(true);
      },
    ),
    (
      'the connection is renamed',
      true,
      (c) => save(c, connection(name: 'Reed bed')),
    ),
    (
      'the connection is given another address',
      false,
      (c) => save(c, connection(baseUrl: 'http://localhost:11999')),
    ),
    (
      'the connection is removed',
      false,
      (c) => c
          .read(directConnectionProfilesProvider.notifier)
          .remove('profile-one'),
    ),
  ];

  for (final (wait, begin) in waits) {
    for (final end in ['it goes', 'it is refused', 'the chat is left']) {
      test('a page shows a message at once while $wait, until $end', () async {
        final adapter = _WaitingAdapter();
        final messages = _OwesAStop();
        final container = await answered(adapter, messages);
        final before = container.read(chatMessagesProvider);
        List<String> shown() => [
          for (final message in container.read(shownChatMessagesProvider))
            message.id,
        ];
        final release = begin(container, adapter, messages);

        ChatSendPlaceholderHandle? placed;
        Object? failed;
        final ahead = showTurnOnItsWay(
          container,
          message: 'And egrets?',
          owner: captureChatSendOwner(container),
          files: const [],
        )!;
        final sent = durableSend(
          container,
          'And egrets?',
          null,
          shownAhead: ahead,
          onAssistantPlaceholderCreated: (handle) => placed = handle,
        ).catchError((Object error) => failed = error).whenComplete(ahead.over);
        await pumpEventQueue();

        final turn = [ahead.userMessageId, ahead.assistantMessageId];
        final ids = [for (final message in before) message.id];
        check(shown()).deepEquals([...ids, ...turn]);
        // It isn't in the chat yet.
        check([
          for (final message in container.read(chatMessagesProvider))
            message.id,
        ]).deepEquals(ids);
        check(placed).isNull();

        switch (end) {
          case 'the chat is left':
            startNewChat(container);
            check(shown()).isEmpty();
          case 'it is refused':
            await container
                .read(directConnectionProfilesProvider.notifier)
                .remove('profile-one');
        }
        release();
        await Future.any([sent, adapter.asked.future]);
        if (end == 'it goes') {
          check(placed!.userMessageId).equals(turn.first);
          check(container.read(turnOnItsWayProvider)).isNull();
          check(shown()).deepEquals([...ids, ...turn]);
          check(container.read(chatMessagesProvider)).length.equals(4);
          adapter.events
            ..add(const DirectContentDelta('Three.'))
            ..add(const DirectStreamDone());
        }
        unawaited(adapter.finish());
        await sent;
        check(failed == null).equals(end == 'it goes');
        check(shown()).deepEquals([
          if (end != 'the chat is left') ...ids,
          if (end == 'it goes') ...turn,
        ]);
      });
    }
  }

  for (final (wait, begin) in waits) {
    for (final (way, send) in ways) {
      // The answer it takes the place of ended long ago.
      if (way == 'Regenerate' && wait == 'a stopped answer is stored') continue;
      for (final (what, goes, change) in changes) {
        test('$way ${goes ? 'goes to the model it was sent to' : 'is refused'} '
            'when $what while $wait', () async {
          for (final after in [0, 1, 2, 3, 5, 8, 13, 21, 34, 55, 80]) {
            final adapter = _WaitingAdapter();
            final messages = _OwesAStop();
            final container = await answered(adapter, messages);
            final before = container.read(chatMessagesProvider);
            final release = begin(container, adapter, messages);

            Object? failed;
            final sent = () async {
              try {
                await send(container);
              } on Object catch (error) {
                failed = error;
              }
            }();
            for (var step = 0; step < after; step++) {
              await null;
            }
            await change(container);
            release();
            await Future.any([sent, adapter.asked.future]);
            adapter.events
              ..add(const DirectContentDelta('Three.'))
              ..add(const DirectStreamDone());
            unawaited(adapter.finish());
            await sent;

            final because = 'after $after';
            if (goes) {
              check(because: because, failed).isNull();
              check(because: because, adapter.requests).length.equals(2);
              check(
                because: because,
                adapter.requests.last.remoteModelId,
              ).equals('model-one');
              if (what == 'another model is picked') {
                check(
                  because: because,
                  container.read(selectedModelProvider),
                ).equals(harbor);
              }
            } else {
              check(because: because, failed).isNotNull();
              check(because: because, adapter.requests).length.equals(1);
              check(because: because, [
                for (final message in container.read(chatMessagesProvider))
                  message.content,
              ]).deepEquals([for (final message in before) message.content]);
            }
          }
        });
      }
    }
  }
}
