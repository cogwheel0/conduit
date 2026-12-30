import 'dart:convert';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Loses the first pin check after a folder move has landed.
class _PinCheckLostAfterMove extends FakeSyncApiClient {
  _PinCheckLostAfterMove(super.server);

  var _moved = false;

  @override
  Future<Map<String, dynamic>?> moveChatToFolder(
    String id,
    String? folderId,
  ) async {
    final response = await super.moveChatToFolder(id, folderId);
    _moved = true;
    return response;
  }

  @override
  Future<bool> getChatPinned(String id) async {
    if (_moved) {
      _moved = false;
      throw StateError('pin check lost');
    }
    return super.getChatPinned(id);
  }
}

void main() {
  late AppDatabase db;
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late ConversationLocks chatLocks;
  late IdRemapper remapper;
  late PushSync push;
  late int serverNow;
  setUp(() {
    serverNow = 7000;
    db = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer(nowEpochSeconds: () => serverNow);
    client = FakeSyncApiClient(server);
    chatLocks = ConversationLocks();
    remapper = IdRemapper(db);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: chatLocks,
      folderLocks: FolderLocks(),
      clock: const SystemSyncClock(),
      remapper: remapper,
    );
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  Future<void> seedServerChat(
    String id, [
    Map<String, dynamic> extra = const {},
  ]) => db.chatsDao.upsertServerChat(
    rows: ChatBlobMapper.blobToRows(
      chatId: id,
      title: 'Title $id',
      createdAt: 1,
      updatedAt: 1,
      blob: {
        'title': 'Title $id',
        ...extra,
        'history': {
          'currentId': 'a',
          'messages': {
            'a': {
              'id': 'a',
              'role': 'assistant',
              'content': 'Starlight',
              'done': true,
            },
          },
        },
      },
    ),
  );

  Future<int> enqueue({
    required OutboxKind kind,
    required String chatId,
    required Map<String, dynamic> payload,
  }) => db.transaction(
    () => db.outboxDao.enqueue(kind: kind, chatId: chatId, payload: payload),
  );

  Future<void> pushQueued(String id) async {
    final adapter = ChatAdapter(
      push: push,
      pull: PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      ),
    );
    final op = (await db.outboxDao.claimNextRunnable(
      nowEpochSeconds: serverNow,
      busyChatIds: {},
    ))!;
    expect(op.chatId, id);
    await adapter.pushOp(op);
    await db.outboxDao.markDone(op.seq);
    expect(await db.outboxDao.pendingForChat(id), isEmpty);
  }

  test('a message push claimed before a rename leaves the rename pending through a pull', () async {
    const id = 'dusk';
    await seedServerChat(id);
    server.seedChat(
      id: id,
      blob: {'title': 'Bean rows'},
      createdAt: 100,
      updatedAt: 300,
    );
    final pull = PullSync(
      client: client,
      db: db,
      locks: chatLocks,
      remapper: remapper,
    );
    await enqueue(kind: OutboxKind.updateChat, chatId: id, payload: {});
    final first = (await db.outboxDao.claimNextRunnable(
      nowEpochSeconds: serverNow,
      busyChatIds: {},
    ))!;
    await db.chatsDao.updateEnvelopeWithOutbox(
      id,
      title: const Value('Twilight'),
      enqueue: true,
    );
    await ChatAdapter(push: push, pull: pull).pushOp(first);
    await db.outboxDao.markDone(first.seq);
    expect(server.getChatById(id)!['title'], 'Bean rows');
    serverNow++;
    server.updateChat(id, {'title': 'Night'});
    await pull.pullChat(id);
    expect((await db.chatsDao.getChat(id))!.title, 'Twilight');
    await pushQueued(id);
    expect(server.getChatById(id)!['title'], 'Twilight');
  });

  for (final legacy in [false, true]) {
    test('message push after remote edits, legacy=$legacy', () async {
      const id = 'star-chart';
      await seedServerChat(id, {
        'params': {'seed': 1},
        'models': ['blue'],
      });
      server.seedChat(
        id: id,
        blob: {
          'title': 'Orbit',
          'params': {'seed': 2},
          'models': ['silver'],
        },
        createdAt: 100,
        updatedAt: 300,
        pinned: true,
        archived: true,
        folderId: 'sky',
      );
      await db.transaction(
        () => db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: id),
      );
      if (legacy) {
        await db
            .update(db.outboxOps)
            .write(const OutboxOpsCompanion(payload: Value('{}')));
      }
      await pushQueued(id);
      final raw = server.getChatById(id)!;
      final blob = raw['chat'] as Map;
      expect(
        [raw['pinned'], raw['archived'], raw['folder_id'], raw['title']],
        legacy
            ? [false, false, null, 'Title $id']
            : [true, true, 'sky', 'Orbit'],
      );
      expect(blob['params'], {'seed': legacy ? 1 : 2});
      expect(blob['models'], [legacy ? 'blue' : 'silver']);
      expect((blob['history'] as Map)['messages'], isNotEmpty);
    });
  }

  test('a chat created in a local folder drains after both remaps', () async {
    const localId = 'local:orbit';
    final rows = ChatBlobMapper.blobToRows(
      chatId: localId,
      title: 'Sundial',
      folderId: 'local:atlas',
      createdAt: 1,
      updatedAt: 1,
      blob: {
        'title': 'Sundial',
        'history': {'messages': {}},
      },
    );
    await db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: createChatContentHash(rows),
    );
    server.seedFolder('atlas');
    await remapper.remapFolder(
      localId: 'local:atlas',
      serverId: 'atlas',
      serverUpdatedAt: 2,
    );
    final ops = await db.outboxDao.pendingForChat(localId);
    expect(ops.map((op) => op.kind), ['createChat', 'updateChat']);
    expect(jsonDecode(ops.last.payload), {'v': 2, 'folderEdit': true});
    final id = (await push.pushCreateChat(localId))!;
    await db.outboxDao.markDone(ops.first.seq);
    server.togglePin(id);
    await pushQueued(id);
    final remote = server.getChatById(id)!;
    expect([remote['folder_id'], remote['pinned']], ['atlas', true]);
    expect((await db.chatsDao.getChat(id))!.dirty, isFalse);
  });

  test(
    'queued move keeps the pin the server cleared and sends the edited title',
    () async {
      const id = 'moon';
      await seedServerChat(id);
      server.seedFolder('atlas');
      server.seedChat(
        id: id,
        blob: {'title': 'Bean rows'},
        createdAt: 100,
        updatedAt: 300,
        pinned: true,
      );
      await db.chatsDao.updateEnvelopeWithOutbox(
        id,
        folderId: const Value('atlas'),
        title: const Value('Lunar atlas'),
        enqueue: true,
      );
      await pushQueued(id);
      final raw = server.getChatById(id)!;
      expect(
        [raw['pinned'], raw['folder_id'], raw['title']],
        [true, 'atlas', 'Lunar atlas'],
      );
    },
  );

  test('a move whose pin check fails puts the pin back on retry', () async {
    const id = 'tide';
    await seedServerChat(id);
    server.seedFolder('atlas');
    server.seedChat(
      id: id,
      blob: {'title': 'Title $id'},
      createdAt: 100,
      updatedAt: 300,
      pinned: true,
    );
    await db.chatsDao.updateEnvelopeWithOutbox(
      id,
      folderId: const Value('atlas'),
      enqueue: true,
    );
    push = PushSync(
      client: _PinCheckLostAfterMove(server),
      db: db,
      chatLocks: chatLocks,
      folderLocks: FolderLocks(),
      clock: const SystemSyncClock(),
      remapper: remapper,
    );
    final op = (await db.outboxDao.claimNextRunnable(
      nowEpochSeconds: serverNow,
      busyChatIds: {},
    ))!;
    await expectLater(
      ChatAdapter(
        push: push,
        pull: PullSync(client: client, db: db, locks: chatLocks),
      ).pushOp(op),
      throwsStateError,
    );
    await db.outboxDao.markFailedRetryable(
      op.seq,
      error: 'pin check lost',
      nextAttemptAt: serverNow,
    );
    expect(server.getChatById(id)!['pinned'], isFalse);
    await pushQueued(id);
    final raw = server.getChatById(id)!;
    expect([raw['folder_id'], raw['pinned']], ['atlas', true]);
  });

  for (final legacy in [false, true]) {
    test('coalescing unions edits and keeps legacy=$legacy', () async {
      Future<int> queue(Map<String, dynamic> edits) => enqueue(
        kind: OutboxKind.updateChat,
        chatId: 'saturn',
        payload: edits,
      );
      final seq = await queue({});
      Future<Map> payload() async =>
          jsonDecode((await db.select(db.outboxOps).getSingle()).payload)
              as Map;
      expect(await payload(), {'v': 2});
      if (legacy) {
        await db
            .update(db.outboxOps)
            .write(
              const OutboxOpsCompanion(payload: Value('{"paramsEdit":true}')),
            );
      }
      for (final key in kUpdateChatEditFlagKeys) {
        if (legacy && key == 'paramsEdit') continue;
        expect(await queue({key: true}), seq);
      }
      await queue({});
      expect(await payload(), {
        if (!legacy) 'v': 2,
        for (final key in kUpdateChatEditFlagKeys) key: true,
      });
    });
  }

  for (final confirmed in [false, true]) {
    test('a turn sent after a model pick, confirmed=$confirmed', () async {
      const id = 'reef';
      await seedServerChat(id, {
        'models': ['blue'],
      });
      server.seedChat(
        id: id,
        blob: {
          'title': 'Title $id',
          'models': ['blue'],
        },
        createdAt: 1,
        updatedAt: 1,
      );
      await db.chatsDao.setChatModels(id, const [
        'coral',
      ], confirmed: confirmed);
      if (confirmed) {
        server.updateChat(id, {
          'models': ['coral'],
        });
      }
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: id,
        messages: const [],
        enqueueCompletion: false,
      );
      final op = (await db.outboxDao.pendingForChat(id)).single;
      expect(jsonDecode(op.payload), {
        'v': 2,
        if (!confirmed) 'modelsEdit': true,
      });
      // The app quit before the pick's own save landed.
      db.chatsDao.releaseUnconfirmedModelList(id);
      await pushQueued(id);
      final blob = server.getChatById(id)!['chat'] as Map;
      expect(blob['models'], ['coral']);
    });
  }

  for (final read in [true, false]) {
    test('a merge into a chat with a change waiting, ${read ? '' : 'not '}read '
        'before, keeps its messages of one second in order', () async {
      // No order by id or by parent gives this one.
      const chain = ['m', 'z', 'a', 'k'];
      ChatRows rows(int updatedAt) => ChatBlobMapper.blobToRows(
        chatId: 'c',
        title: 'Herons',
        createdAt: 1,
        updatedAt: updatedAt,
        blob: {
          'title': 'Herons',
          'history': {
            'currentId': chain.last,
            'messages': {
              for (final (i, id) in chain.indexed)
                id: {
                  'id': id,
                  'parentId': i == 0 ? null : chain[i - 1],
                  'childrenIds': chain.skip(i + 1).take(1).toList(),
                  'role': i.isEven ? 'user' : 'assistant',
                  'content': 'Message $i',
                  'timestamp': 1,
                },
            },
          },
        },
      );
      await db.chatsDao.upsertServerChat(rows: rows(1));
      await db.chatsDao.updateEnvelopeWithOutbox(
        'c',
        title: const Value('Waders'),
        enqueue: true,
      );
      if (!read) {
        await db.customStatement('UPDATE chats SET server_updated_at = NULL');
      }

      await db.chatsDao.mergeServerChat(server: rows(2));

      final stored = await db.messagesDao.getForChat('c');
      expect([for (final row in stored) row.id], chain);
      expect((await db.chatsDao.getChat('c'))!.title, 'Waders');
    });
  }

  test('only actual changes mark the envelope fields', () async {
    await seedServerChat('c1');
    await db.chatsDao.updateEnvelopeWithOutbox(
      'c1',
      pinned: const Value(false),
      archived: const Value(true),
      folderId: const Value('atlas'),
      enqueue: true,
    );
    final op = (await db.outboxDao.pendingForChat('c1')).single;
    expect(jsonDecode(op.payload), {
      'v': 2,
      'archiveEdit': true,
      'folderEdit': true,
    });
  });

  test(
    'pending models and folder survive a pull while remote fields advance',
    () async {
      await seedServerChat('c1');
      await db.chatsDao.updateEnvelopeWithOutbox(
        'c1',
        folderId: const Value('atlas'),
        enqueue: true,
      );
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: 'c1',
        messages: const [],
        chatModels: const ['coral'],
        enqueueCompletion: false,
      );
      db.chatsDao.releaseUnconfirmedModelList('c1');
      await db.chatsDao.mergeServerChat(
        server: ChatBlobMapper.blobToRows(
          chatId: 'c1',
          title: 'Moon',
          pinned: true,
          archived: true,
          createdAt: 1,
          updatedAt: 7,
          blob: {
            'title': 'Moon',
            'models': ['other'],
            'params': {'seed': 8},
          },
        ),
      );
      final chat = (await db.chatsDao.getChat('c1'))!;
      expect(
        [chat.title, chat.pinned, chat.archived, chat.folderId],
        // The move that waits takes it out of the archive there.
        ['Moon', true, false, 'atlas'],
      );
      expect(await db.chatsDao.storedChatModels('c1'), ['coral']);
      final op = (await db.outboxDao.pendingForChat('c1')).single;
      expect(jsonDecode(op.payload), {
        'v': 2,
        'folderEdit': true,
        'modelsEdit': true,
      });
      server.seedFolder('atlas');
      server.seedChat(
        id: 'c1',
        createdAt: 1,
        updatedAt: 8,
        archived: true,
        blob: {
          'title': 'Eclipse',
          'params': {'seed': 9},
          'models': ['other'],
        },
      );
      await pushQueued('c1');
      final remote = server.getChatById('c1')!;
      final blob = remote['chat'] as Map;
      expect(remote['folder_id'], 'atlas');
      expect(remote['archived'], isFalse);
      expect(blob['models'], ['coral']);
      expect(blob['params'], {'seed': 9});
      expect(blob['title'], 'Eclipse');
    },
  );
}
