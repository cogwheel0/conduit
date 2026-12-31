import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart' show OutboxKind;
import 'package:conduit_core/database/daos/outbox_kept_deletes.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show kSettledHereMetadataKey;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, Variable, VirtualTableInfo;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../support/read_tap.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

/// The chat, by the id it has here.
late String _chatId;

/// Holds each save or creation, and the first read, until a test lets it go.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  Completer<void>? holdSaves, holdReads;
  Completer<void> asked = Completer<void>();

  /// What becomes of a save the server has taken.
  Object? answerLost;

  /// An Open WebUI before 0.10.0: a save is the whole chat.
  bool takesWhole = false;

  Future<void> _held(Completer<void>? hold) async {
    if (hold == null) return;
    if (!asked.isCompleted) asked.complete();
    await hold.future;
  }

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) async {
    await _held(holdSaves);
    final response = await super.createChat(chatBlob, folderId: folderId);
    if (answerLost case final lost?) {
      answerLost = null;
      throw lost;
    }
    return response;
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    await _held(holdReads);
    return super.getChatRaw(id);
  }

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    await _held(holdSaves);
    var response = await super.updateChat(id, fullBlob);
    if (takesWhole && response != null) {
      final blob = server.getChatById(id)!['chat'] as Map<String, dynamic>;
      final sent = (fullBlob['history'] as Map)['messages'] as Map;
      ((blob['history'] as Map)['messages'] as Map).removeWhere(
        (key, _) => !sent.containsKey(key),
      );
      server.seedChat(id: id, blob: blob, createdAt: 100, updatedAt: 7000);
      response = server.getChatById(id);
    }
    if (answerLost case final lost?) {
      answerLost = null;
      throw lost;
    }
    return response;
  }
}

/// Turns write into a chat while a save of it waits for the server.
void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late ReadTap reads;
  late AppDatabase db;
  late ConversationLocks locks;
  late PushSync push;
  late PullSync pull;

  setUp(() {
    _chatId = 'srv-kiln';
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    client = _Client(server);
    reads = ReadTap();
    db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
    addTearDown(db.close);
    locks = ConversationLocks();
    final remapper = IdRemapper(db);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: _Clock(),
      remapper: remapper,
    );
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
  });

  MessageRowData message(
    String id, {
    String? parent,
    List<String> children = const [],
    String text = '',
    bool? done,
    Map<String, dynamic>? metadata,
  }) {
    final role = id.startsWith('q') ? 'user' : 'assistant';
    final at = 100 + ['q1', 'a1', 'q2', 'a2', 'q3', 'a3'].indexOf(id);
    return MessageRowData(
      id: id,
      chatId: _chatId,
      parentId: parent,
      role: role,
      content: text,
      model: role == 'user' ? null : 'kettle-model',
      createdAt: at,
      orderIndex: 0,
      payload: {
        'id': id,
        'parentId': parent,
        'childrenIds': children,
        'role': role,
        'content': text,
        'timestamp': at,
        if (role == 'assistant') 'model': 'kettle-model',
        'done': ?done,
        'metadata': ?metadata,
      },
    );
  }

  Future<void> append(List<MessageRowData> messages, {String? end}) =>
      db.chatsDao.appendMessagesWithUpdateOp(
        chatId: _chatId,
        messages: messages,
        currentMessageId: end,
        updatedAt: 6500,
        enqueueCompletion: false,
      );

  /// A turn's write, as a Direct one's.
  Future<void> turnWrites(List<MessageRowData> messages, {String? end}) =>
      locks.runTurnWrite(_chatId, () => append(messages, end: end));

  /// The start of a second turn, under the first answer.
  Future<void> secondTurn() => turnWrites([
    message('a1', parent: 'q1', children: ['q2'], text: 'Celadon.', done: true),
    message('q2', parent: 'a1', children: ['a2'], text: 'And the kiln?'),
    message('a2', parent: 'q2'),
  ], end: 'a2');

  /// A chat of the server's, and in it a turn made here: its answer as
  /// [text], finished or not.
  Future<void> seed({String text = 'Celadon.', bool done = true}) async {
    server.seedChat(
      id: _chatId,
      blob: {
        'title': 'Kiln',
        'history': {'messages': <String, dynamic>{}, 'currentId': null},
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.pullChat(_chatId);
    await append([
      message('q1', children: ['a1'], text: 'Which glaze?'),
      message('a1', parent: 'q1', text: text, done: done ? true : null),
    ], end: 'a1');
  }

  /// A turn made here in a chat that the server is yet to have.
  Future<void> seedNew({String text = 'Celadon.', bool done = true}) async {
    _chatId = 'local:kiln';
    final messages = [
      message('q1', children: ['a1'], text: 'Which glaze?'),
      message('a1', parent: 'q1', text: text, done: done ? true : null),
    ];
    final rows = ChatBlobMapper.blobToRows(
      chatId: _chatId,
      blob: {
        'title': 'Kiln',
        'history': {
          'messages': {for (final m in messages) m.id: m.payload},
          'currentId': 'a1',
        },
      },
      title: 'Kiln',
      createdAt: 6400,
      updatedAt: 6400,
    );
    await db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: createChatContentHash(rows),
    );
  }

  Map<String, dynamic> stored() =>
      ((server.getChatById(_chatId)!['chat'] as Map)['history']
              as Map)['messages']
          as Map<String, dynamic>;

  Future<Set<String>> toSend() async => {
    for (final row in await db.messagesDao.getForChat(_chatId))
      if (row.dirty) row.id,
  };

  /// Runs the queued creation or save of the chat, one after the other, as the drainer
  /// does. A failed one waits.
  Future<Object?> save() async {
    final op = (await db.outboxDao.claimNextRunnable(
      nowEpochSeconds: 7000,
      busyChatIds: {},
    ))!;
    try {
      if (op.kind == OutboxKind.createChat.name) {
        _chatId =
            await push.pushCreateChat(
              _chatId,
              contentHash: op.contentHash,
              seq: op.seq,
            ) ??
            _chatId;
      } else {
        await push.pushUpdateChat(_chatId, opSeq: op.seq);
      }
    } catch (error) {
      await db.outboxDao.resetInFlightToPending();
      return error;
    }
    await db.outboxDao.markDone(op.seq);
    return null;
  }

  /// All there is of both turns is on the server, once, and nothing is left to
  /// send.
  Future<void> arrives({String second = 'Cone six.'}) async {
    while ((await db.outboxDao.pendingForChat(_chatId)).isNotEmpty) {
      check(await save()).isNull();
    }
    check(await toSend()).isEmpty();
    check((await db.chatsDao.getChat(_chatId))!.dirty).isFalse();
    final there = stored();
    check(there.keys).unorderedEquals(['q1', 'a1', 'q2', 'a2']);
    check(there['a1']['childrenIds'] as List).deepEquals(['q2']);
    check(there['a2']['content']).equals(second);
    final history =
        (server.getChatById(_chatId)!['chat'] as Map)['history'] as Map;
    check(history['currentId']).equals('a2');
  }

  Future<void> secondEnds([String text = 'Cone six.']) =>
      turnWrites([message('a2', parent: 'q2', text: text, done: true)]);

  Completer<void> hold() {
    client.asked = Completer<void>();
    return client.holdSaves = Completer<void>();
  }

  for (final whole in [false, true]) {
    test('a turn begins and ends while a save is out'
        '${whole ? ', of a server that takes a save as the whole chat' : ''}: '
        'it is still to send', () async {
      client
        ..takesWhole = whole
        ..keepsLeftOut = !whole
        ..mergesFields = !whole;
      await seed();
      final held = hold();
      final saving = save();
      await client.asked.future;

      await secondTurn();
      await secondEnds();
      held.complete();
      check(await saving).isNull();

      // The question went as it was. Its answer has a link that is new.
      check(await toSend()).unorderedEquals(['a1', 'q2', 'a2']);
      final chat = (await db.chatsDao.getChat(_chatId))!;
      check(chat.dirty).isTrue();
      check(chat.currentMessageId).equals('a2');
      check(stored().keys).unorderedEquals(['q1', 'a1']);
      await arrives();
    });
  }

  test('an answer that ends while the save of its question is out is still '
      'to send', () async {
    await seed(text: '', done: false);
    final held = hold();
    final saving = save();
    await client.asked.future;

    await turnWrites([
      message('a1', parent: 'q1', text: 'Celadon.', done: true),
    ]);
    held.complete();
    check(await saving).isNull();

    check(await toSend()).unorderedEquals(['a1']);
    check(await save()).isNull();
    check(stored()['a1']['content']).equals('Celadon.');
    check(await toSend()).isEmpty();
  });

  test(
    'a save does not write its own copy of an answer over a newer one',
    () async {
      // Cut off here, and longer on the server: the save takes the server's.
      await seed();
      check(await save()).isNull();
      server.seedChat(
        id: _chatId,
        blob: {
          'title': 'Kiln',
          'history': {
            'messages': {
              'q1': message(
                'q1',
                children: ['a1'],
                text: 'Which glaze?',
              ).payload,
              'a1': message(
                'a1',
                parent: 'q1',
                text: 'Celadon, over porcelain.',
                done: true,
              ).payload,
            },
            'currentId': 'a1',
          },
        },
        createdAt: 100,
        updatedAt: 6900,
      );
      await append([
        message(
          'a1',
          parent: 'q1',
          text: 'Cela',
          done: true,
          metadata: {kSettledHereMetadataKey: true},
        ),
      ]);
      final held = client.holdReads = Completer<void>();
      client.asked = Completer<void>();
      final saving = save();
      await client.asked.future;
      await turnWrites([
        message('a1', parent: 'q1', text: 'Tenmoku, written anew.', done: true),
      ]);
      client.holdReads = null;
      held.complete();
      check(await saving).isNull();

      final row = (await db.messagesDao.getMessage(_chatId, 'a1'))!;
      check(row.content).equals('Tenmoku, written anew.');
      check((jsonDecode(row.payload) as Map)['content'])
          .equals('Tenmoku, written anew.');
      check(await toSend()).unorderedEquals(['a1']);
    },
  );

  for (final (how, prepare) in <(String, void Function(_Client))>[
    ('fails', (client) => client.failWriteIds.add(_chatId)),
    (
      'has its answer lost, as when a phone sleeps',
      (client) => client.answerLost = TimeoutException('no answer'),
    ),
  ]) {
    test('a save $how while a turn has written: all of it arrives with the '
        'next', () async {
      await seed();
      final held = hold();
      prepare(client);
      final saving = save();
      await client.asked.future;
      await secondTurn();
      held.complete();
      check(await saving).isNotNull();
      check(await toSend()).unorderedEquals(['q1', 'a1', 'q2', 'a2']);

      client
        ..holdSaves = null
        ..failWriteIds.clear();
      await secondEnds();
      await arrives();
    });
  }

  test('a chat deleted on the server while a turn has written keeps the '
      'turn here', () async {
    await seed();
    final held = hold();
    final saving = save();
    await client.asked.future;
    await secondTurn();
    server.deleteChat(_chatId);
    held.complete();
    check(await saving).isA<Object>();
    check(await toSend()).unorderedEquals(['q1', 'a1', 'q2', 'a2']);
  });

  test('the end of one turn and the start of the next, and one from another '
      'window, all while a save is out', () async {
    await seed(text: '', done: false);
    final held = hold();
    final saving = save();
    await client.asked.future;
    await Future.wait([
      turnWrites([message('a1', parent: 'q1', text: 'Celadon.', done: true)]),
      secondTurn(),
      secondEnds(),
    ]);
    held.complete();
    check(await saving).isNull();
    check(await toSend()).unorderedEquals(['a1', 'q2', 'a2']);
    await arrives();
  });

  test('a read of the server asked for meanwhile waits, and takes nothing of '
      'the turn', () async {
    await seed();
    final held = hold();
    final saving = save();
    await client.asked.future;
    var read = false;
    final reading = pull.pullChat(_chatId).then((_) => read = true);
    await secondTurn();
    await pumpEventQueue();
    check(read).isFalse();
    held.complete();
    check(await saving).isNull();
    await reading;
    await secondEnds();
    await arrives();
  });

  test('the app is closed while a save is out: opened again, both turns '
      'arrive', () async {
    await seed();
    hold();
    unawaited(save());
    await client.asked.future;
    await secondTurn();
    await secondEnds();

    // Another run of the app: nothing of the save is known but its row in the
    // queue.
    await db.outboxDao.resetInFlightToPending();
    client.holdSaves = null;
    locks = ConversationLocks();
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: _Clock(),
      remapper: IdRemapper(db),
    );
    check(await toSend()).unorderedEquals(['q1', 'a1', 'q2', 'a2']);
    await arrives();
  });

  group('a new chat', () {
    test('a turn begins and ends while its creation is out: it is still to '
        'send', () async {
      await seedNew();
      final held = hold();
      final saving = save();
      await client.asked.future;
      await secondTurn();
      await secondEnds();
      held.complete();
      check(await saving).isNull();

      check(_chatId).not((it) => it.startsWith('local:'));
      check(await toSend()).unorderedEquals(['a1', 'q2', 'a2']);
      final chat = (await db.chatsDao.getChat(_chatId))!;
      check(chat.dirty).isTrue();
      check(chat.currentMessageId).equals('a2');
      check(stored().keys).unorderedEquals(['q1', 'a1']);
      await arrives();
      check(server.getChatList()).length.equals(1);
    });

    test('an answer that ends while the creation with its question is out is '
        'still to send', () async {
      await seedNew(text: '', done: false);
      final held = hold();
      final saving = save();
      await client.asked.future;
      await turnWrites([
        message('a1', parent: 'q1', text: 'Celadon.', done: true),
      ]);
      held.complete();
      check(await saving).isNull();
      check(await toSend()).unorderedEquals(['a1']);
      check(await save()).isNull();
      check(stored()['a1']['content']).equals('Celadon.');
      check(await toSend()).isEmpty();
    });

    for (final (how, prepare) in <(String, void Function(_Client))>[
      ('fails', (client) => client.failCreateChats = 1),
      (
        'has its answer lost',
        (client) => client.answerLost = TimeoutException('no answer'),
      ),
    ]) {
      test('its creation $how while a turn has written: all of it arrives, in '
          'one chat', () async {
        await seedNew();
        final held = hold();
        prepare(client);
        final saving = save();
        await client.asked.future;
        await secondTurn();
        held.complete();
        check(await saving).isNotNull();
        check(await toSend()).unorderedEquals(['q1', 'a1', 'q2', 'a2']);

        client.holdSaves = null;
        await secondEnds();
        await arrives();
        check(server.getChatList()).length.equals(1);
      });
    }

    test('the app is closed while its creation is out: opened again, both '
        'turns arrive, in one chat', () async {
      await seedNew();
      final held = hold();
      unawaited(save());
      await client.asked.future;
      await secondTurn();
      await secondEnds();

      // Another run of the app, with a store that has what this one had. The
      // server makes the chat, and nobody here hears of it.
      final again = AppDatabase(NativeDatabase.memory());
      addTearDown(again.close);
      for (final table in again.allTables) {
        for (final row
            in await db
                .customSelect('SELECT * FROM ${table.actualTableName}')
                .get()) {
          if (table is VirtualTableInfo) continue;
          await again.customInsert(
            'INSERT OR REPLACE INTO ${table.actualTableName} '
            '(${row.data.keys.join(', ')}) '
            'VALUES (${row.data.keys.map((_) => '?').join(', ')})',
            variables: [for (final value in row.data.values) Variable(value)],
          );
        }
      }
      held.complete();
      await pumpEventQueue();
      check(server.getChatList()).length.equals(1);
      db = again;
      _chatId = 'local:kiln';
      client.holdSaves = null;
      await db.outboxDao.resetInFlightToPending();
      push = PushSync(
        client: client,
        db: db,
        chatLocks: ConversationLocks(),
        folderLocks: FolderLocks(),
        clock: _Clock(),
        remapper: IdRemapper(db),
      );
      await arrives();
      check(server.getChatList()).length.equals(1);
    });
  });

  // The app ended after the server had made the chat and before that was noted.
  test('a chat deleted while its create is found to be done stays deleted, '
      'though the server has a newer copy', () async {
    await seedNew();
    final sent = createChatContentHash(
      chatRowsFromDb(
        (await db.chatsDao.getChat(_chatId))!,
        await db.messagesDao.getForChat(_chatId),
      ),
    );
    _chatId = (await push.pushCreateChat(_chatId, contentHash: sent))!;

    late final Future<void> deleted;
    // What is owed is read twice: whether a change waits, and whether a delete does.
    reads.onRead = () => reads.onRead = () => deleted = Zone.root.run(
      () => db.chatsDao.tombstoneKeepingRest(_chatId),
    );
    await push.pushCreateChat(_chatId, contentHash: sent);
    await deleted;

    server.seedChat(
      id: _chatId,
      blob: server.getChatById(_chatId)!['chat'] as Map<String, dynamic>,
      createdAt: 7000,
      updatedAt: 7001,
    );
    await pull.pullChat(_chatId);
    check((await db.chatsDao.getChat(_chatId))!.deleted).isTrue();
  });
}
