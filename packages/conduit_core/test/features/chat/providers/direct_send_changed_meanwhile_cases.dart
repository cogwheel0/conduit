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
    final send = () async {
      try {
        await (ask?.call() ?? durableSend(container, 'Any herons?', null));
      } on Object catch (error) {
        failed = error;
      }
    }();
    for (var step = 0; step < after; step++) {
      await null;
    }
    change();
    await Future.any([send, adapter.asked.future]);
    adapter.events
      ..add(const DirectContentDelta('Two.'))
      ..add(const DirectStreamDone());
    unawaited(adapter.finish());
    await send;
    return failed;
  }

  test('a message goes to the Direct model it was sent to, whichever is chosen '
      'while it is prepared', () async {
    const harbor = Model(id: 'harbor', name: 'Harbor');
    for (var after = 0; after < 160; after++) {
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter);
      final sentTo = container.read(selectedModelProvider);
      final failed = await changedMeanwhile(container, adapter, after, () {
        container.read(selectedModelProvider.notifier).set(harbor);
        container.read(isManualModelSelectionProvider.notifier).set(true);
      });
      check(because: 'after $after', failed).isNull();
      check(because: 'after $after', adapter.requests).length.equals(1);
      final answer = container.read(chatMessagesProvider).last;
      check(because: 'after $after', answer.content).equals('Two.');
      // The next message goes to what was picked, though this one made the
      // chat.
      check(
        because: 'after $after',
        container.read(selectedModelProvider),
      ).equals(harbor);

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

  test('a queued message goes to the Direct model that was shown as it went, '
      'whichever is chosen since', () async {
    for (var after = 0; after < 160; after++) {
      final adapter = _WaitingAdapter();
      final going = Completer<void>();
      final container = _directContainer(adapter, onQueueGoes: going.complete);
      final first = durableSend(container, 'Any herons?', null);
      await adapter.asked.future;
      final events = adapter.events;
      final done = adapter.done;
      adapter.prepareNextRun();
      container.read(chatDraftQueueProvider.notifier).enqueue('And egrets?');
      events.add(const DirectContentDelta('Two.'));
      events.add(const DirectStreamDone());
      done.complete();
      await going.future;
      for (var step = 0; step < after; step++) {
        await null;
      }
      const harbor = Model(id: 'harbor', name: 'Harbor');
      container.read(selectedModelProvider.notifier).set(harbor);
      await adapter.asked.future;
      check(
        because: 'after $after',
        adapter.requests.last.remoteModelId,
      ).equals('model-one');
      check(
        because: 'after $after',
        container.read(selectedModelProvider),
      ).equals(harbor);
      await first;
      adapter.events.add(const DirectStreamDone());
      await adapter.finish();
    }
  });

  // As when its models are listed anew, which calls nothing off.
  test('a message whose Direct connection goes says so', () async {
    final said = <String>{};
    for (var after = 0; after < 160; after++) {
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
  for (final (what, change)
      in <(String, Future<void> Function(DirectConnectionProfilesController))>[
        ('given another address', (connections) => connections.upsert(other)),
        ('removed', (connections) => connections.remove('profile-one')),
      ]) {
    // Saved as Settings does, which also calls off what runs on it.
    test('a message whose Direct connection is $what is asked of the one it '
        'was sent to, or says why it was not', () async {
      final said = <String>{};
      for (var after = 0; after < 160; after++) {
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

  final renamed = DirectConnectionProfile(
    id: 'profile-one',
    name: 'Reed bed',
    adapterKey: kOllamaAdapterKey,
    baseUrl: 'http://localhost:11434',
    tags: const ['marsh'],
    modelIdPrefix: 'reed',
    manualModelIds: const ['model-two'],
  );
  for (final (what, cutOff, change)
      in <
        (
          String,
          bool,
          Future<void> Function(DirectConnectionProfilesController),
        )
      >[
        ('is given another address', true, (c) => c.upsert(other)),
        ('is removed', true, (c) => c.remove('profile-one')),
        ('gets another name and list', false, (c) => c.upsert(renamed)),
      ]) {
    test(
      'an answer whose Direct connection $what ${cutOff ? 'keeps what came '
                'and says that it was cut off' : 'runs on'}',
      () async {
        final adapter = _WaitingAdapter();
        final container = _directContainer(adapter);
        final connections = container.read(
          directConnectionProfilesProvider.notifier,
        );
        await container.read(directConnectionProfilesProvider.future);
        Object? failed;
        final sent = durableSend(
          container,
          'Any herons?',
          null,
        ).onError((error, _) => failed = error!);
        await adapter.asked.future;
        adapter.events.add(const DirectContentDelta('Two by'));
        await pumpEventQueue();
        await change(connections);
        await pumpEventQueue();
        if (!cutOff) {
          adapter.events
            ..add(const DirectContentDelta(' the reeds.'))
            ..add(const DirectStreamDone());
        }
        unawaited(adapter.finish());
        await sent;

        const changed = 'The Direct connection changed while it was answering.';
        final answer = container.read(chatMessagesProvider).last;
        check(answer.isStreaming).isFalse();
        check(answer.content).equals(cutOff ? 'Two by' : 'Two by the reeds.');
        check(answer.error?.content).equals(cutOff ? changed : null);
        check(failed == null).equals(!cutOff);
        // As it is stored, too.
        final store = container.read(directLocalDatabaseProvider);
        final rows = await store.select(store.messages).get();
        check(
          rows
              .singleWhere((row) => row.id == answer.id)
              .payload
              .contains(changed),
        ).equals(cutOff);
      },
    );
  }
}
