@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/sync/pull_sync.dart' show parseChatRowsWorker;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A window stays open while its background process ends and another takes its
/// place. What it asks at once is about an account that process has yet to open.
void main() {
  late Directory data;
  late KeyValueStore preferences;
  late SecureKeyValueStore secrets;
  late FakeOwuiAuthServer owui;

  setUp(() async {
    data = Directory.systemTemp.createTempSync('new-process');
    addTearDown(() => data.deleteSync(recursive: true));
    preferences = InMemoryKeyValueStore();
    secrets = InMemorySecureKeyValueStore();
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
            },
          )
          ..models = const ['gpt-5'];
    addTearDown(owui.close);
  });

  /// A process on [data], and a window's connection to it.
  Future<
    (CoreRuntime, ProtocolServices, json_rpc.Peer, Future<void> Function())
  >
  starts() async {
    final runtime = await startTestCore(
      data,
      preferences: preferences,
      secureStore: secrets,
    );
    final services = ProtocolServices(
      events: EventBus(),
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(window: runtime.window),
    );
    services.attach(runtime.container);
    final pipe = StreamChannelController<String>(sync: true);
    final session = services.openSession(pipe.local, sessionId: 'window');
    unawaited(session.listen());
    final client = json_rpc.Peer(pipe.foreign);
    unawaited(client.listen());
    var ended = false;
    Future<void> end() async {
      if (ended) return;
      ended = true;
      await client.close();
      await services.closeTransports();
      await services.dispose();
      await runtime.dispose();
    }

    addTearDown(end);
    await client.sendRequest(
      ConduitMethods.systemHandshake,
      HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.main,
        locale: 'en',
      ).toJson(),
    );
    return (runtime, services, client, end);
  }

  Future<void> signsInWithAChat({
    String answer = 'High at six.',
    bool done = true,
  }) async {
    final (runtime, services, _, end) = await starts();
    await services.accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    await services.auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final opened = Completer<void>();
    final store = runtime.container.listen(appDatabaseProvider, (_, store) {
      if (store != null && !opened.isCompleted) opened.complete();
    }, fireImmediately: true);
    await opened.future;
    await store.read()!.chatsDao.upsertServerChat(
      rows: parseChatRowsWorker({
        'id': 'tides',
        'user_id': 'user-ada',
        'title': 'Tides',
        'chat': {
          'title': 'Tides',
          'models': ['gpt-5'],
          'history': {
            'currentId': 'a1',
            'messages': {
              'u1': {
                'id': 'u1',
                'role': 'user',
                'content': 'When is high tide?',
                'timestamp': 1,
                'childrenIds': ['a1'],
              },
              'a1': {
                'id': 'a1',
                'parentId': 'u1',
                'role': 'assistant',
                'content': answer,
                'model': 'gpt-5',
                'timestamp': 2,
                'done': done,
                'childrenIds': <String>[],
              },
            },
          },
        },
        'created_at': 1,
        'updated_at': 2,
      }),
      userId: 'user-ada',
    );
    await end();
  }

  Future<Map<String, Object?>> ask(
    json_rpc.Peer window,
    String method, [
    Map<String, Object?>? params,
  ]) async => ((await window.sendRequest(method, params)) as Map).cast();

  Future<ChatDetail?> chat(json_rpc.Peer window) async => ChatResult.fromJson(
    await ask(
      window,
      ConduitMethods.chatsGet,
      const ChatRef(id: 'tides').toJson(),
    ),
  ).chat;

  // The answer the process before it left half written is one like any other here.
  for (final (name, answer, done) in [
    ('a finished chat', 'High at six.', true),
    ('a chat still being answered', 'High at', false),
  ]) {
    test('$name, the list and the models are there for what is asked at once, '
        'and who is signed in is told meanwhile', () async {
      await signsInWithAChat(answer: answer, done: done);
      final (_, services, window, _) = await starts();
      final opened = <String>[];
      final asked = [
        chat(window).then((chat) {
          opened.add('chat');
          return chat;
        }),
        ask(
          window,
          ConduitMethods.authStatus,
        ).then((_) => opened.add('status')),
      ];
      final (list, models) = await (
        ask(window, ConduitMethods.chatsList),
        ask(window, ConduitMethods.modelsList),
      ).wait;
      final shown = (await Future.wait(asked)).first as ChatDetail?;
      expect(shown?.messages.map((m) => m.content), [
        'When is high tide?',
        answer,
      ]);
      expect(opened.first, 'status');
      expect(ChatList.fromJson(list).chats.map((chat) => chat.id), ['tides']);
      expect(
        ModelList.fromJson(models).models.map((it) => it.id),
        contains('gpt-5'),
      );
      expect(services.core.accountStands!(), isNull);
    });
  }

  test('what is stored is there where the server is out of reach', () async {
    await signsInWithAChat();
    await owui.close();
    final (_, _, window, _) = await starts();
    expect((await chat(window))?.messages, hasLength(2));
  });

  test('where nobody is signed in, nothing is waited for', () async {
    final (_, services, window, _) = await starts();
    final list = await ask(window, ConduitMethods.chatsList);
    expect(ChatList.fromJson(list).chats, isEmpty);
    expect(services.core.accountStands!(), isNull);
  });
}
