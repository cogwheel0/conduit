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
  late _Client client;
  late PullSync pull;
  late OutboxDrainer drainer;
  late List<Map<String, dynamic>> saves;
  late _Clock clock;

  /// [model]'s answer, without a word: on the server as it began, here as it ended.
  /// [asked] here, it is the last message of the chat.
  Future<void> start(
    String model, {
    Map<String, dynamic> here = const {},
    bool asked = false,
  }) async {
    clock = _Clock();
    server = FakeOpenWebUiServer(nowEpochSeconds: () => clock.now);
    saves = [];
    client = _Client(server)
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
              ...message('a1', 'q1', asked ? null : 'q2'),
              'model': model,
              'isStreaming': true,
            },
            if (!asked) 'q2': message('q2', 'a1', null),
          },
          'currentId': asked ? 'a1' : 'q2',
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
        serverPrint: asked ? const Value(null) : const Value.absent(),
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

  for (final there in [true, false]) {
    for (final rated in [true, false]) {
      for (final keepsLeftOut in [true, false]) {
        test('one asked for here, the last of the chat, is not saved either: '
            '${there ? '' : 'not '}on the server, ${rated ? '' : 'not '}rated, '
            '${keepsLeftOut ? 'a newer' : 'an older'} server', () async {
          await start(
            'kettle-model',
            asked: true,
            here: {
              if (rated) 'annotation': {'rating': 1},
            },
          );
          client.keepsLeftOut = keepsLeftOut;
          if (!there) {
            server.deleteChatMessage(_chat, 'a1');
          }
          final date = dated();
          for (var i = 0; i < 3; i++) {
            await sync();
          }
          check(saves).isEmpty();
          check(dated()).equals(date);
          // Only this device has it, or the rating.
          check((await here()).dirty).equals(rated || !there);
          check(await db.select(db.outboxOps).get()).isEmpty();

          // Nothing has the chat read, and weighed, again.
          final reads = client.chatFetchStarts.length;
          await sync();
          check(client.chatFetchStarts.length - reads).isLessOrEqual(1);
        });
      }
    }
  }

  test('another branch chosen goes without a message', () async {
    await start('kettle-model');
    await (db.update(db.messages)..where((t) => t.id.equals('a1'))).write(
      const MessagesCompanion(dirty: Value(false)),
    );
    await db.chatsDao.patchChatCurrentMessageWithOutbox(
      _chat,
      'a1',
      updatedAt: clock.now,
    );
    await drainer.drain();
    check(saves).deepEquals([
      {
        'history': {'messages': <String, dynamic>{}, 'currentId': 'a1'},
      },
    ]);
  });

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

  /// The server ends the answer, within the second that the chat is dated.
  void endsInItsSecond() {
    clock.now = dated();
    server.saveFromTask(_chat, {
      'history': {
        'messages': {
          'a1': {...there(), 'content': 'The top one.', 'done': true},
        },
      },
    });
    check(dated()).equals(clock.now);
  }

  test('a rating goes once the answer is whole, though the chat keeps its date',
      () async {
    await start('kettle-model', here: {'annotation': {'rating': 1}});
    await sync();
    check((await db.chatsDao.getChat(_chat))!.serverUpdatedAt).equals(dated());

    endsInItsSecond();
    await pull.pullChat(_chat);
    await sync();
    check(there()['annotation']).isA<Map>().deepEquals({'rating': 1});
    await sync();
    check((await here()).content).equals('The top one.');
    check(saves).length.equals(1);
    await nothingWaits();
  });

  for (final (whole, wordsBefore) in [
    (true, false),
    (true, true),
    (false, false),
  ]) {
    test('an answer that ${whole ? 'ends' : 'gets words'} on the server between the '
        'two reads of a push that saves nothing is '
        '${whole ? 'taken by the next pull' : 'no news yet'}'
        '${wordsBefore ? ', its words there at the first' : ''}', () async {
      await start('kettle-model');
      await sync();
      check((await db.chatsDao.getChat(_chat))!.serverUpdatedAt)
          .equals(dated());
      await (db.update(db.messages)..where((t) => t.id.equals('a1'))).write(
        const MessagesCompanion(dirty: Value(true)),
      );
      await db.outboxDao.enqueue(
        kind: OutboxKind.updateChat,
        chatId: _chat,
        payload: const {'v': 2},
      );
      void getsWords(String words) {
        clock.now = dated();
        server.saveFromTask(_chat, {
          'history': {
            'messages': {
              'a1': {...there(), 'content': words},
            },
          },
        });
      }

      var reads = 0;
      client.onRead = () {
        reads++;
        if (reads == 1 && wordsBefore) getsWords('The top one.');
        if (reads != 2) return;
        whole ? endsInItsSecond() : getsWords('The');
      };
      await drainer.drain();
      check(reads).equals(2);
      check(saves).isEmpty();
      client.onRead = null;
      check((await db.chatsDao.getChat(_chat))!.heldUnread).equals(whole);

      await sync();
      check((await here()).content).equals(whole ? 'The top one.' : '');
      await nothingWaits();
    });
  }

  test('an answer whose words are here already is read again for its end, and is '
      'no news', () async {
    await start('kettle-model', here: {'content': 'The top one.'});
    await sync();
    final row = await here();
    await db.update(db.messages).replace(
      row.copyWith(content: 'The top one.', dirty: true),
    );
    await db.chatsDao.setLastReadAt(_chat, clock.now);
    await db.outboxDao.enqueue(
      kind: OutboxKind.updateChat,
      chatId: _chat,
      payload: const {'v': 2},
    );
    var reads = 0;
    client.onRead = () {
      if (++reads == 2) endsInItsSecond();
    };
    await drainer.drain();
    check(reads).equals(2);
    check(saves).isEmpty();
    client.onRead = null;
    check((await db.chatsDao.getChat(_chat))!.heldUnread).isFalse();

    await sync();
    final after = await here();
    check(after.content).equals('The top one.');
    check(jsonDecode(after.payload) as Map)
      ..has((it) => it['error'], 'error').isNull()
      ..has((it) => it['done'], 'done').equals(true);
    check((await db.chatsDao.getChat(_chat))!.heldUnread).isFalse();
    await nothingWaits();
  });

  test('an answer whose words are here already is read again for its end, too, '
      'where the save was of something else', () async {
    await start('kettle-model', here: {'content': 'The top one.'});
    server.saveFromTask(_chat, {
      'history': {
        'messages': {
          'a1': {...there(), 'content': 'The top one.'},
        },
      },
    });
    await sync();
    await (db.update(db.messages)..where((t) => t.id.equals('a1'))).write(
      const MessagesCompanion(content: Value('The top one.')),
    );
    // All within the second of the chat's date.
    clock.now = dated();
    await db.chatsDao.patchChatCurrentMessageWithOutbox(
      _chat,
      'a1',
      updatedAt: clock.now,
    );
    client.onUpdateChat = (_, blob) {
      saves.add(blob);
      endsInItsSecond();
    };
    await drainer.drain();
    check(saves).length.equals(1);
    client.onUpdateChat = null;
    check((await db.chatsDao.getChat(_chat))!.heldUnread).isFalse();

    await sync();
    check(jsonDecode((await here()).payload) as Map)
      ..has((it) => it['error'], 'error').isNull()
      ..has((it) => it['done'], 'done').equals(true);
    check((await db.chatsDao.getChat(_chat))!.heldUnread).isFalse();
    await nothingWaits();
  });

  test('words of such an answer that a save of something else came by are news, and '
      'taken by the next pull', () async {
    await start('kettle-model');
    await sync();
    server.saveFromTask(_chat, {
      'history': {
        'messages': {
          'a1': {...there(), 'content': 'The top one.'},
        },
      },
    });
    await (db.update(db.messages)..where((t) => t.id.equals('a1'))).write(
      const MessagesCompanion(dirty: Value(true)),
    );
    await db.chatsDao.patchChatCurrentMessageWithOutbox(
      _chat,
      'a1',
      updatedAt: clock.now,
    );
    await drainer.drain();
    check(saves).length.equals(1);
    check((await db.chatsDao.getChat(_chat))!.heldUnread).isTrue();

    await sync();
    check((await here()).content).equals('The top one.');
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

final class _Client extends FakeSyncApiClient {
  _Client(super.server);

  /// Before each read of the chat.
  void Function()? onRead;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) {
    onRead?.call();
    return super.getChatRaw(id);
  }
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
