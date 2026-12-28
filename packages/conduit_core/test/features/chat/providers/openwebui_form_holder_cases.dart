part of 'openwebui_waiting_forms_test.dart';

/// Who holds a form that is kept: the app's own live prompt, or a window's
/// chat's, never both.
void _holderCases(
  ProviderContainer Function({SocketService? socket, List<Override> overrides})
  container,
) {
  group('a kept form has one holder:', () {
    ChatSessionScope openWindow(ProviderContainer app) {
      final window = ChatSessionScope.open(app);
      addTearDown(window.dispose);
      window.container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'chat-1',
              title: 'Berths',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          );
      return window;
    }

    void ask(
      ProviderContainer container,
      SocketService socket,
      void Function(Object?) reply,
    ) => container
        .read(openWebUiLivePromptProvider.notifier)
        .handleSocketRequest(
          conversationId: 'chat-1',
          type: 'request:elicitation',
          data: _form('i-1'),
          acknowledge: reply,
          socket: socket,
        );

    test('moved from the app\'s own to a window\'s chat, it is not let go by '
        'the time the app\'s own waited for it', () {
      fakeAsync((time) {
        final first = _socketService();
        final second = _socketService();
        addTearDown(second.service.dispose);
        final app = container();
        ask(app, first.service, (_) {});
        first.service.dispose();
        time.flushMicrotasks();
        final window = openWindow(app);

        time.elapse(const Duration(seconds: 30));
        ask(window.container, second.service, (_) {});
        time.flushMicrotasks();
        check(app.read(openWebUiLivePromptProvider)).isNull();

        time.elapse(const Duration(seconds: 31));
        check(window.container.read(openWebUiLivePromptProvider)).isNotNull();
        check(app.read(openWebUiWaitingFormsProvider).keys)
            .deepEquals(['chat-1']);
      });
    });

    test('sent again, it goes to the app\'s own that holds it, not to a window '
        'that only has the chat', () async {
      final socket = _socketService();
      addTearDown(socket.service.dispose);
      final app = container(
        socket: socket.service,
        overrides: [openWebUiLeftQuestionsProvider.overrideWithValue(false)],
      );
      ask(app, socket.service, (_) {});
      final identity = app.read(openWebUiLivePromptProvider)!.prompt.identity;
      final window = openWindow(app);

      final replies = <Object?>[];
      socket.service.debugHandleChatEvent(<String, dynamic>{
        'chat_id': 'chat-1',
        'message_id': 'answer-1',
        'data': <String, dynamic>{
          'type': 'request:elicitation',
          'data': _form('i-1'),
        },
      }, replies.add);
      await pumpEventQueue();

      check(window.container.read(openWebUiLivePromptProvider)).isNull();
      check(app.read(openWebUiLivePromptProvider)?.prompt.identity)
          .equals(identity);
      app.read(openWebUiLivePromptProvider.notifier).respondElicitation(
        identity,
        const {'action': 'decline'},
      );
      check(replies).deepEquals([
        {'action': 'decline'},
      ]);
    });

    test('its window\'s chat closing while it is on screen, it takes the place '
        'of one nobody sees, which waits on', () async {
      final socket = _socketService();
      addTearDown(socket.service.dispose);
      final app = container();
      final window = openWindow(app);
      ask(window.container, socket.service, (_) {});
      app
          .read(openWebUiLivePromptProvider.notifier)
          .handleSocketRequest(
            conversationId: 'chat-2',
            type: 'request:elicitation',
            data: _form('i-2'),
            acknowledge: (_) {},
            socket: socket.service,
          );
      app.read(shownChatsProvider.notifier).show('w/main', 'chat-1');

      window.dispose();
      await pumpEventQueue();
      check(app.read(openWebUiLivePromptProvider)?.conversationId)
          .equals('chat-1');
      check(app.read(openWebUiWaitingFormsProvider.notifier).isParked('chat-2'))
          .isTrue();
    });

    for (final socketFirst in [true, false]) {
      test('its window\'s chat closing with its connection, the '
          '${socketFirst ? 'connection' : 'window'} first, leaves nothing to '
          'answer until it is sent again', () async {
        final first = _socketService();
        final app = container();
        final window = openWindow(app);
        final replies = <Object?>[];
        ask(window.container, first.service, replies.add);

        if (socketFirst) first.service.dispose();
        window.dispose();
        if (!socketFirst) first.service.dispose();
        await pumpEventQueue();

        check(app.read(openWebUiLivePromptProvider)).isNull();
        check(replies).isEmpty();
        check(app.read(openWebUiWaitingFormsProvider).keys)
            .deepEquals(['chat-1']);

        final second = _socketService();
        addTearDown(second.service.dispose);
        ask(app, second.service, replies.add);
        check(app.read(openWebUiLivePromptProvider)?.reconnecting)
            .equals(false);
      });
    }
  });
}
