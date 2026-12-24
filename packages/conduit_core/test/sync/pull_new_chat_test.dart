import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_sent_creates.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// A chat made here whose creation the server has carried out, and whose reply
/// has not arrived: a pull must know the server's chat as this one.
void main() {
  late AppDatabase db;
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  final locks = ConversationLocks();

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
  });
  tearDown(() => db.close());

  // Open WebUI adds to what it was sent: since 0.12.4 who wrote a message.
  for (final (what, change, wasSent, isTheSame)
      in <(String, void Function(Map<String, dynamic> chat), bool, bool)>[
        (
          'what the server adds to it, at any depth',
          (chat) {
            chat['later'] = 'a field of the chat';
            (chat['history'] as Map)['later'] = 'a field of the history';
            for (final message
                in ((chat['history'] as Map)['messages'] as Map).values) {
              message
                ..['user_id'] = 'user-1'
                ..['user'] = {'id': 'user-1', 'name': 'Ada'};
              (message['info'] as Map)['later'] = 1;
            }
          },
          true,
          true,
        ),
        (
          'a clone of it',
          (chat) => chat
            ..['originalChatId'] = 'srv-original'
            ..['branchPointMessageId'] = 'heal-m2',
          true,
          false,
        ),
        (
          'another message in it',
          (chat) => ((chat['history'] as Map)['messages'] as Map)['more'] = {
            'id': 'more',
            'role': 'user',
            'content': 'And egrets?',
          },
          true,
          true,
        ),
        (
          'other words in it',
          (chat) =>
              (((chat['history'] as Map)['messages'] as Map).values.first
                      as Map)['content'] =
                  'Other words',
          true,
          true,
        ),
        // Exported and imported: the ids stay, and nothing marks it.
        (
          'other words in it, before this one was sent',
          (chat) =>
              (((chat['history'] as Map)['messages'] as Map).values.first
                      as Map)['content'] =
                  'Other words',
          false,
          false,
        ),
      ]) {
    test('a new chat here and the server\'s, with $what, are '
        '${isTheSame ? 'one' : 'two'}', () async {
      final remapper = IdRemapper(db);
      addTearDown(remapper.dispose);
      const localId = 'local:heal-me';
      final blob = {
        'title': 'Title heal',
        'models': ['model-1'],
        'history': {
          'messages': {
            for (final (id, parent, role) in [
              ('heal-m1', null, 'user'),
              ('heal-m2', 'heal-m1', 'assistant'),
            ])
              id: {
                'id': id,
                'parentId': parent,
                'childrenIds': [if (parent == null) 'heal-m2'],
                'role': role,
                'content': 'Text of $id',
                'timestamp': 100,
                'info': {'sent': 1},
              },
          },
          'currentId': 'heal-m2',
        },
      };
      final rows = ChatBlobMapper.blobToRows(
        chatId: localId,
        blob: blob,
        title: 'Title heal',
        createdAt: 100,
        updatedAt: 200,
      );
      await db.chatsDao.insertLocalChatWithCreateOp(
        chat: rows.chat,
        messages: rows.messages,
        blobRows: rows,
        contentHash: createChatContentHash(rows),
      );
      if (wasSent) {
        final create = (await db.outboxDao.pendingForChat(localId)).single;
        await db.outboxDao.noteCreationSent(create.seq, (
          title: null,
          messages: {
            for (final message in rows.messages)
              message.id: sentMessageHash(message.payload),
          },
          after: 0,
        ));
      }
      final made = jsonDecode(jsonEncode(blob)) as Map<String, dynamic>;
      change(made);
      server.seedChat(
        id: 'srv-made',
        blob: {...made, 'id': ''},
        createdAt: 100,
        updatedAt: 300,
      );

      await PullSync(
        client: client,
        db: db,
        locks: locks,
        remapper: remapper,
      ).run();

      final here = [for (final c in await db.select(db.chats).get()) c.id];
      check(here).unorderedEquals([if (!isTheSame) localId, 'srv-made']);
      check(await db.outboxDao.pendingForChat(localId)).length
          .equals(isTheSame ? 0 : 1);
      check({
        for (final row in await db.messagesDao.getForChat('srv-made'))
          row.id: row.content,
      }).deepEquals({
        for (final message
            in ((made['history'] as Map)['messages'] as Map).values)
          message['id']: message['content'],
      });
    });
  }

  test('a creation whose chat is gone here ends with the chat the server made '
      'of it, and joins nothing', () async {
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    const localId = 'local:gone';
    final blob = {
      'title': 'Herons',
      'history': {
        'messages': {
          'q1': {'id': 'q1', 'role': 'user', 'content': 'Any herons?'},
        },
        'currentId': 'q1',
      },
    };
    final rows = ChatBlobMapper.blobToRows(
      chatId: localId,
      blob: blob,
      title: 'Herons',
      createdAt: 100,
      updatedAt: 200,
    );
    await db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: createChatContentHash(rows),
    );
    final create = (await db.outboxDao.pendingForChat(localId)).single;
    await db.outboxDao.noteCreationSent(create.seq, (
      title: null,
      messages: {'q1': sentMessageHash(rows.messages.single.payload)},
      after: 0,
    ));
    await (db.delete(db.chats)..where((t) => t.id.equals(localId))).go();
    final made = server.createChat(blob)['id'] as String;

    await PullSync(
      client: client,
      db: db,
      locks: locks,
      remapper: remapper,
    ).run();

    check((await db.select(db.chats).get()).single.id).equals(made);
    check(await db.syncMetaDao.getChatRemapTarget(localId)).isNull();
    check(await db.outboxDao.pendingForChat(localId)).isEmpty();
  });

  test(
    'a create that waited through an update of the app is still known',
    () async {
      // The hash an earlier version stored with this chat's create.
      final rows = ChatBlobMapper.blobToRows(
        chatId: 'local:waiting',
        blob: const {
          'title': 'Herons',
          'models': ['model-1'],
          'history': {
            'messages': {
              'q1': {'id': 'q1', 'role': 'user', 'content': 'Any herons?'},
            },
            'currentId': 'q1',
          },
        },
        title: 'Herons',
        createdAt: 100,
        updatedAt: 200,
      );
      check(createChatContentHash(rows)).equals(
        '38e91286c6a0327978aa7615cdd3f9292c1bce1bc67f6b5099fb0552b0b173f6',
      );
    },
  );
}
