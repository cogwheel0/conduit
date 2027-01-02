/// What stands in the chat when a call stops its request, with the chat in a
/// real store: the voice writes to it right after the stop.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart';
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/worker_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

const _shown = 'The heron stands by the pond';
const _model = Model(id: 'm', name: 'Marsh');

Map<String, dynamic> _entry(
  String id,
  String role,
  String content, {
  String? parent,
  List<String> children = const [],
  Map<String, dynamic> more = const {},
}) => {
  'id': id,
  'role': role,
  'content': content,
  'parentId': parent,
  'childrenIds': children,
  'timestamp': 1,
  ...more,
};

ChatRows _rows(
  Map<String, Map<String, dynamic>> messages,
  String current, {
  String chatId = 'c1',
}) => ChatBlobMapper.blobToRows(
  chatId: chatId,
  blob: {
    'title': 'Pond',
    'history': {'currentId': current, 'messages': messages},
  },
  title: 'Pond',
  createdAt: 1,
  updatedAt: 1,
);

Conversation _chat(String id) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Pond',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  ),
  ChatStorageKind.openWebUi,
);

void main() {
  late AppDatabase db;
  late _Server server;
  late ProviderContainer container;
  late ChatBridgeCallHost host;

  List<({String id, String content, bool running})> shown() => [
    for (final message in container.read(chatMessagesProvider))
      (id: message.id, content: message.content, running: message.isStreaming),
  ];

  // The request as the send left it: the answer's words are on screen alone.
  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    server = _Server();
    final question = _entry('q1', 'user', 'Watch it', children: ['a1']);
    final answer = _entry(
      'a1',
      'assistant',
      '',
      parent: 'q1',
      more: {'model': 'm', 'done': false, 'isStreaming': true},
    );
    await db.chatsDao.upsertServerChat(
      rows: _rows({'q1': question, 'a1': answer}, 'a1'),
    );
    final client = ApiService(
      serverConfig: const ServerConfig(
        id: 's',
        name: 'Marsh',
        url: 'https://marsh.invalid',
      ),
      workerManager: WorkerManager(),
    )..dio.httpClientAdapter = server;
    client.dio.interceptors.clear();
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        isOnlineProvider.overrideWith((ref) => true),
        apiServiceProvider.overrideWithValue(client),
        reviewerModeProvider.overrideWithValue(false),
        isAuthenticatedProvider2.overrideWithValue(true),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        socketServiceProvider.overrideWithValue(null),
        chatDatabaseRepositoryProvider.overrideWithValue(_Chats(db)),
        workerManagerProvider.overrideWithValue(
          WorkerManager(worker: const InlineWorkerPort()),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      client.dispose();
      await db.close();
    });
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(isChatStreamingProvider, (_, _) {});
    container.read(activeConversationProvider.notifier).set(_chat('c1'));
    await pumpEventQueue();
    container
        .read(chatMessagesProvider.notifier)
        .updateMessageById(
          'a1',
          (message) => message.copyWith(
            content: _shown,
            isStreaming: true,
            metadata: {
              ...?message.metadata,
              'taskId': 't1',
              'taskConversationId': 'c1',
            },
          ),
        );
    host = container.read(
      Provider((ref) => ChatBridgeCallHost(ref, onNotice: (_) {})),
    );
    check(shown().last).equals((id: 'a1', content: _shown, running: true));
  });

  for (final endsItself in [false, true]) {
    test('in a Standard call words over an answer go out once, also where it '
        '${endsItself ? 'ends by itself then' : 'has to be stopped'}', () async {
      container.read(selectedModelProvider.notifier).set(_model);
      container.read(stopGenerationProvider)();
      if (endsItself) {
        container.read(chatMessagesProvider.notifier).finishStreaming();
      }
      await container.read(chatVoiceSendProvider)(
        container,
        'And egrets?',
        isVoiceMode: true,
      );
      await pumpEventQueue();
      check([
        for (final message in container.read(chatMessagesProvider))
          if (message.role == 'user') message.content,
      ]).deepEquals(['Watch it', 'And egrets?']);
      check(container.read(chatDraftQueueProvider)).isEmpty();
      check([
        for (final op in await db.outboxDao.activeForChat('c1')) op.kind,
      ]).deepEquals([OutboxKind.requestCompletion.name]);
    });
  }

  test('an answer waits for the person while Open WebUI asks over the socket',
      () async {
    final turn = host.follows('a1');
    final states = <DelegatedTurnState>[];
    final heard = turn.changes.listen(states.add);
    addTearDown(heard.cancel);
    Future<void> socketSays(String type, String chatId) async {
      container.read(openWebUiLivePromptProvider.notifier).handleSocketRequest(
        conversationId: chatId,
        type: type,
        data: {
          'title': 'Close the lock?',
          'message': 'Now',
          'interaction_id': 'i-1',
        },
        acknowledge: (_) {},
      );
      await pumpEventQueue();
    }

    await socketSays('confirmation', 'c2');
    check(states).isEmpty();
    await socketSays('request:interaction:done', 'c2');
    await socketSays('confirmation', 'c1');
    check(states).deepEquals([DelegatedTurnState.approval]);
    check(host.chatSnapshot().last['content'])
        .isNotNull()
        .contains('message a1; approval');
    await socketSays('request:interaction:done', 'c1');
    check(states).deepEquals([
      DelegatedTurnState.approval,
      DelegatedTurnState.working,
    ]);
    turn.close();
  });

  test('a stopped answer stays stopped when what the voice said of it is '
      'added', () async {
    final turn = host.follows('a1');
    await turn.cancel();
    await host.mergeSpeech('a1', {
      'speech': [
        {'transcript': 'I passed it on.'},
      ],
    });
    await pumpEventQueue();

    check(server.stops).isGreaterThan(0);
    check(container.read(isChatStreamingProvider)).isFalse();
    check(shown().last).equals((id: 'a1', content: _shown, running: false));
  });

  test(
    'a stopped answer keeps its words when small talk comes behind it',
    () async {
      final turn = host.follows('a1');
      await turn.cancel();
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: 'c1',
        messages: [
          for (final row in _rows({
            'a1': _entry('a1', 'assistant', '', children: ['q2']),
            'q2': _entry(
              'q2',
              'user',
              'Thanks',
              parent: 'a1',
              children: ['a2'],
            ),
            'a2': _entry(
              'a2',
              'assistant',
              'Sure.',
              parent: 'q2',
              more: {'done': true},
            ),
          }, 'a2').messages)
            if (row.id != 'a1') row,
        ],
        currentMessageId: 'a2',
        enqueueCompletion: false,
        updatedAt: 2,
      );
      await pumpEventQueue();
      // And once the answer is no longer the last message.
      await host.mergeSpeech('a1', {
        'speech': [
          {'transcript': 'I passed it on.'},
        ],
      });
      await pumpEventQueue();

      check(shown()).deepEquals([
        (id: 'q1', content: 'Watch it', running: false),
        (id: 'a1', content: _shown, running: false),
        (id: 'q2', content: 'Thanks', running: false),
        (id: 'a2', content: 'Sure.', running: false),
      ]);
    },
  );

  // A call's first request makes the chat, and Stop Work can come before its
  // first word, or before the chat has its server's id.
  for (final replaced in [false, true]) {
    for (final made in [true, false]) {
      test('a request ${replaced ? 'replaced' : 'stopped'} '
          '${made ? 'before its first word' : 'while its chat is made'} '
          'does not run again as it goes out', () async {
        final locks = container.read(chatLocksProvider);
        final active = container.read(activeConversationProvider.notifier);
        final id = made ? 'c1' : 'local:c1';
        if (!made) {
          await db.chatsDao.upsertServerChat(
            rows: _rows(
              {
                'q1': _entry('q1', 'user', 'Watch it', children: ['a1']),
                'a1': _entry(
                  'a1',
                  'assistant',
                  '',
                  parent: 'q1',
                  more: {'model': 'm', 'done': false, 'isStreaming': true},
                ),
              },
              'a1',
              chatId: id,
            ),
          );
          await db.chatsDao.hardDelete('c1');
          active.set(_chat(id));
          await pumpEventQueue();
          // A chat still being made is on screen as its send left it.
          container.read(chatMessagesProvider.notifier).addMessages([
            for (final (id, role) in [('q1', 'user'), ('a1', 'assistant')])
              ChatMessage(
                id: id,
                role: role,
                content: role == 'user' ? 'Watch it' : '',
                timestamp: DateTime.utc(2026),
              ),
          ]);
        }
        container
            .read(chatMessagesProvider.notifier)
            .updateMessageById(
              'a1',
              (message) => message.copyWith(content: '', isStreaming: true),
            );
        container.listen(openChatAnswersProvider, (_, _) {});
        await db.outboxDao.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: id,
          payload: const RequestCompletionPayload(
            assistantMessageId: 'a1',
            model: 'm',
          ).toJson(),
        );
        final request = (await db.outboxDao.claimNextRunnable(
          nowEpochSeconds: 100,
          busyChatIds: {},
        ))!;
        await pumpEventQueue();
        check(shown().last).equals((id: 'a1', content: '', running: true));

        // The chat's push has the lock as the stop comes.
        final push = Completer<void>();
        final another = Completer<void>();
        var chatId = id;
        final Future<void> pushed;
        if (made) {
          pushed = locks.runExclusive(id, () async {
            await push.future;
            // It stores what the server answered, the question alone.
            final question = (await db.messagesDao.getMessage(id, 'q1'))!;
            await db.messagesDao.upsertLocalEcho(
              _rows({
                'q1': {
                  ...jsonDecode(question.payload) as Map<String, dynamic>,
                  'timestamp': 2,
                },
              }, 'q1').messages.single,
            );
            await pumpEventQueue();
          });
          another.complete();
        } else {
          final remapper = IdRemapper(db);
          addTearDown(remapper.dispose);
          final follows = Provider(
            (ref) => remapper.remapEvents.listen((event) {
              chatId = event.toId;
              applyChatRemapToActiveConversation(ref, event);
              // Somebody writes to the chat under its new id.
              unawaited(locks.runExclusive(chatId, () => another.future));
            }),
          );
          addTearDown(container.read(follows).cancel);
          pushed = _pushOf(
            db,
            FakeSyncApiClient(FakeOpenWebUiServer())
              ..createChatGate = push.future,
            locks: locks,
            remapper: remapper,
          ).pushCreateChat(id);
        }
        final stopped = host.follows('a1').cancel(owed: replaced);
        await pumpEventQueue();
        check(shown().last.running).isFalse();
        push.complete();
        await pushed;
        await pumpEventQueue();
        if (!made) {
          check(chatId).not((it) => it.startsWith('local:'));
          final stored = (await db.messagesDao.getMessage(chatId, 'a1'))!;
          check((jsonDecode(stored.payload) as Map)['done'])
              .not((it) => it.equals(true));
          another.complete();
        }
        await stopped;
        await pumpEventQueue();
        final stored = (await db.messagesDao.getMessage(chatId, 'a1'))!;
        check((jsonDecode(stored.payload) as Map)['done']).equals(true);
        final left = await db.outboxDao.activeForChat(chatId);
        for (final op in left) {
          if (op.kind != OutboxKind.requestCompletion.name) continue;
          check(requestCompletionStopped(op.payload)).isTrue();
        }
        await db.outboxDao.markDone(request.seq);
        await host.mergeSpeech('a1', {
          'speech': [
            {'transcript': 'I passed it on.'},
          ],
        });
        await pumpEventQueue();
        check(container.read(isChatStreamingProvider)).isFalse();
        check(shown().every((message) => !message.running)).isTrue();
      });
    }
  }

  test('a stopped answer is not sent as finished until the server has taken '
      'the stop', () async {
    server.stopGate = Completer<void>();
    final stopped = host.follows('a1').cancel();
    await pumpEventQueue();
    await host.mergeSpeech('a1', {
      'speech': [
        {'transcript': 'I passed it on.'},
      ],
    });

    // A copy saved while the answer streamed says nothing of its end.
    final owui = FakeOpenWebUiServer()
      ..seedChat(
        id: 'c1',
        blob: {
          'title': 'Pond',
          'history': {
            'currentId': 'a1',
            'messages': {
              'q1': _entry('q1', 'user', 'Watch it', children: ['a1']),
              'a1': _entry('a1', 'assistant', 'The heron', parent: 'q1'),
            },
          },
        },
        createdAt: 1,
        updatedAt: 1,
      )
      ..runTask('c1', 't1');
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    final push = _pushOf(
      db,
      FakeSyncApiClient(owui),
      locks: container.read(chatLocksProvider),
      remapper: remapper,
    );
    Map<Object?, Object?> onServer() =>
        ((owui.getChatById('c1')!['chat'] as Map)['history']
                as Map)['messages']['a1']
            as Map;
    await check(push.pushUpdateChat('c1')).throws<OutboxDeferralException>();
    check(onServer()['content']).equals('The heron');
    check(onServer()['done']).isNull();

    server.stopGate!.complete();
    await stopped;
    owui.endTask('c1', 't1');
    // That task may still save its last words.
    await check(push.pushUpdateChat('c1')).throws<TimedOutboxDeferral>();
    await push.pushUpdateChat('c1');
    check(onServer()['content']).equals(_shown);
    check(onServer()['done']).equals(true);
  });

  // Only this device knows of the stop until the server has taken it.
  for (final (theirs, content, done) in [
    ('The heron', _shown, true),
    (_shown, _shown, true),
    // Still written there, with more than was shown here.
    ('$_shown and waits', '$_shown and waits', false),
  ]) {
    test('a pull of the unfinished "$theirs" leaves the stopped answer '
        '${done ? 'ended' : 'running'}', () async {
      server.stopGate = Completer<void>();
      final stopped = host.follows('a1').cancel();
      await pumpEventQueue();
      await db.chatsDao.mergeServerChat(
        server: _rows({
          'q1': _entry('q1', 'user', 'Watch it', children: ['a1']),
          'a1': _entry(
            'a1',
            'assistant',
            theirs,
            parent: 'q1',
            more: {'model': 'm', 'done': false},
          ),
        }, 'a1'),
        refreshWhenClean: true,
      );
      final stored = (await db.messagesDao.getMessage('c1', 'a1'))!;
      check(stored.content).equals(content);
      check((jsonDecode(stored.payload) as Map)['done']).equals(done);
      server.stopGate!.complete();
      await stopped;
    });
  }

  test('a stop is told once the server took it, while its end is still being '
      'stored', () async {
    server.readGate = Completer<void>();
    DelegatedStop? told;
    unawaited(host.follows('a1').cancel().then((stop) => told = stop));
    await pumpEventQueue();
    check(server.reads).isGreaterThan(0);
    check(told).equals(DelegatedStop.stopped);
    server.readGate!.complete();
    await pumpEventQueue();
    final row = (await db.messagesDao.getMessage('c1', 'a1'))!;
    check(row.content).equals(_shown);
  });

  test('a stopped end that could not be stored is stored before the next '
      'turn', () async {
    await db.customStatement(
      'CREATE TEMP TRIGGER messages_refused BEFORE UPDATE ON messages '
      "BEGIN SELECT RAISE(ABORT, 'refused'); END",
    );
    // The server took it: what failed here is not told as unconfirmed.
    check(await host.follows('a1').cancel()).equals(DelegatedStop.stopped);
    await pumpEventQueue();
    Future<Object?> done() async {
      final row = (await db.messagesDao.getMessage('c1', 'a1'))!;
      return (jsonDecode(row.payload) as Map)['done'];
    }

    check(await done()).equals(false);
    await db.customStatement('DROP TRIGGER messages_refused');
    container.read(selectedModelProvider.notifier).set(_model);
    final next = await host.delegate('And the boat?', userVoice: const {});
    addTearDown(next.close);
    check(await done()).equals(true);
    check(shown().map((message) => message.content)).contains('And the boat?');
    final row = (await db.messagesDao.getMessage('c1', 'a1'))!;
    check(row.content).equals(_shown);
  });

  test(
    'the server\'s copy of a stopped answer still takes its place',
    () async {
      await host.follows('a1').cancel();
      await pumpEventQueue();
      final stored = (await db.messagesDao.getMessage('c1', 'a1'))!;
      check(stored.content).equals(_shown);
      check(stored.dirty).isFalse();
      check(await db.outboxDao.activeForChat('c1')).isEmpty();

      await db.chatsDao.mergeServerChat(
        server: _rows({
          'q1': _entry('q1', 'user', 'Watch it', children: ['a1']),
          'a1': _entry(
            'a1',
            'assistant',
            '$_shown and waits',
            parent: 'q1',
            more: {'model': 'm', 'done': true},
          ),
        }, 'a1'),
        refreshWhenClean: true,
      );
      await pumpEventQueue();
      check(shown().last)
          .equals((id: 'a1', content: '$_shown and waits', running: false));
    },
  );
}

PushSync _pushOf(
  AppDatabase db,
  FakeSyncApiClient client, {
  required ConversationLocks locks,
  required IdRemapper remapper,
}) => PushSync(
  client: client,
  db: db,
  chatLocks: locks,
  folderLocks: FolderLocks(),
  clock: SystemSyncClock(),
  remapper: remapper,
);

class _Chats extends Fake implements ChatDatabaseRepository {
  _Chats(this.db);

  final AppDatabase db;

  @override
  Future<ChatDatabaseLocation?> resolveChat(
    String chatId, {
    ChatStorageKind? preferred,
  }) async =>
      ChatDatabaseLocation(database: db, storage: ChatStorageKind.openWebUi);
}

/// A server that runs the chat's task until it is told to stop.
class _Server implements HttpClientAdapter {
  var stops = 0;

  /// Holds the answer to a stop.
  Completer<void>? stopGate;

  /// Holds the chat as the server has it, which a stopped answer is compared
  /// with, and says that no task ran.
  Completer<void>? readGate;
  int reads = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path.contains('stop')) {
      stops += 1;
      await stopGate?.future;
    } else if (readGate != null && options.path.contains('/chats/')) {
      reads += 1;
      await readGate!.future;
    }
    return ResponseBody.fromString(
      jsonEncode({
        'task_ids': stops == 0 && readGate == null ? ['t1'] : const <String>[],
      }),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
