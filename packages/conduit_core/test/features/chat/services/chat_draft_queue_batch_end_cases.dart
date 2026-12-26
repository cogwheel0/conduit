part of 'chat_draft_queue_test.dart';

/// What the end of a batch leaves as it is.
void _batchEndCases() {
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
      final s = await _Session.start();
      s.engine.drainError = StateError('drain failed');
      s.queue.enqueue('first');
      s.queue.enqueue('second');

      s.finishResponse();
      await s.until(() => s.engine.drains == 1);
      await s.until(() => s.active == null);
      await s.settle();

      check(s.container.read(chatDraftQueueProvider)).isEmpty();
      check((await s.sentUserRows()).single.content).equals('first\n\nsecond');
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
}
