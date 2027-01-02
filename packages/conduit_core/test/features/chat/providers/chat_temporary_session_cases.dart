part of 'chat_openwebui_transport_ownership_test.dart';

/// Which socket session a temporary chat is named for and sent from.
void _temporaryChatSessionTests(AppDatabase Function() db) {
  group('temporary chats', () {
    // Open WebUI 0.13 reads the socket session that started a temporary chat
    // from its id and refuses the chat from any other session, or without one.
    final uuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    );

    Future<({_WireCompletionApi api, ProviderContainer container})> send({
      required SocketService socket,
      required bool serverNeedsSocket,
      Conversation? active,
      List<ChatMessage> messages = const [],
      int resumeStatus = 405,
      String? resumeNotFoundDetail,
      ({int status, String detail})? completionRefusal,
    }) async {
      final api = _WireCompletionApi()
        ..resumeStatus = resumeStatus
        ..completionRefusal = completionRefusal;
      if (resumeNotFoundDetail != null) {
        api.resumeNotFoundDetail = resumeNotFoundDetail;
      }
      final container = _container(
        db: db(),
        active: active,
        messages: messages,
        api: api,
        syncEngine: _PersistingSyncEngine(db(), api),
        socket: socket,
        extraOverrides: [
          temporaryChatNeedsSocketProvider.overrideWithValue(serverNeedsSocket),
        ],
      );
      addTearDown(container.dispose);
      container.listen(temporaryChatEnabledProvider, (_, _) {});
      container.read(temporaryChatEnabledProvider.notifier).set(true);

      await sendMessageWithContainer(container, 'hello', null);
      return (api: api, container: container);
    }

    test('names the socket session it is sent from', () async {
      final sent = await send(socket: _WireSocket(), serverNeedsSocket: true);

      final body = sent.api.sentBody;
      final chatId = body['chat_id'] as String;
      check(body['session_id']).equals('socket-a');
      check(chatId).startsWith('local:socket-a:');
      check(uuid.hasMatch(chatId.substring('local:socket-a:'.length))).isTrue();
      check(sent.container.read(activeConversationProvider)!.id).equals(chatId);
      check(isTemporaryChat(chatId)).isTrue();
    });

    test('is not sent without a socket to a server that needs one', () async {
      final sent = await send(
        socket: _WireSocket(session: null),
        serverNeedsSocket: true,
      );

      check(sent.api.completionBodies).isEmpty();
      final reply = sent.container.read(chatMessagesProvider).last;
      check(reply.role).equals('assistant');
      check(reply.error?.content).isNotNull().contains('live connection');
    });

    test('is named for the session it is sent from when the socket connects '
        'late', () async {
      // The first look at the socket finds it still connecting.
      final sent = await send(
        socket: _WireSocket(
          session: null,
          connectAs: 'socket-b',
          connectOnAttempt: 2,
        ),
        serverNeedsSocket: true,
      );

      final body = sent.api.sentBody;
      final chatId = body['chat_id'] as String;
      check(body['session_id']).equals('socket-b');
      check(chatId).startsWith('local:socket-b:');
      check(sent.container.read(activeConversationProvider)!.id).equals(chatId);
      // A new chat is never asked about: the server cannot hold it yet.
      check(sent.api.resumes).isEmpty();
      final messages = sent.container.read(chatMessagesProvider);
      check(messages.map((m) => m.role).toList()).deepEquals([
        'user',
        'assistant',
      ]);
      check(messages.first.content).equals('hello');
    });

    group('refused by a server that doesn\'t know the session', () {
      late _WireCompletionApi api;
      late _WireSocket socket;
      late ProviderContainer container;

      setUp(() {
        api = _WireCompletionApi()..liveSessions = {};
        socket = _WireSocket();
        container = _container(
          db: db(),
          active: null,
          messages: const [],
          api: api,
          syncEngine: _PersistingSyncEngine(db(), api),
          socket: socket,
          extraOverrides: [
            temporaryChatNeedsSocketProvider.overrideWithValue(true),
          ],
        );
        addTearDown(container.dispose);
        container.listen(temporaryChatEnabledProvider, (_, _) {});
        container.read(temporaryChatEnabledProvider.notifier).set(true);
      });

      ChatMessage answer() => container.read(chatMessagesProvider).last;

      for (final (what, session, order) in [
        (
          'its connection was replaced while the message was put together',
          'socket-b',
          () {
            api
              ..liveSessions = {'socket-b'}
              ..onTemporaryRefused = () => socket.replaceWith('socket-b');
            socket.signsIn = (_) => true;
          },
        ),
        (
          'it was not signed in there',
          'socket-a',
          () => socket.signsIn = (session) {
            api.liveSessions!.add(session);
            return true;
          },
        ),
        (
          'the connection was gone, and nothing had said so',
          'socket-b',
          () {
            api.liveSessions = {'socket-b'};
            socket
              ..anew = 'socket-b'
              ..anewTakes = const Duration(seconds: 5)
              ..signsIn = (session) => session == 'socket-b' ? true : null;
          },
        ),
        (
          'the connection was known to be gone, and is slow to come back',
          'socket-b',
          () {
            api
              ..liveSessions = {'socket-b'}
              ..onTemporaryRefused = () => socket.replaceWith(null);
            socket
              ..comesBack = true
              ..anew = 'socket-b'
              ..anewTakes = const Duration(seconds: 5)
              ..signsIn = (_) => true;
          },
        ),
      ]) {
        test('the first message goes out once more: $what', () async {
          order();
          await sendMessageWithContainer(container, 'hello', null);

          check(api.completionBodies).length.equals(2);
          final chatId = api.sentBody['chat_id'] as String;
          check(api.sentBody['session_id']).equals(session);
          check(chatId).startsWith('local:$session:');
          check(container.read(activeConversationProvider)!.id).equals(chatId);
          check(container.read(chatMessagesProvider).map((m) => m.role))
              .deepEquals(['user', 'assistant']);
          check(answer().error).isNull();
          check(api.resumes).isEmpty();
          check(socket.buffered).equals((chatId, session));
        });
      }

      for (final regenerated in [false, true]) {
        test('${regenerated ? 'an answer asked for again' : 'a message'} stopped '
            'while the connection is asked goes out no more', () async {
          if (regenerated) {
            socket.signsIn = (_) => false;
            await sendMessageWithContainer(container, 'hello', null);
            api.completionBodies.clear();
          }
          socket.signsIn = (session) {
            api.liveSessions!.add(session);
            container.read(stopGenerationProvider)();
            return true;
          };
          await (regenerated
                  ? regenerateMessage(container, 'hello', null)
                  : sendMessageWithContainer(container, 'hello', null))
              .then<void>((_) {}, onError: (Object _) {});
          await pumpEventQueue();
          check(api.completionBodies).length.equals(1);
          check(answer().isStreaming).isFalse();
          check(answer().content).isEmpty();
          check(api.sendStopped(answer().id)).isFalse();
        });
      }

      for (final (atWork, made) in [(false, 1), (true, 0)]) {
        test('a connection that gives no answer is made anew ${atWork ? 'not while '
                  'this device is at work on it' : 'once'}', () async {
          socket
            ..atWork = atWork
            ..anew = 'socket-b'
            ..signsIn = (_) => null;
          await sendMessageWithContainer(container, 'hello', null);
          check(socket.madeAnew).equals(made);
          check(api.completionBodies).length.equals(1);
          check(answer().error?.content).isNotNull().contains('live connection');
        });
      }

      test('a first message that is refused again lacks a connection, not its chat, '
          'and so does trying again', () async {
        socket.signsIn = (_) => false;
        await sendMessageWithContainer(container, 'hello', null);
        check(api.completionBodies).length.equals(1);
        check(answer().error?.content).isNotNull().contains('live connection');

        socket.signsIn = (_) => true;
        await regenerateMessage(container, 'hello', null).catchError((_) {});
        check(api.completionBodies).length.equals(3);
        check(answer().error?.content).isNotNull().contains('live connection');

        socket.signsIn = (session) => api.liveSessions!.add(session);
        await regenerateMessage(container, 'hello', null);
        check(api.completionBodies).length.equals(5);
        check(answer().error).isNull();
      });

      test('a later message goes out once more, in the same chat while the server '
          'has it, and says so where it has not', () async {
        api.liveSessions = {'socket-a'};
        await sendMessageWithContainer(container, 'hello', null);
        final chatId = api.sentBody['chat_id'] as String;
        container.read(chatMessagesProvider.notifier).setMessages([
          for (final message in container.read(chatMessagesProvider))
            message.copyWith(
              isStreaming: false,
              content: message.content.isEmpty ? 'Hi.' : message.content,
            ),
        ]);

        api
          ..liveSessions = {'socket-b'}
          ..resumeStatus = 200
          ..onTemporaryRefused = () => socket.replaceWith('socket-b');
        socket.signsIn = (_) => true;
        await sendMessageWithContainer(container, 'more', null);
        check(api.sentBody['chat_id']).equals(chatId);
        check(api.sentBody['session_id']).equals('socket-b');
        check(answer().error).isNull();

        api.liveSessions = {};
        await sendMessageWithContainer(container, 'and more', null);
        check(answer().error?.content)
            .equals(TemporaryChatUnavailable.userMessage);
      });
    });

    for (final regenerated in [false, true]) {
      test('${regenerated ? 'an answer asked for again' : 'a message'} is followed '
          'where its chat is renamed for the session it was sent from', () async {
        const earlierId = 'local:socket-a:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
        final earlier = [
          _user('earlier-user', 'first question'),
          _streamingAssistant('earlier-answer', 'first answer').copyWith(
            isStreaming: false,
          ),
        ];
        final api = _WireCompletionApi()
          ..liveSessions = {'socket-b'}
          // The server can't say yet whether it has the chat.
          ..resumeStatus = 500;
        api.onTemporaryRefused = () => api.resumeStatus = 404;
        final socket = _WireSocket(session: 'socket-b')..signsIn = (_) => true;
        final container = _container(
          db: db(),
          active: Conversation(
            id: earlierId,
            title: 'New Chat',
            createdAt: DateTime.utc(2026, 7, 13),
            updatedAt: DateTime.utc(2026, 7, 13),
            messages: earlier,
          ),
          messages: earlier,
          api: api,
          syncEngine: _PersistingSyncEngine(db(), api),
          socket: socket,
          extraOverrides: [
            temporaryChatNeedsSocketProvider.overrideWithValue(true),
          ],
        );
        addTearDown(container.dispose);
        container.listen(temporaryChatEnabledProvider, (_, _) {});
        container.read(temporaryChatEnabledProvider.notifier).set(true);
        await (regenerated
            ? regenerateMessage(container, 'first question', null)
            : sendMessageWithContainer(container, 'hello', null));

        check([for (final body in api.completionBodies) body['session_id']])
            .deepEquals(['socket-b', 'socket-b']);
        check(api.completionBodies.first['chat_id']).equals(earlierId);
        final chatId = api.sentBody['chat_id'] as String;
        check(chatId).startsWith('local:socket-b:');
        check(container.read(activeConversationProvider)!.id).equals(chatId);
        check(socket.buffered).equals((chatId, 'socket-b'));
        check(container.read(chatMessagesProvider).last.error).isNull();
      });
    }

    group('a chat named for an earlier session', () {
      const earlierId = 'local:socket-a:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
      final earlier = <ChatMessage>[
        _user('earlier-user', 'first question'),
        ChatMessage(
          id: 'earlier-assistant',
          role: 'assistant',
          content: 'first answer',
          timestamp: DateTime.utc(2026, 7, 13, 0, 0, 1),
          model: 'model-1',
        ),
      ];
      final conversation = Conversation(
        id: earlierId,
        title: 'New Chat',
        createdAt: DateTime.utc(2026, 7, 13),
        updatedAt: DateTime.utc(2026, 7, 13),
        messages: earlier,
      );

      test('keeps its id while the server holds it', () async {
        final sent = await send(
          socket: _WireSocket(session: 'socket-b'),
          serverNeedsSocket: true,
          active: conversation,
          messages: earlier,
          resumeStatus: 200,
        );

        check(sent.api.resumes.single.chatId).equals(earlierId);
        check(sent.api.resumes.single.sessionId).equals('socket-b');
        check(sent.api.sentBody['chat_id']).equals(earlierId);
        check(sent.api.sentBody['session_id']).equals('socket-b');
      });

      test('is renamed for the new session when the server does not hold '
          'it', () async {
        final sent = await send(
          socket: _WireSocket(session: 'socket-b'),
          serverNeedsSocket: true,
          active: conversation,
          messages: earlier,
          resumeStatus: 404,
        );

        final chatId = sent.api.sentBody['chat_id'] as String;
        check(chatId).startsWith('local:socket-b:');
        check(chatId).not((it) => it.equals(earlierId));
        check(sent.api.sentBody['session_id']).equals('socket-b');
        check(
          sent.container.read(activeConversationProvider)!.id,
        ).equals(chatId);
        // The conversation so far is kept and sent.
        final roles = (sent.api.sentBody['messages'] as List)
            .cast<Map<String, dynamic>>()
            .map((m) => m['role'])
            .where((role) => role != 'system')
            .toList();
        check(roles).deepEquals(['user', 'assistant', 'user']);
        check(
          sent.container.read(chatMessagesProvider).first.id,
        ).equals('earlier-user');
      });

      test('keeps its id when the resume route is unknown', () async {
        // A proxy before an older server can answer an unknown route so.
        final sent = await send(
          socket: _WireSocket(session: 'socket-b'),
          serverNeedsSocket: true,
          active: conversation,
          messages: earlier,
          resumeStatus: 404,
          resumeNotFoundDetail: 'Not Found',
        );

        check(sent.api.sentBody['chat_id']).equals(earlierId);
      });

      test('keeps its id on a server before 0.13', () async {
        final sent = await send(
          socket: _WireSocket(session: 'socket-b'),
          serverNeedsSocket: false,
          active: conversation,
          messages: earlier,
        );

        check(sent.api.sentBody['chat_id']).equals(earlierId);
      });
    });

    test('switching chats while the socket connects leaves the other chat '
        'alone', () async {
      final socket = _WireSocket(session: null, connectAs: 'socket-b')
        ..hold = Completer<void>();
      final api = _WireCompletionApi();
      final container = _container(
        db: db(),
        active: null,
        messages: const [],
        api: api,
        syncEngine: _PersistingSyncEngine(db(), api),
        socket: socket,
        extraOverrides: [temporaryChatNeedsSocketProvider.overrideWithValue(true)],
      );
      addTearDown(container.dispose);
      container.listen(temporaryChatEnabledProvider, (_, _) {});
      container.read(temporaryChatEnabledProvider.notifier).set(true);

      final sending = sendMessageWithContainer(container, 'hello', null);
      // Wait until the send is held on the socket.
      for (var i = 0; i < 200 && socket.attempts == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      check(socket.attempts).equals(1);
      final other = Conversation(
        id: 'other-chat',
        title: 'Other',
        createdAt: DateTime.utc(2026, 7, 13),
        updatedAt: DateTime.utc(2026, 7, 13),
      );
      container.read(activeConversationProvider.notifier).set(other);
      socket.hold!.complete();
      await sending.then((_) {}, onError: (Object _) {});

      check(container.read(activeConversationProvider)!.id).equals('other-chat');
      check(api.completionBodies).isEmpty();
    });

    test('an older server is not waited for before the chat is named', () async {
      // No socket: an older server answers over HTTP, after one attempt to
      // connect as the request goes out, not two.
      final socket = _WireSocket(session: null);
      final sent = await send(socket: socket, serverNeedsSocket: false);

      check(socket.attempts).equals(1);
      check(sent.api.sentBody.containsKey('session_id')).isFalse();
    });

    test('a saved chat open in temporary mode keeps its id', () async {
      final saved = Conversation(
        id: 'server-chat-1',
        title: 'Saved',
        createdAt: DateTime.utc(2026, 7, 13),
        updatedAt: DateTime.utc(2026, 7, 13),
        messages: [_user('saved-user', 'earlier')],
      );
      final sent = await send(
        socket: _WireSocket(session: 'socket-b'),
        serverNeedsSocket: true,
        active: saved,
        messages: [_user('saved-user', 'earlier')],
        resumeStatus: 404,
      );

      check(sent.api.resumes).isEmpty();
      check(
        sent.container.read(activeConversationProvider)!.id,
      ).equals('server-chat-1');
    });

    test('a refusal without a socket on a server of unknown version says it '
        'needs one', () async {
      final sent = await send(
        socket: _WireSocket(session: null),
        serverNeedsSocket: false,
        completionRefusal: (
          status: 404,
          detail: TemporaryChatUnavailable.serverDetail,
        ),
      );

      check(sent.api.sentBody.containsKey('session_id')).isFalse();
      final reply = sent.container.read(chatMessagesProvider).last;
      check(reply.error?.content).isNotNull().contains('live connection');
    });

    test('an older server still answers without a socket', () async {
      final sent = await send(
        socket: _WireSocket(session: null),
        serverNeedsSocket: false,
      );

      final body = sent.api.sentBody;
      check(body.containsKey('session_id')).isFalse();
      final chatId = body['chat_id'] as String;
      check(chatId).startsWith('local:');
      check(uuid.hasMatch(chatId.substring('local:'.length))).isTrue();
    });

    test('a refusal for a chat the server forgot says so', () {
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(
            404,
            TemporaryChatUnavailable.serverDetail,
          ),
        ),
      ).equals(TemporaryChatUnavailable.userMessage);
      // Any other refusal is shown in the server's words, as Open WebUI's
      // own client shows them.
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(404, 'Model not found'),
        ),
      ).contains('says: "Model not found"');
      // A body that is not words (a proxy's error page, a validation error's
      // field list) or no body at all falls back to what the status means.
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(
            502,
            '<html><body>Bad Gateway</body></html>',
          ),
        ),
      ).not((it) => it.contains('<'));
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(400, '[{"loc": ["body"]}]'),
        ),
      ).contains("didn't take this");
      check(
        chatErrorContentForException(
          const ChatCompletionHttpException(404, '  '),
        ),
      ).contains('model');
    });
  });
}
