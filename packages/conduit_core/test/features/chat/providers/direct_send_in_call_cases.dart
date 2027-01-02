part of 'direct_send_turn_started_test.dart';

/// Talking over an answer that is still being written.
void _inCallCases() {
  Future<void> say(ProviderContainer container, String words) =>
      container.read(chatVoiceSendProvider)(container, words, isVoiceMode: true);

  List<String> said(ProviderContainer container) => [
    for (final message in container.read(chatMessagesProvider))
      if (message.role == 'user') message.content,
  ];

  List<String> waiting(ProviderContainer container) => [
    for (final queue in container.read(chatDraftQueueProvider))
      for (final draft in queue.drafts) '${queue.chatId}: ${draft.text}',
  ];

  /// Runs [body], whose five seconds pass when it says so.
  Future<void> withLimit(
    Future<void> Function(void Function() pass) body,
  ) async {
    final due = <void Function()>[];
    await runZoned(
      () => body(() {
        for (final work in [...due]) {
          work();
        }
      }),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, work) {
          if (duration != const Duration(seconds: 5)) {
            return parent.createTimer(zone, duration, work);
          }
          due.add(() => zone.run(work));
          return parent.createTimer(zone, const Duration(hours: 1), () {});
        },
      ),
    );
  }

  test('the words are sent once the answer begins, and new ones end it', () async {
    final adapter = _WaitingAdapter();
    final container = _directContainer(adapter);
    await say(container, 'Any herons?');
    check(adapter.runs).equals(1);
    adapter.events.add(const DirectContentDelta('Two of them, and'));
    await pumpEventQueue();

    final first = adapter.events;
    adapter.prepareNextRun();
    await say(container, 'And egrets?');
    check(first.hasListener).isFalse();
    check(adapter.runs).equals(2);
    check(said(container)).deepEquals(['Any herons?', 'And egrets?']);
    final answers = container
        .read(chatMessagesProvider)
        .where((message) => message.role == 'assistant')
        .toList();
    check(answers.map((it) => it.isStreaming)).deepEquals([false, true]);
    check(answers.first.content).equals('Two of them, and');
    check(waiting(container)).isEmpty();
  });

  test('an answer that ends by itself as it is stopped: the new words go once',
      () async {
    final adapter = _WaitingAdapter();
    var stops = 0;
    final container = _directContainer(
      adapter,
      onStop: () {
        stops++;
        final ends = adapter.events..add(const DirectStreamDone());
        final done = adapter.done;
        adapter.prepareNextRun();
        unawaited(ends.close());
        done.complete();
      },
    );
    await say(container, 'Any herons?');
    await say(container, 'And egrets?');
    check(stops).equals(1);
    check(adapter.runs).equals(2);
    check(said(container)).deepEquals(['Any herons?', 'And egrets?']);
    check(waiting(container)).isEmpty();
  });

  test('an answer that does not stop in time: the words wait in the chat', () =>
      withLimit((pass) async {
        final adapter = _WaitingAdapter();
        final container = _directContainer(adapter, onStop: () {});
        await say(container, 'Any herons?');
        final chat = container.read(activeConversationProvider)!.id;
        final saying = check(say(container, 'And egrets?'))
            .throws<VoiceWordsNotSent>((it) => it.has((it) => it.kept, 'kept').isTrue());
        await pumpEventQueue();
        check(waiting(container)).isEmpty();
        pass();
        await saying;
        check(waiting(container)).deepEquals(['$chat: And egrets?']);

        // Not by itself once the answer is over, either.
        adapter.events.add(const DirectStreamDone());
        await adapter.finish();
        await pumpEventQueue();
        check(adapter.runs).equals(1);
        check(said(container)).deepEquals(['Any herons?']);
        check(waiting(container)).length.equals(1);
      }));

  test('another chat is open once the answer has stopped: the words wait in '
      'the chat they were said in', () async {
    final adapter = _WaitingAdapter();
    late final ProviderContainer container;
    container = _directContainer(
      adapter,
      onStop: () {
        container.read(activeConversationProvider.notifier).set(
          Conversation(
            id: 'local:tides',
            title: 'Tides',
            model: container.read(selectedModelProvider)!.id,
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            metadata: const {'backend': 'direct'},
          ),
        );
        adapter.events.add(const DirectStreamDone());
        unawaited(adapter.finish());
      },
    );
    await say(container, 'Any herons?');
    final chat = container.read(activeConversationProvider)!.id;
    await check(say(container, 'And egrets?')).throws<VoiceWordsNotSent>();
    check(adapter.runs).equals(1);
    check(said(container)).isEmpty();
    check(waiting(container)).deepEquals(['$chat: And egrets?']);
  });

  test('an answer is still ended by new words after the person talked in '
      'another chat meanwhile', () async {
    final adapter = _WaitingAdapter();
    final container = _directContainer(adapter);
    await say(container, 'Any herons?');
    final chat = container.read(activeConversationProvider)!;
    final shown = container.read(chatMessagesProvider);
    final first = adapter.events;

    adapter.prepareNextRun();
    final active = container.read(activeConversationProvider.notifier)..set(null);
    await pumpEventQueue();
    await say(container, 'How high is the tide?');
    check(adapter.runs).equals(2);
    final second = adapter.events;

    adapter.prepareNextRun();
    active.set(chat.copyWith(messages: shown));
    container.read(chatMessagesProvider.notifier).setMessages(shown);
    await pumpEventQueue();
    await say(container, 'And egrets?');
    check(first.hasListener).isFalse();
    check(second.hasListener).isTrue();
    check(adapter.runs).equals(3);
    check(said(container)).deepEquals(['Any herons?', 'And egrets?']);
  });

  test('an answer that waits for an approval is not stopped', () async {
    final adapter = _WaitingAdapter();
    var stops = 0;
    final container = _directContainer(adapter, onStop: () => stops++);
    await say(container, 'Any herons?');
    final messages = container.read(chatMessagesProvider.notifier);
    messages.updateMessageById(
      container.read(chatMessagesProvider).last.id,
      (it) => it.copyWith(
        metadata: {
          ...?it.metadata,
          kDirectMcpApprovalMetadataKey: {'state': 'pending', 'id': 'x'},
        },
      ),
    );
    await check(say(container, 'And egrets?')).throws<VoiceWordsNotSent>();
    check(stops).equals(0);
    check(waiting(container)).length.equals(1);
  });

  test('a failure after the answer began is on the answer', () async {
    final adapter = _WaitingAdapter();
    final container = _directContainer(adapter);
    await say(container, 'Any herons?');
    adapter.events.addError(StateError('synthetic'));
    await adapter.finish();
    await pumpEventQueue();
    check(container.read(chatMessagesProvider).last.error).isNotNull();
  });
}

final class _NoWebSearch extends WebSearchEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoImageGeneration extends ImageGenerationEnabledNotifier {
  @override
  bool build() => false;
}

final class _NoCodeInterpreter extends CodeInterpreterEnabledNotifier {
  @override
  bool build() => false;
}
