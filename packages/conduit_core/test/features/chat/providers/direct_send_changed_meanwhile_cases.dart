part of 'direct_send_turn_started_test.dart';

/// What becomes of a message to a Direct model when something changes while it
/// is prepared.
void _changedMeanwhileCases() {
  /// Sends, and lets [change] happen [after] so many steps of that, then the
  /// answer be given if it was asked for. What the send threw, if it did.
  Future<Object?> changedMeanwhile(
    ProviderContainer container,
    _WaitingAdapter adapter,
    int after,
    void Function() change, {
    Future<void> Function()? ask,
  }) async {
    Object? failed;
    var over = false;
    final send = () async {
      try {
        await (ask?.call() ?? durableSend(container, 'Any herons?', null));
      } on Object catch (error) {
        failed = error;
      }
      over = true;
    }();
    for (var step = 0; step < after; step++) {
      await null;
    }
    change();
    while (!over && !adapter.asked.isCompleted) {
      await pumpEventQueue(times: 1);
    }
    adapter.events
      ..add(const DirectContentDelta('Two.'))
      ..add(const DirectStreamDone());
    unawaited(adapter.finish());
    await send;
    return failed;
  }

  test('a message goes to the Direct model it was sent to, whichever is chosen '
      'while it is prepared', () async {
    for (var after = 0; after < 80; after++) {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      final sentTo = container.read(selectedModelProvider);
      final failed = await changedMeanwhile(
        container,
        adapter,
        after,
        () => container
            .read(selectedModelProvider.notifier)
            .set(const Model(id: 'harbor', name: 'Harbor')),
      );
      check(because: 'after $after', failed).isNull();
      check(because: 'after $after', adapter.requests).length.equals(1);
      final answer = container.read(chatMessagesProvider).last;
      check(because: 'after $after', answer.content).equals('Two.');

      // Its Regenerate asks, or says why it doesn't.
      adapter.prepareNextRun();
      container.read(selectedModelProvider.notifier).set(sentTo);
      final again = await changedMeanwhile(
        container,
        adapter,
        after,
        () => container
            .read(selectedModelProvider.notifier)
            .set(const Model(id: 'harbor', name: 'Harbor')),
        ask: () => regenerateHistoricalMessageById(container, answer.id),
      );
      check(
        because: 'after $after',
        (again != null) != (adapter.runs == 2),
      ).isTrue();
    }
  });

  // As when its models are listed anew, which calls nothing off.
  test('a message whose Direct connection goes says so', () async {
    final said = <String>{};
    for (var after = 0; after < 80; after++) {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      final failed = await changedMeanwhile(
        container,
        adapter,
        after,
        () => container
            .read(directModelRegistryProvider)
            .removeProfile('profile-one'),
      );
      final answer = container.read(chatMessagesProvider).lastOrNull;
      said.add(
        adapter.runs == 1
            ? 'answered'
            : answer?.role == 'assistant'
            ? 'error: ${answer!.error?.content}'
            : 'refused: ${failed != null}',
      );
    }
    check(said).unorderedEquals([
      'refused: true',
      'error: The selected Direct connection changed before sending.',
      'answered',
    ]);
  });

  test('a Direct connection that goes while the chat is summarised is asked '
      'nothing more', () async {
    final adapter = _WaitingAdapter();
    final container = _directContainer(
      adapter,
      trustKey: () async => List.filled(32, 7),
    );
    await container.read(directConnectionProfilesProvider.future);
    // More than the model takes at once, so the next turn begins by summing up.
    final first = durableSend(container, 'Herons at dawn. ' * 6000, null);
    await adapter.asked.future;
    adapter.events
      ..add(const DirectContentDelta('Two.'))
      ..add(const DirectStreamDone());
    await adapter.finish();
    await first;

    adapter.prepareNextRun();
    final second = durableSend(container, 'And egrets?', null);
    await adapter.asked.future;
    check(because: 'the summary', adapter.runs).equals(2);
    await container
        .read(directConnectionProfilesProvider.notifier)
        .remove('profile-one');
    await second.onError((_, _) => null);

    check(adapter.runs).equals(2);
    check(container.read(chatMessagesProvider).last.error?.content)
        .equals('The selected Direct connection changed before sending.');
  });

  final other = DirectConnectionProfile(
    id: 'profile-one',
    name: 'Local provider',
    adapterKey: kOllamaAdapterKey,
    baseUrl: 'http://localhost:11999',
  );
  for (final (what, change) in <(String, Future<void> Function(DirectConnectionProfilesController))>[
    ('given another address', (connections) => connections.upsert(other)),
    ('removed', (connections) => connections.remove('profile-one')),
  ]) {
    // Saved as Settings does, which also calls off what runs on it.
    test('a message whose Direct connection is $what is asked of the one it '
        'was sent to, or says why it was not', () async {
      final said = <String>{};
      for (var after = 0; after < 80; after++) {
        final adapter = _WaitingAdapter();
        final container = _directContainer(adapter);
        final connections = container.read(
          directConnectionProfilesProvider.notifier,
        );
        await container.read(directConnectionProfilesProvider.future);
        late Future<void> changed;
        final failed = await changedMeanwhile(
          container,
          adapter,
          after,
          () => changed = change(connections),
        );
        await changed;
        if (adapter.runs == 1) {
          // The address is the one it had as the message was sent.
          said.add('asked of ${adapter.addresses.single}');
          continue;
        }
        final answer = container.read(chatMessagesProvider).lastOrNull;
        said.add(
          answer?.role == 'assistant'
              ? 'not asked: ${answer!.error?.content}'
              : 'not asked, refused: ${failed != null}',
        );
      }
      check(said).unorderedEquals([
        'not asked: The selected Direct connection changed before sending.',
        'asked of http://localhost:11434',
      ]);
    });
  }
}
