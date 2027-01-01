@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseProvider;
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show shownChatsProvider;
import 'package:conduit_core/sync/pull_sync.dart' show parseChatRowsWorker;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';
import 'support/fake_owui_auth_server.dart';

/// The device's credentials, LibreChat's only once [held] is over.
final class _Secrets extends InMemorySecureKeyValueStore {
  Future<void>? held;

  @override
  Future<String?> read({required String key}) async {
    if (key.toLowerCase().contains('librechat')) await held;
    return super.read(key: key);
  }
}

/// A window stays open while its background process ends and another takes its
/// place. What it asks at once is about an account that process has yet to open.
void main() {
  late Directory data;
  late KeyValueStore preferences;
  late _Secrets secrets;
  late FakeOwuiAuthServer owui;

  setUp(() async {
    data = Directory.systemTemp.createTempSync('new-process');
    addTearDown(() => data.deleteSync(recursive: true));
    preferences = InMemoryKeyValueStore();
    secrets = _Secrets();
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

  Future<void> storesTheChat(
    CoreRuntime runtime,
    ProviderListenable<AppDatabase?> of, {
    required String user,
    required String model,
    String answer = 'High at six.',
    bool done = true,
  }) async {
    final opened = Completer<void>();
    final store = runtime.container.listen(of, (_, store) {
      if (store != null && !opened.isCompleted) opened.complete();
    }, fireImmediately: true);
    await opened.future;
    await store.read()!.chatsDao.upsertServerChat(
      rows: parseChatRowsWorker({
        'id': 'tides',
        'user_id': user,
        'title': 'Tides',
        'chat': {
          'title': 'Tides',
          'models': [model],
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
                'model': model,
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
      userId: user,
    );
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
    await storesTheChat(
      runtime,
      appDatabaseProvider,
      user: 'user-ada',
      model: 'gpt-5',
      answer: answer,
      done: done,
    );
    await end();
  }

  /// The account [libreChat] has in charge, with the same chat.
  Future<void> signsInToLibreChat(FakeLibreChatChat libreChat) async {
    libreChat.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
    // Or a sync that is in time takes it off this device, as one that is gone there.
    libreChat.fake.addConversation(
      'tides',
      title: 'Tides',
      messageList: [
        for (final (id, parent, isUser, text) in [
          ('u1', null, true, 'When is high tide?'),
          ('a1', 'u1', false, 'High at six.'),
        ])
          {
            'messageId': id,
            'parentMessageId': parent ?? '00000000-0000-0000-0000-000000000000',
            'isCreatedByUser': isUser,
            'text': text,
            'createdAt': '2026-12-01T10:00:00.000Z',
          },
      ],
    );
    final (runtime, services, _, end) = await starts();
    final signedIn = await services.libreChat.signIn(
      LibreChatSignIn(
        url: libreChat.url,
        email: 'avery@example.com',
        password: 'pw-avery',
      ),
    );
    expect(signedIn.outcome, LibreChatSignInOutcome.signedIn);
    await storesTheChat(
      runtime,
      libreChatDatabaseProvider,
      user: signedIn.accountId!,
      model: FakeLibreChatChat.model,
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
  test('ended as another account was being added, it starts with the one that is '
      'signed in', () async {
    final (_, services, _, end) = await starts();
    Future<void> add(String url) => services.accounts.add(
      AddAccount(server: ServerDraft(name: 'Quay', url: url), force: true),
    );
    await add(owui.url);
    await services.auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final ada = (await services.accounts.list()).activeAccountId;
    final other = await FakeOwuiAuthServer.start(users: const {});
    addTearDown(other.close);
    await add(other.url);
    check((await services.accounts.list()).activeAccountId)
        .not((it) => it.equals(ada));
    await end();

    final (runtime, again, _, _) = await starts();
    // It answers after two seconds as things are then. On a busy computer that was
    // before the account was left.
    check(
      await runtime.needsOnboarding(budget: const Duration(minutes: 1)),
    ).isFalse();
    final list = await again.accounts.list();
    check(list.activeAccountId).equals(ada);
    check(list.accounts.single.hasSession).isTrue();
  });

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

  test('so it is where LibreChat has the chats', () async {
    final libreChat = await FakeLibreChatChat.start();
    addTearDown(libreChat.close);
    await signsInToLibreChat(libreChat);
    final held = Completer<void>();
    secrets.held = held.future;
    final (_, services, window, _) = await starts();
    final asked = (
      chat(window),
      ask(window, ConduitMethods.chatsList),
    ).wait;
    await pumpEventQueue();
    held.complete();
    final (shown, list) = await asked;
    expect(shown?.messages, hasLength(2));
    expect(ChatList.fromJson(list).chats.map((chat) => chat.id), ['tides']);
    expect(services.core.accountStands!(), isNull);
  });

  test('a shortcut and the settings of the account wait, too', () async {
    await signsInWithAChat();
    final (_, _, window, _) = await starts();
    final (chats, settings) = await (
      ask(window, ConduitMethods.intentsChats, const {}),
      ask(window, ConduitMethods.settingsGetAccount),
    ).wait;
    expect('$chats', contains('Tides'));
    expect(AccountSettingsDto.fromJson(settings).available, isTrue);
  });

  test('a window that closes meanwhile leaves no chat shown', () async {
    await signsInWithAChat();
    final (runtime, services, window, _) = await starts();
    final stands = services.core.accountStands!()!;
    window
        .sendRequest(
          ConduitMethods.chatsSetShown,
          const ShownChat(view: ChatView.main, chatId: 'tides').toJson(),
        )
        .ignore();
    await pumpEventQueue(times: 1);
    await window.close();
    await stands;
    await pumpEventQueue();
    expect(runtime.container.read(shownChatsProvider), isEmpty);
  });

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
