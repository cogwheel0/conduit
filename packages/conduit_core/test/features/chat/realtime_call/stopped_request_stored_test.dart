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
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/worker_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

const _shown = 'The heron stands by the pond';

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
        final pushed = locks.runExclusive(id, () async {
          await push.future;
          if (made) {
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
            return;
          }
          final remapper = IdRemapper(db);
          await remapper.remapChat(
            localId: id,
            serverId: 'c1',
            serverCreatedAt: 1,
            serverUpdatedAt: 1,
          );
          locks.remapKeyInPlace(fromId: id, toId: 'c1');
          active.remapIdInPlace(fromId: id, toId: 'c1');
          await remapper.dispose();
        });
        final stopped = host.follows('a1').cancel(owed: replaced);
        await pumpEventQueue();
        check(shown().last.running).isFalse();
        push.complete();
        await pushed;
        await stopped;
        await pumpEventQueue();
        final left = await db.outboxDao.activeForChat('c1');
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

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path.contains('stop')) stops += 1;
    return ResponseBody.fromString(
      jsonEncode({
        'task_ids': stops == 0 ? ['t1'] : const <String>[],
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
