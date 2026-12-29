part of 'temporary_chat_send_test.dart';

/// Save Chat with a message that waits in [chatId], the chat [opened] with what
/// was [asked].
void _saveChatCases(
  Future<ProviderContainer> Function(_Server server, {List<Override> more})
  opened,
  String chatId,
  List<ChatMessage> asked,
) {
  for (final fails in [false, true]) {
    test('Save Chat ${fails ? 'that fails keeps' : 'takes along'} a message '
        'that waits and the words in the box, and leaving the chat then '
        '${fails ? 'drops them' : 'does not lose them'}', () async {
      final server = _Server()..refusesChats = fails;
      final container = await opened(server);
      container.listen(chatDraftQueueProvider, (_, _) {});
      final input = _Input();
      final box = ComposerDraftBinding(input, onFailure: (_, _) {});
      addTearDown(box.dispose);
      // As a message box follows its chat.
      container.listen(composerDraftContextProvider, (previous, next) {
        unawaited(
          box.bind(
            next,
            remapped:
                previous != null &&
                draftFollowsChat(
                  container.read,
                  previousId: previous.chatId,
                  nextId: next.chatId,
                  saved: previous.temporary && !next.temporary,
                ),
          ),
        );
      }, fireImmediately: true);
      await pumpEventQueue();
      input.type('Half a thought');
      container.read(chatMessagesProvider.notifier).setMessages([
        asked.first,
        asked.last.copyWith(isStreaming: true),
      ]);
      container.read(chatDraftQueueProvider.notifier).enqueue('Any egrets?');
      final refused = Completer<void>();
      final watch = container.listen(activeChatDraftQueueProvider, (_, now) {
        if (!refused.isCompleted && (now?.admissionFailed ?? false)) {
          refused.complete();
        }
      });
      addTearDown(watch.close);
      container.read(chatMessagesProvider.notifier).finishStreaming();
      await refused.future;

      check(await saveTemporaryChat(container)).equals(
        fails
            ? TemporaryChatSaveOutcome.failed
            : TemporaryChatSaveOutcome.saved,
      );
      final queue = container.read(activeChatDraftQueueProvider);
      check(queue?.drafts.map((draft) => draft.text))
          .isNotNull()
          .deepEquals(['Any egrets?']);
      check(queue!.chatId).equals(fails ? chatId : 'server-chat');
      check(
        container
            .read(isManualModelSelectionProvider.notifier)
            .pickIn(container.read(activeConversationProvider)),
      ).equals(_model);
      check(queue.temporary).equals(fails);
      await pumpEventQueue();
      check(input.text).equals('Half a thought');

      final open = container.read(activeConversationProvider.notifier);
      final chat = container.read(activeConversationProvider)!;
      open.set(null);
      await pumpEventQueue();
      check(input.text).isEmpty();
      check(container.read(activeChatDraftQueueProvider)).isNull();
      check(container.read(chatDraftQueueProvider)).length
          .equals(fails ? 0 : 1);
      if (fails) return;
      open.set(chat);
      await pumpEventQueue();
      check(input.text).equals('Half a thought');
      check(container.read(activeChatDraftQueueProvider)?.id).equals(queue.id);
    });
  }

  for (final (what, :fails, :deleted) in [
    (
      'left while it is saved, the chat has its waiting message and the words '
          'in the box in the saved one',
      fails: false,
      deleted: false,
    ),
    (
      'left while it is saved, the chat takes its waiting message with it when '
          'that fails',
      fails: true,
      deleted: false,
    ),
    (
      'deleted while it is saved, the chat takes its waiting message and the '
          'words in the box with it',
      fails: false,
      deleted: true,
    ),
  ]) {
    test(what, () async {
      final server = _Server()..refusesChats = fails;
      final container = await opened(server);
      container.listen(chatDraftQueueProvider, (_, _) {});
      final input = _Input();
      final box = ComposerDraftBinding(
        input,
        boxes: container.read(messageBoxesProvider),
        onFailure: (_, _) {},
      );
      addTearDown(box.dispose);
      await box.bind(container.read(composerDraftContextProvider));
      input.type('Half a thought');
      await pumpEventQueue();
      container.read(chatMessagesProvider.notifier).setMessages([
        asked.first,
        asked.last.copyWith(isStreaming: true),
      ]);
      container.read(chatDraftQueueProvider.notifier).enqueue('Any egrets?');
      final refused = Completer<void>();
      final watch = container.listen(activeChatDraftQueueProvider, (_, now) {
        if (!refused.isCompleted && (now?.admissionFailed ?? false)) {
          refused.complete();
        }
      });
      addTearDown(watch.close);
      container.read(chatMessagesProvider.notifier).finishStreaming();
      await refused.future;

      final other = withChatStorageProvenance(
        Conversation(
          id: 'other-chat',
          title: 'Boats',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
        ChatStorageKind.openWebUi,
      );
      Future<void>? bound;
      server.onChats = () async {
        if (deleted) await deleteConversation(container, chatId);
        container.read(activeConversationProvider.notifier).set(other);
        bound = box.bind(container.read(composerDraftContextProvider));
      };
      check(await saveTemporaryChat(container)).equals(
        fails
            ? TemporaryChatSaveOutcome.skipped
            : TemporaryChatSaveOutcome.savedAside,
      );
      await bound;
      await pumpEventQueue();

      check(input.text).isEmpty();
      check(container.read(activeConversationProvider)!.id).equals(other.id);
      final queues = container.read(chatDraftQueueProvider);
      if (fails || deleted) {
        check(queues).isEmpty();
      }
      if (fails) return;
      if (!deleted) {
        check(queues.single.chatId).equals('server-chat');
        check(queues.single.temporary).isFalse();
      }
      check(server.completions).isEmpty();

      container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              other.copyWith(id: 'server-chat', messages: asked),
              ChatStorageKind.openWebUi,
            ),
          );
      check(container.read(activeChatDraftQueueProvider)?.id)
          .equals(queues.firstOrNull?.id);
      await box.bind(container.read(composerDraftContextProvider));
      check(input.text).equals(deleted ? '' : 'Half a thought');
    });
  }

  // The queue's waits pass at once, and what it sends is kept.
  final sent = <String>[];
  final queueOverrides = [
    chatTurnGateSettingsProvider.overrideWithValue(
      ChatTurnGateSettings.atOnce.withClock(pause: (_) => Future<void>(() {})),
    ),
    chatDraftQueueSendProvider.overrideWithValue((
      ref,
      text,
      fileIds, {
      required attachmentStates,
      toolIds,
      contextAttachments,
      onAssistantPlaceholderCreated,
      onCommitted,
      agreed,
      askedBy,
      kept,
    }) async {
      sent.add(text);
      onCommitted?.call();
    }),
  ];

  /// The chat with a message that waits, whose answer ends as it is saved.
  Future<TemporaryChatSaveOutcome> savedAsItsAnswerEnds(
    ProviderContainer container,
  ) {
    sent.clear();
    container
      ..listen(chatDraftQueueProvider, (_, _) {})
      ..read(chatMessagesProvider.notifier)
          .setMessages([asked.first, asked.last.copyWith(isStreaming: true)])
      ..read(chatDraftQueueProvider.notifier).enqueue('Any egrets?')
      ..read(chatMessagesProvider.notifier).finishStreaming();
    return saveTemporaryChat(container);
  }

  for (final fails in [false, true]) {
    test('left for another as its answer ends and it is saved, the chat '
        '${fails ? 'takes its waiting message with it when that fails' : 'has '
                  'its waiting message in the saved one'}', () async {
      final server = _Server()
        ..refusesChats = fails
        ..chat = (500, const {});
      final container = await opened(server, more: queueOverrides);
      server.onChats = () async {
        check(container.read(chatDraftQueueProvider)).length.equals(1);
        container
            .read(activeConversationProvider.notifier)
            .set(
              withChatStorageProvenance(
                Conversation(
                  id: 'other-chat',
                  title: 'Boats',
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                ),
                ChatStorageKind.openWebUi,
              ),
            );
        // The batch gives up its wait meanwhile.
        await pumpEventQueue();
      };
      check(await savedAsItsAnswerEnds(container)).equals(
        fails
            ? TemporaryChatSaveOutcome.skipped
            : TemporaryChatSaveOutcome.savedAside,
      );
      await pumpEventQueue();
      check([
        for (final queue in container.read(chatDraftQueueProvider))
          (queue.chatId, queue.drafts.single.text),
      ]).deepEquals([if (!fails) ('server-chat', 'Any egrets?')]);
      check(sent).isEmpty();
      if (fails) return;

      // Opened again, it has its message wait until it is stored here.
      container
          .read(activeConversationProvider.notifier)
          .set(
            withChatStorageProvenance(
              Conversation(
                id: 'server-chat',
                title: 'Herons',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                messages: asked,
              ),
              ChatStorageKind.openWebUi,
            ),
          );
      await pumpEventQueue();
      check(sent).isEmpty();
      server.chat = (200, _heronsStored);
      await container
          .read(syncEngineProvider.notifier)
          .pullChatNow('server-chat');
      await pumpEventQueue();
      check(sent).deepEquals(['Any egrets?']);
    });
  }

  // As Open WebUI says it of a chat that is not there.
  const notFound = {
    'detail': "We could not find what you're looking for :/",
  };

  test('a message that waits in a chat just saved, whose copy can\'t be read, '
      'goes once a later sync has stored it', () async {
    final server = _Server()..chat = (500, notFound);
    final container = await opened(server, more: queueOverrides);
    check(await savedAsItsAnswerEnds(container))
        .equals(TemporaryChatSaveOutcome.saved);
    await pumpEventQueue();
    check(sent).isEmpty();
    // It waits as any other does, and the next message behind it.
    final queue = container.read(activeChatDraftQueueProvider)!;
    check(queue.phase).equals(ChatDraftQueuePhase.idle);
    check(queue.admissionFailed || queue.held).isFalse();
    check(composerBusyFacts(container.read))
      ..has((facts) => facts.queue, 'queue').isTrue()
      ..has((facts) => facts.answering, 'answering').isTrue();
    container.read(chatDraftQueueProvider.notifier).enqueue('And rails?');

    server.chat = (200, _heronsStored);
    await container
        .read(syncEngineProvider.notifier)
        .pullChatNow('server-chat');
    await pumpEventQueue();
    check(sent).deepEquals(['Any egrets?\n\nAnd rails?']);
    check(composerBusyFacts(container.read).queue).isFalse();
  });

  test('a chat whose scope closes while the copy of it is read leaves nothing '
      'behind', () async {
    final read = Completer<void>();
    final server = _Server()
      ..chat = (500, notFound)
      ..onChatRead = () => read.future;
    final container = await opened(server, more: queueOverrides);
    await savedAsItsAnswerEnds(container);
    container.dispose();
    read.complete();
    await pumpEventQueue();
  });

  for (final status in [401, 404]) {
    test('a message does not wait for the copy of a saved chat the server says '
        'is gone ($status)', () async {
      final server = _Server()
        ..chat = (status, notFound)
        ..listsChats = true;
      final container = await opened(server, more: queueOverrides);
      await savedAsItsAnswerEnds(container);
      await pumpEventQueue();
      check(container.read(chatsAwaitingCopyProvider)).isEmpty();
      check(sent).deepEquals(['Any egrets?']);
    });
  }

  test('nor for one a later sync does not find', () async {
    final server = _Server()..chat = (500, notFound);
    final container = await opened(server, more: queueOverrides);
    await savedAsItsAnswerEnds(container);
    await pumpEventQueue();
    check(sent).isEmpty();
    server
      ..chat = (401, notFound)
      ..listsChats = true;
    await container
        .read(syncEngineProvider.notifier)
        .requestPull(reason: 'test');
    await pumpEventQueue();
    check(sent).deepEquals(['Any egrets?']);
  });

  for (final stored in [false, true]) {
    test('nor for one deleted here meanwhile, ${stored ? 'after' : 'before'} it '
        'was seen', () async {
      // An ended session refuses the chat as if it were gone.
      final server = _Server()..chat = (401, notFound);
      final container = await opened(server, more: queueOverrides);
      await savedAsItsAnswerEnds(container);
      await pumpEventQueue();
      check(container.read(chatsAwaitingCopyProvider))
          .deepEquals({'server-chat'});
      final chats = container.read(appDatabaseProvider)!.chatsDao;
      await chats.upsertEnvelopeStub(
        id: 'server-chat',
        title: 'Herons',
        createdAt: 1782000000,
        updatedAt: 1782000001,
      );
      if (stored) await pumpEventQueue();
      check(sent).isEmpty();
      await chats.purgeReconciledChat('server-chat');
      await pumpEventQueue();
      check(container.read(chatsAwaitingCopyProvider)).isEmpty();
      check(sent).deepEquals(['Any egrets?']);
    });
  }
}
