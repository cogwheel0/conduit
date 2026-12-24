import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/empty_answers.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Keeps the messages an update leaves out and moves the chat's end to the
/// last reply, as Open WebUI does (`merge_history` and
/// `_repair_chat_current_id` in `models/chats.py`, 0.14.3).
class _KeepingClient extends FakeSyncApiClient implements ChatOwnershipProbe {
  _KeepingClient(super.server);

  @override
  Future<ChatOwnership> chatOwnership(String chatId) async =>
      ChatOwnership.owns;

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    final stored = _messages(server.getChatById(id));
    final updated = await super.updateChat(id, fullBlob);
    if (updated == null) return null;
    final chat = updated['chat'] as Map<String, dynamic>;
    final messages = {...stored, ..._messages(updated)};
    for (final message in messages.values) {
      message['childrenIds'] = [
        for (final child in messages.values)
          if (child['parentId'] == message['id']) child['id'],
      ];
    }
    var current = (chat['history'] as Map)['currentId'] as String?;
    List<Object?> below(String? id) =>
        messages[id]?['childrenIds'] as List<Object?>? ?? const [];
    while (below(current).isNotEmpty) {
      current = below(current).last as String;
    }
    return server.saveFromTask(id, {
      ...chat,
      'history': {'messages': messages, 'currentId': current},
    });
  }
}

Map<String, Map<String, dynamic>> _messages(Map<String, dynamic>? chat) => {
  if (chat?['chat'] case {'history': {'messages': final Map messages}})
    for (final MapEntry(:key, :value) in messages.entries)
      key as String: Map<String, dynamic>.from(value as Map),
};

class _Clock implements SyncClock {
  int now = 7000;

  @override
  int nowEpochSeconds() => now;
}

class _NothingAsked implements RequestCompletionRunner {
  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async => fail('nothing is asked again');
}

/// A question whose answer the app took back, once a save had put the empty
/// answer on the server.
void main() {
  late AppDatabase db;
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late PullSync pull;
  late OutboxDrainer outbox;
  late _Clock clock;

  Map<String, dynamic> chat(
    Map<String, dynamic> answer, {
    Map<String, dynamic>? after,
  }) => {
    'title': 'Birds',
    'history': {
      'currentId': after == null ? 'a1' : 'u2',
      'messages': {
        'u1': {
          'id': 'u1',
          'parentId': null,
          'childrenIds': ['a1'],
          'role': 'user',
          'content': 'Any herons?',
          'timestamp': 1,
        },
        'a1': {
          'id': 'a1',
          'parentId': 'u1',
          'childrenIds': [if (after != null) 'u2'],
          'role': 'assistant',
          'content': '',
          'timestamp': 1,
          ...answer,
        },
        'u2': ?after,
      },
    },
  };

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    clock = _Clock();
    server = FakeOpenWebUiServer(nowEpochSeconds: () => clock.now);
    client = _KeepingClient(server);
    final locks = ConversationLocks();
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    outbox = OutboxDrainer(
      db: db,
      clock: clock,
      backoff: Backoff(jitter: () => 0),
      isOnline: () => true,
      completion: _NothingAsked(),
      adapters: [
        ChatAdapter(
          pull: pull,
          push: PushSync(
            client: client,
            db: db,
            chatLocks: locks,
            folderLocks: FolderLocks(),
            clock: clock,
            remapper: remapper,
          ),
        ),
      ],
    );
    server.seedChat(id: 'c1', blob: chat({}), createdAt: 1, updatedAt: 90);
    await pull.run();
    await db.chatsDao.setLastReadAt('c1', clock.now);
    await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: 'c1',
      payload: const RequestCompletionPayload(
        assistantMessageId: 'a1',
        model: 'm',
      ).toJson(),
    );
  });

  Future<void> cancel() =>
      db.chatsDao.cancelQueuedCompletion('c1', assistantMessageId: 'a1');

  Future<void> sync() async {
    await outbox.drain();
    clock.now += 100;
    await pull.run();
  }

  Future<List<(String, String)>> shown() async => [
    for (final message in assembleConversation(
      (await db.chatsDao.getChat('c1'))!,
      await db.messagesDao.getForChat('c1'),
    ).messages)
      (message.id, message.content),
  ];

  const question = ('u1', 'Any herons?');

  for (final (way, takeBack) in <(String, Future<void> Function())>[
    ('Cancel', cancel),
    ('Stop', () => db.chatsDao.cancelPendingCompletion('c1')),
  ]) {
    test('never written stays away after $way, and is no news', () async {
      await takeBack();
      await sync();
      // Something else changes the chat.
      server.saveFromTask('c1', {'tags': <String>[]});
      await sync();

      check(await shown()).deepEquals([question]);
      check(_messages(server.getChatById('c1')).keys).deepEquals(['u1']);
      check((await db.chatsDao.getChat('c1'))!.heldUnread).isFalse();
    });
  }

  for (final (name, answer) in [
    ('text', {'content': 'Three herons.', 'done': true}),
    (
      'an error',
      {
        'done': true,
        'error': {'content': 'No such model'},
      },
    ),
    (
      'a picture',
      {
        'done': true,
        'files': [
          {'type': 'image', 'url': 'heron.png'},
        ],
      },
    ),
  ]) {
    test('that the server finished with $name meanwhile shows', () async {
      server.saveFromTask('c1', chat(answer));
      await cancel();
      await sync();

      check([for (final (id, _) in await shown()) id]).deepEquals(['u1', 'a1']);
    });
  }

  test('that the server finished meanwhile shows with an older save '
      'waiting', () async {
    server.saveFromTask('c1', chat({'content': 'Three herons.', 'done': true}));
    await db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
    await cancel();
    await sync();

    check(await shown()).deepEquals([question, ('a1', 'Three herons.')]);
  });

  test('that the server finishes before the delete is tried again '
      'shows', () async {
    client.failWriteIds.add('c1');
    await cancel();
    await outbox.drain();
    client.failWriteIds.clear();
    server.saveFromTask('c1', chat({'content': 'Three herons.', 'done': true}));
    clock.now += 100;
    await sync();

    check(await shown()).deepEquals([question, ('a1', 'Three herons.')]);
  });

  test('that the server finishes before a refused delete is tried again '
      'shows', () async {
    await cancel();
    final delete = (await db.outboxDao.activeForChat('c1'))
        .singleWhere((op) => op.kind == OutboxKind.deleteMessages.name);
    await db.outboxDao.markParked(delete.seq, error: 'refused');
    server.saveFromTask('c1', chat({'content': 'Three herons.', 'done': true}));
    await sync();

    check(await db.outboxDao.opBySeq(delete.seq)).isNull();
    check(await shown()).deepEquals([question, ('a1', 'Three herons.')]);
  });

  test('that holds only a tool call is not empty', () async {
    final toolCall = {
      'type': 'function_call',
      'id': 'call-1',
      'call_id': 'call-1',
      'name': 'find_birds',
      'arguments': '{}',
      'status': 'completed',
    };
    server
      ..seedChat(id: 'c2', blob: chat({}), createdAt: 1, updatedAt: 90)
      ..seedChat(
        id: 'c3',
        blob: chat({
          'done': true,
          'output': [toolCall],
        }),
        createdAt: 1,
        updatedAt: 90,
      );

    check(await emptyAnswersAmong(client, db, 'c2', ['a1'])).deepEquals(['a1']);
    check(await emptyAnswersAmong(client, db, 'c3', ['a1'])).isEmpty();
  });

  for (final (name, stored) in [
    ('still being written', chat({'done': false})),
    (
      'followed by a message from elsewhere',
      chat(
        {},
        after: {
          'id': 'u2',
          'parentId': 'a1',
          'childrenIds': <String>[],
          'role': 'user',
          'content': 'Anyone?',
          'timestamp': 2,
        },
      ),
    ),
  ]) {
    test('$name is not deleted on the server', () async {
      server.saveFromTask('c1', stored);
      await cancel();
      await sync();

      check(_messages(server.getChatById('c1')).keys).contains('a1');
    });
  }
}
