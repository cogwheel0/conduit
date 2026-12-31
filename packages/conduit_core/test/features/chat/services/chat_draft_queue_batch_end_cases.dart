part of 'chat_draft_queue_test.dart';

/// What the end of a batch leaves as it is.
void _batchEndCases() {
  test('a batch that waits for the account\'s settings as the account is left '
      'is taken back, and goes once it is asked for', () async {
    final s = await _Session.start();
    s.api.settingsGate = Completer<void>();
    s.queue.enqueue('Mine');
    s.finishResponse();
    await s.until(
      () => s.container.read(chatMessagesProvider).length == 4,
    );

    s.queue.leaveAccount();
    s.api.settingsGate!.complete();
    await s.until(() => s.active?.phase != ChatDraftQueuePhase.admitting);
    await s.settle();
    check(s.active!.drafts.single.text).equals('Mine');
    check(s.active!.admissionFailed).isTrue();
    check(s.active!.refusal).isNull();
    check(await s.sentUserRows()).isEmpty();
    check(await s.completions()).isEmpty();
    check(s.container.read(chatMessagesProvider).map((m) => m.id))
        .deepEquals(['u0', 'a0']);

    s.queue.retryAdmission();
    await s.until(() => s.active == null);
    check((await s.sentUserRows()).single.content).equals('Mine');
  });

  test(
    'a yes stays its own queue\'s while another chat\'s batch ends',
    () async {
      final asked = Completer<void>();
      final answered = Completer<void>();
      final hold = Completer<void>();
      Completer<void>? waits;
      final sent = <String, EarlierMessagesYes>{};
      final s = await _Session.start(
        admissionWait: () => waits?.future,
        overrides: [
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
            if (agreed == null) throw ChatSendNotSent('Nobody was asked.');
            sent[text] = agreed;
            if (text == 'first') {
              asked.complete();
              await answered.future;
            }
            onCommitted?.call();
          }),
        ],
      );
      final open = s.container.read(activeConversationProvider.notifier);
      final chat = s.container.read(activeConversationProvider);
      open.set(
        _conversation(
          'local:tides',
          const [],
        ).copyWith(metadata: const {'backend': kDirectTransport}),
      );
      final earlier = earlierMessagesNotSent(s.container)!;
      open.set(chat);
      final yes = [EarlierMessagesYes(earlier), EarlierMessagesYes(earlier)];

      s.queue.enqueue('first');
      s.finishResponse();
      await s.reaches(() => s.active?.admissionFailed ?? false);
      s.queue.retryAdmission(agreed: yes.first);
      await asked.future;

      await _seedChat(s.db, 'chat-2');
      s.switchTo('chat-2');
      s.queue.enqueue('second');
      s.finishResponse();
      await s.reaches(() => s.active?.admissionFailed ?? false);
      waits = hold;
      s.queue.retryAdmission(agreed: yes.last);
      await s.reaches(() => s.active?.phase == ChatDraftQueuePhase.admitting);
      answered.complete();
      // The first batch has ended: its queue is gone.
      await s.reaches(
        () => !s.container
            .read(chatDraftQueueProvider)
            .any((queue) => queue.chatId == _Session.chatId),
      );
      hold.complete();
      await s.reaches(() => s.active == null);
      check(sent).deepEquals({'first': yes.first, 'second': yes.last});
    },
  );

  test(
    'a drain that fails after the commit never puts the drafts back',
    () async {
      final ended = Completer<void>();
      final s = await _Session.start(
        overrides: [
          chatDraftQueueSendProvider.overrideWithValue(
            (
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
            }) => durableSend(
              ref,
              text,
              fileIds,
              attachmentStates: attachmentStates,
              onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
              onCommitted: onCommitted,
              sent: kept,
            ).whenComplete(ended.complete),
          ),
        ],
      );
      s.engine.drainError = StateError('drain failed');
      s.queue.enqueue('first');
      s.queue.enqueue('second');

      s.finishResponse();
      await ended.future;
      await pumpEventQueue();

      check(s.container.read(chatDraftQueueProvider)).isEmpty();
      check((await s.sentUserRows()).single.content).equals('first\n\nsecond');
      // As the next run reads it, which knows of nothing on its way.
      check(
        await ComposerDraftStore(s.db).read('chat', _Session.chatId),
      ).isNull();
      check(await s.completions()).length.equals(1);
      check(s.engine.drains).equals(1);
      // The admitted turn stays on screen; it is not treated as one that was
      // refused and handed back to the queue.
      final shown = s.container.read(chatMessagesProvider);
      check(shown.map((m) => m.role))
          .deepEquals(['user', 'assistant', 'user', 'assistant']);
      check(shown[2].content).equals('first\n\nsecond');
    },
  );

  for (final what in ['queued', 'edited', 'removed']) {
    test(
      'a yes to the Send Now of one message, ${what == 'queued' ? 'still' : what} '
      'by then, sends ${what == 'removed' ? 'nothing' : 'just that one'}',
      () async {
        var asks = true;
        final sent = <(String, EarlierMessagesYes?)>[];
        final s = await _Session.start(
          overrides: [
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
              if (agreed == null && asks) {
                throw ChatSendNotSent('Nobody was asked.');
              }
              sent.add((text, agreed));
              onCommitted?.call();
            }),
          ],
        );
        final open = s.container.read(activeConversationProvider.notifier);
        final chat = s.container.read(activeConversationProvider);
        open.set(
          _conversation(
            'local:tides',
            const [],
          ).copyWith(metadata: const {'backend': kDirectTransport}),
        );
        final yes = EarlierMessagesYes(earlierMessagesNotSent(s.container)!);
        // Its names are written for the model agreed to, whichever is picked
        // by then.
        const marked = 'Is <@M:tide|Tide> right?';
        final asked = s.container.read(selectedModelProvider)!;
        final picks = s.container.read(selectedModelProvider.notifier)
          ..set(hermesSyntheticModel());
        check(queuedTextNow(s.container, marked)).equals('Is @Tide right?');
        check(queuedTextNow(s.container, marked, agreed: yes)).equals(marked);
        picks.set(asked);
        open.set(chat);
        Future<void> refused() =>
            s.reaches(() => s.active?.admissionFailed ?? false);

        s.queue.enqueue('first');
        final chosen = s.queue.enqueue('second')!;
        s.queue.enqueue('third');
        s.finishResponse();
        await refused();
        // Asked meanwhile, without a yes each time.
        if (what == 'edited') s.queue.editDraft(chosen.id, 'second, again');
        if (what == 'removed') s.queue.removeDraft(chosen.id);
        await refused();

        // Asked about a queue that is not the open one.
        s.queue.retryAdmission(agreed: yes, queueId: 'another');
        await pumpEventQueue();
        check(sent).isEmpty();
        s.queue.retryAdmission(agreed: yes, draftId: chosen.id);
        await pumpEventQueue();
        await refused();
        check(sent).deepEquals([
          if (what == 'queued') ('second', yes),
          if (what == 'edited') ('second, again', yes),
        ]);
        check(s.active!.drafts.map((draft) => draft.text))
            .deepEquals(['first', 'third']);

        // Gone from the queue, it takes no other's place, asked about or not.
        asks = false;
        final before = [...sent];
        s.queue.retryAdmission(draftId: chosen.id);
        await pumpEventQueue();
        check(sent).deepEquals(before);
      },
    );
  }
}
