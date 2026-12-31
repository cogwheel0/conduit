import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart' show OutboxKind;
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show MessageRowData;
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

const _chat = 'srv-shelves';

/// Syncs of a chat with an answer that ended here without this device knowing that
/// it has, marked as still to be sent.
void main() {
  late FakeOpenWebUiServer server;
  late AppDatabase db;
  late PullSync pull;
  late OutboxDrainer drainer;
  late List<Map<String, dynamic>> saves;
  late _Clock clock;

  /// [model]'s answer, without a word: on the server as it began, here as it ended.
  Future<void> start(String model, {Map<String, dynamic> here = const {}}) async {
    clock = _Clock();
    server = FakeOpenWebUiServer(nowEpochSeconds: () => clock.now);
    saves = [];
    final client = FakeSyncApiClient(server)
      ..onUpdateChat = (_, blob) => saves.add(blob);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final locks = ConversationLocks();
    final remapper = IdRemapper(db);
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    drainer = OutboxDrainer(
      db: db,
      clock: clock,
      backoff: Backoff(jitter: () => 0),
      isOnline: () => true,
      completion: _NoCompletions(),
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
    Map<String, dynamic> message(String id, String? parent, String? child) => {
      'id': id,
      'parentId': parent,
      'childrenIds': [?child],
      'role': id.startsWith('q') ? 'user' : 'assistant',
      'content': id.startsWith('q') ? 'Which shelf?' : '',
      'timestamp': 100,
    };
    server.seedChat(
      id: _chat,
      blob: {
        'title': 'Shelves',
        'history': {
          'messages': {
            'q1': message('q1', null, 'a1'),
            'a1': {
              ...message('a1', 'q1', 'q2'),
              'model': model,
              'isStreaming': true,
            },
            'q2': message('q2', 'a1', null),
          },
          'currentId': 'q2',
        },
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.run();
    final row = (await db.messagesDao.getMessage(_chat, 'a1'))!;
    await db.update(db.messages).replace(
      row.copyWith(
        dirty: true,
        payload: jsonEncode({
          ...jsonDecode(row.payload) as Map<String, dynamic>,
          'isStreaming': false,
          'done': true,
          'error': {
            'content': 'Connection lost. Please retry.',
            'conduitError': {'code': 'cutOff'},
          },
          'metadata': {'endUnknown': true},
          ...here,
        }),
      ),
    );
    // Something else had the chat read again.
    server.updateChat(_chat, {'history': {'messages': <String, dynamic>{}}});
  }

  Future<void> sync() async {
    clock.now += 300;
    await pull.run();
    await drainer.drain();
  }

  Map<String, dynamic> there() =>
      ((server.getChatById(_chat)!['chat'] as Map)['history']
              as Map)['messages']['a1']
          as Map<String, dynamic>;
  int dated() => server.getChatById(_chat)!['updated_at'] as int;
  Future<MessageRow> here() async =>
      (await db.messagesDao.getMessage(_chat, 'a1'))!;

  /// Nothing waits, in the queue or in the chat.
  Future<void> nothingWaits() async {
    check(await db.select(db.outboxOps).get()).isEmpty();
    check((await here()).dirty).isFalse();
    check((await db.chatsDao.getChat(_chat))!.dirty).isFalse();
  }

  // Another device can still run the Hermes one, and this one only show it.
  for (final model in ['kettle-model', 'hermes:agent:default']) {
    test('an answer of $model that may still be written is not saved, and the chat '
        'keeps its date', () async {
      await start(model);
      final (date, copy) = (dated(), jsonEncode(there()));
      for (var i = 0; i < 3; i++) {
        await sync();
      }
      check(saves).isEmpty();
      check(dated()).equals(date);
      check(jsonEncode(there())).equals(copy);
      await nothingWaits();
      check(jsonDecode((await here()).payload) as Map)
          .has((it) => it['error'], 'error')
          .isNotNull();
    });
  }

  test('a question asked under another device\'s Hermes answer leaves that as it '
      'is on the server', () async {
    await start('hermes:agent:default');
    final copy = {...there()}..remove('childrenIds');
    MessageRowData row(MessageRow of, Map<String, dynamic> payload) =>
        MessageRowData(
          id: '${payload['id']}',
          chatId: _chat,
          parentId: payload['parentId'] as String?,
          role: '${payload['role']}',
          content: '${payload['content']}',
          model: of.model,
          createdAt: of.createdAt,
          orderIndex: of.orderIndex,
          payload: payload,
        );
    // A Hermes turn stores the answer above it, too.
    final above = await here();
    await db.chatsDao.appendMessagesWithUpdateOp(
      chatId: _chat,
      messages: [
        row(above, {
          ...jsonDecode(above.payload) as Map<String, dynamic>,
          'childrenIds': ['q2', 'q3'],
        }),
        row(above, {
          'id': 'q3',
          'parentId': 'a1',
          'childrenIds': <String>[],
          'role': 'user',
          'content': 'And the bottom one?',
        }),
      ],
      currentMessageId: 'q3',
      updatedAt: clock.now,
      enqueueCompletion: false,
    );
    for (var i = 0; i < 3; i++) {
      await sync();
    }
    check([
      for (final save in saves)
        ...((save['history'] as Map)['messages'] as Map).keys,
    ]).deepEquals(['q3']);
    check({...there()}..remove('childrenIds')).deepEquals(copy);
    await nothingWaits();
  });

  test('a rating of such an answer waits, without a save, and goes once the '
      'answer is whole', () async {
    await start('kettle-model', here: {'annotation': {'rating': 1}});
    for (var i = 0; i < 3; i++) {
      await sync();
    }
    check(saves).isEmpty();
    check((await here()).dirty).isTrue();

    clock.now += 300;
    server.saveFromTask(_chat, {
      'history': {
        'messages': {
          'a1': {...there(), 'content': 'The top one.', 'done': true},
        },
      },
    });
    await sync();
    check(there())
      ..has((it) => it['content'], 'content').equals('The top one.')
      ..has((it) => it['annotation'], 'annotation')
          .isA<Map>()
          .deepEquals({'rating': 1});
    await sync();
    check(saves).length.equals(1);
    await nothingWaits();
  });

  test('an update with nothing in it is done without a save', () async {
    await start('kettle-model');
    await (db.update(db.messages)..where((t) => t.id.equals('a1'))).write(
      const MessagesCompanion(dirty: Value(false)),
    );
    await db.outboxDao.enqueue(
      kind: OutboxKind.updateChat,
      chatId: _chat,
      payload: const {'v': 2},
    );
    final date = dated();
    await drainer.drain();
    check(saves).isEmpty();
    check(dated()).equals(date);
    await nothingWaits();
  });
}

final class _Clock implements SyncClock {
  int now = 7000;

  @override
  int nowEpochSeconds() => now;
}

final class _NoCompletions implements RequestCompletionRunner {
  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {}
}
