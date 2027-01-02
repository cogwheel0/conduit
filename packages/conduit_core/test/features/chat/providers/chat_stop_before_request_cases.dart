part of 'chat_openwebui_transport_ownership_test.dart';

/// Says when a turn asks where the device is, its last wait before the request.
final class _AskedLocation extends LocationService {
  void Function()? onAsked;

  @override
  Future<String?> resolveLocationForRequest(
    Map<String, dynamic>? userSettings, {
    ApiService? api,
    Iterable<String?> prompts = const <String?>[],
  }) async {
    onAsked?.call();
    return null;
  }
}

/// A message on its way, and what it can wait for before its request goes out.
final class _Preparing {
  _Preparing(this.api, this.socket, this.location, this.tools);

  final _WireCompletionApi api;
  final _WireSocket socket;
  final _AskedLocation location;
  final _OpenApiHost tools;

  void onPath(String path, void Function() stop) =>
      api.onAsked = (asked) => asked == path ? stop() : null;
}

enum _Asks { aTemporaryChat, aChatWithoutStore, again, theOutbox }

/// A message that is stopped before its request goes out never goes out, and leaves
/// what a Stop leaves that comes as the request is out, with nothing written yet.
void _stopBeforeRequestTests(AppDatabase Function() db) {
  const earlierId = 'local:socket-old:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10';
  const savedId = 'stop-before-chat';
  const answerId = 'stop-before-answer';

  Future<({_Preparing it, ProviderContainer container, Future<void> Function() go})>
  prepared(_Asks asks, {bool later = false, bool connected = true}) async {
    final tools = await _OpenApiHost.start('Alpha');
    addTearDown(tools.close);
    final servers = <dynamic>[
      <String, dynamic>{
        'type': 'openapi',
        'url': tools.url,
        'spec_type': 'url',
        'path': '/openapi.json',
        'auth_type': 'bearer',
        'key': 'k',
        'config': <String, dynamic>{'enable': true},
        'info': <String, dynamic>{'id': 'alpha', 'name': 'alpha'},
      },
    ];
    final toolIds = [personalToolServerSelectionId(servers, 0)];
    final api = _WireCompletionApi()
      ..resumeStatus = 200
      ..settings = {
        'ui': {'toolServers': servers},
      };
    final socket = _WireSocket(
      session: connected ? 'socket-a' : null,
      connectAs: 'socket-b',
      connectOnAttempt: asks == _Asks.aTemporaryChat ? 2 : 1,
    );
    final location = _AskedLocation();
    final temporary = asks == _Asks.aTemporaryChat || asks == _Asks.again;
    final fromOutbox = asks == _Asks.theOutbox;
    final earlier = [
      _user('earlier-user', 'first question').copyWith(
        attachmentIds: ['old-map'],
      ),
      _streamingAssistant('earlier-answer', 'first answer').copyWith(
        isStreaming: false,
      ),
    ];
    final shown = [
      if (later || asks == _Asks.again) ...earlier,
      if (fromOutbox) ...[
        _user('stop-before-user', 'hello'),
        _streamingAssistant(answerId, ''),
      ],
    ];
    if (fromOutbox) await _seedChat(db(), savedId, assistantId: answerId);
    final container = _container(
      db: db(),
      active: fromOutbox
          ? _conversation(savedId, shown, ChatStorageKind.openWebUi)
          : shown.isEmpty
          ? null
          : Conversation(
              id: earlierId,
              title: 'New Chat',
              createdAt: DateTime.utc(2026, 7, 13),
              updatedAt: DateTime.utc(2026, 7, 13),
              messages: shown,
            ),
      messages: shown,
      api: api,
      syncEngine: _PersistingSyncEngine(db(), api),
      socket: socket,
      extraOverrides: [
        temporaryChatNeedsSocketProvider.overrideWithValue(temporary),
        locationServiceProvider.overrideWithValue(location),
        if (asks == _Asks.again)
          selectedToolIdsProvider.overrideWithValue(toolIds),
      ],
    );
    addTearDown(container.dispose);
    container.listen(temporaryChatEnabledProvider, (_, _) {});
    container.read(temporaryChatEnabledProvider.notifier).set(temporary);
    final runner = Provider<RequestCompletionRunner>(
      ChatRequestCompletionRunner.new,
    );
    return (
      it: _Preparing(api, socket, location, tools),
      container: container,
      go: () => switch (asks) {
        _Asks.again => regenerateMessage(container, 'first question', null),
        _Asks.theOutbox => container
            .read(runner)
            .run(
              chatId: savedId,
              payload: RequestCompletionPayload(
                assistantMessageId: answerId,
                model: 'model-1',
                toolIds: toolIds,
              ).toJson(),
            ),
        _ => sendMessageWithContainer(container, 'hello', ['map'], toolIds),
      },
    );
  }

  void connection(_Preparing it, int attempt, void Function() stop) =>
      it.socket.onConnectAsked = (n) => n == attempt ? stop() : null;

  const settings = '/api/v1/users/user/settings';
  final waits = <(String, void Function(_Preparing, void Function()))>[
    ('the settings are read', (it, stop) => it.onPath(settings, stop)),
    ('the socket connects', (it, stop) => connection(it, 1, stop)),
    ('its tools are asked for', (it, stop) => it.tools.onAsked = stop),
    ('the device is located', (it, stop) => it.location.onAsked = stop),
    // Not before, but as it is: this one the server hears of.
    (_out, (it, stop) => it.onPath('/api/chat/completions', stop)),
  ];
  for (final (asks, more) in <(
    _Asks,
    List<(String, void Function(_Preparing, void Function()))>,
  )>[
    (_Asks.aTemporaryChat, [
      ('its file is looked up', (it, stop) => it.onPath('/api/v1/files/map', stop)),
      ('the socket connects once more', (it, stop) => connection(it, 2, stop)),
    ]),
    (_Asks.aChatWithoutStore, [
      ('the chat is made', (it, stop) => it.onPath('/api/v1/chats/new', stop)),
    ]),
    (_Asks.again, const []),
    (_Asks.theOutbox, const []),
  ]) {
    for (final (wait, arrange) in [
      // Regenerate shows no answer to stop before its settings are read.
      ...waits.skip(asks == _Asks.again ? 1 : 0),
      ...more,
    ]) {
      test('a message of ${asks.name} stopped while $wait', () async {
        final connects = wait.startsWith('the socket connects');
        final (:it, :container, :go) = await prepared(
          asks,
          connected: !connects,
        );
        var pressed = false;
        arrange(it, () {
          if (pressed) return;
          pressed = true;
          container.read(stopGenerationProvider)();
        });
        await go();
        await pumpEventQueue();

        check(pressed).isTrue();
        check(it.api.completionBodies).length.equals(wait == _out ? 1 : 0);
        if (wait == _out) {
          check(it.api.paths).any((path) => path.endsWith('/stop'));
        }
        final shown = container.read(chatMessagesProvider);
        final answer = shown.last;
        check(shown.where((message) => message.role == 'user')).length.equals(1);
        check((answer.content, answer.isStreaming, answer.error))
            .equals(('', false, null));
        check(container.read(activeConversationProvider)).isNotNull();
      });
    }
  }

  for (final (wait, path) in [
    ('an earlier file is read', '/api/v1/files/old-map'),
    (
      'the server is asked for the chat',
      '/api/tasks/chat/${Uri.encodeComponent(earlierId)}/resume',
    ),
  ]) {
    test('a later message of a temporary chat stopped while $wait', () async {
      final (:it, :container, :go) = await prepared(
        _Asks.aTemporaryChat,
        later: true,
      );
      var pressed = false;
      it.onPath(path, () {
        pressed = true;
        container.read(stopGenerationProvider)();
      });
      await go();
      check(pressed).isTrue();
      check(it.api.completionBodies).isEmpty();
      final answer = container.read(chatMessagesProvider).last;
      check((answer.content, answer.isStreaming, answer.error))
          .equals(('', false, null));
    });
  }

  for (final (asks, wait) in [
    (_Asks.aTemporaryChat, settings),
    (_Asks.aTemporaryChat, 'the connection'),
    (_Asks.aChatWithoutStore, settings),
  ]) {
    test('the message after one that was stopped before there was a chat goes out, and '
        'makes it: ${asks.name}, $wait', () async {
      final (:it, :container, go: _) = await prepared(
        asks,
        connected: wait == settings,
      );
      Future<void>? next;
      void stop() {
        if (next != null) return;
        container.read(stopGenerationProvider)();
        next = sendMessageWithContainer(container, 'second', null);
      }

      wait == settings ? it.onPath(settings, stop) : connection(it, 1, stop);
      await sendMessageWithContainer(container, 'hello', null);
      await next;
      await pumpEventQueue();

      check(it.api.completionBodies).length.equals(1);
      check((it.api.sentBody['user_message'] as Map)['content']).equals('second');
      final shown = container.read(chatMessagesProvider);
      check([for (final message in shown) message.content])
          .deepEquals(['hello', '', 'second', 'A safely completed']);
      check(shown.any((message) => message.isStreaming)).isFalse();
      check(container.read(activeConversationProvider)).isNotNull();
    });
  }

  test('a message that was stopped as it waited for the connection is no failed one '
      'where the next made the chat meanwhile', () async {
    final (:it, :container, go: _) = await prepared(
      _Asks.aTemporaryChat,
      connected: false,
    );
    final held = it.socket.hold = Completer<void>();
    final waits = Completer<void>();
    it.socket.onConnectAsked = (_) {
      if (!waits.isCompleted) waits.complete();
    };
    late ChatSendPlaceholderHandle first;
    final sending = durableSend(
      container,
      'hello',
      null,
      onAssistantPlaceholderCreated: (handle) => first = handle,
    );
    await waits.future;
    container.read(stopGenerationProvider)();
    it.socket.hold = null;
    await sendMessageWithContainer(container, 'second', null);
    final chat = container.read(activeConversationProvider);
    check(chat).isNotNull();

    held.complete();
    await sending;
    await pumpEventQueue();
    check(first.failure).isA<ChatCompletionStopped>();
    check(it.api.completionBodies).length.equals(1);
    final shown = container.read(chatMessagesProvider);
    check([for (final message in shown) (message.content, message.error)])
        .deepEquals([
          ('hello', null),
          ('', null),
          ('second', null),
          ('A safely completed', null),
        ]);
    check(container.read(activeConversationProvider)?.id).equals(chat!.id);
  });

  for (final older in [false, true]) {
    test('a Stop while ${older ? 'the older shape' : 'the message'} is refused holds '
        'as well', () async {
      final (:it, :container, :go) = await prepared(_Asks.aTemporaryChat);
      it.api.liveSessions = {};
      it.socket.signsIn = (session) => it.api.liveSessions!.add(session);
      if (older) {
        const refused = 'Extra inputs are not permitted: user_message';
        it.api.completionRefusal = (status: 400, detail: refused);
        it.onPath('/api/chat/completions', () {
          if (it.api.completionBodies.isNotEmpty) it.api.completionRefusal = null;
        });
      }
      var pressed = false;
      it.api.onRefusalRead = () {
        pressed = true;
        container.read(stopGenerationProvider)();
      };
      await go();
      await pumpEventQueue();
      check(pressed).isTrue();
      check(it.api.completionBodies).length.equals(older ? 2 : 1);
    });
  }

  test('a message whose chat was left is no send under way any more', () async {
    final (:it, :container, go: _) = await prepared(_Asks.aTemporaryChat);
    late ChatSendPlaceholderHandle handle;
    it.onPath(settings, () {
      container
          .read(activeConversationProvider.notifier)
          .set(_conversation(savedId, const [], ChatStorageKind.openWebUi));
    });
    await check(
      durableSend(
        container,
        'hello',
        null,
        onAssistantPlaceholderCreated: (sent) => handle = sent,
      ),
    ).throws<ChatSendNotSent>();
    it.api.cancelStreamingMessage(handle.assistantMessageId);
    check(it.api.sendStopped(handle.assistantMessageId)).isFalse();
  });

  test('a stopped message stays so where its answer is asked for again at once', () async {
    final (:it, :container, :go) = await prepared(
      _Asks.aTemporaryChat,
      connected: false,
    );
    final held = it.socket.hold = Completer<void>();
    final waiting = Completer<void>();
    it.socket.onConnectAsked = (n) {
      if (n == 2 && !waiting.isCompleted) waiting.complete();
    };
    final first = go();
    await pumpEventQueue();
    it.socket.hold = null;
    held.complete();
    it.socket.hold = null;
    await waiting.future;
    container.read(stopGenerationProvider)();
    final again = regenerateMessage(container, 'hello', null);
    await Future.wait([first, again]);
    check(it.api.completionBodies).length.equals(1);
  });
}

const _out = 'its request is out';
