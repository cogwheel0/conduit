import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

/// Cancel on a queued answer with a message sent behind it.
void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> seedServerChat(String id) async {
    final rows = ChatBlobMapper.blobToRows(
      chatId: id,
      title: 'Title $id',
      createdAt: 1,
      updatedAt: 1,
      blob: <String, dynamic>{
        'title': 'Title $id',
        'history': <String, dynamic>{
          'currentId': 'm1',
          'messages': <String, dynamic>{
            'm1': <String, dynamic>{
              'id': 'm1',
              'parentId': null,
              'childrenIds': <String>[],
              'role': 'user',
              'content': 'Which seeds go in first?',
              'timestamp': 1,
            },
          },
        },
      },
    );
    await db.chatsDao.upsertServerChat(rows: rows);
  }

  /// A question [question] under [parentId] and its answer [answer], sent:
  /// the answer's request waits in the outbox.
  Future<void> send(String question, String answer, String parentId) =>
      db.chatsDao.appendMessagesWithUpdateOp(
        chatId: 'c1',
        currentMessageId: answer,
        updatedAt: 500,
        messages: <MessageRowData>[
          MessageRowData(
            id: question,
            chatId: 'c1',
            parentId: parentId,
            role: 'user',
            content: 'And the beans?',
            createdAt: 400,
            orderIndex: 0,
            payload: <String, dynamic>{
              'id': question,
              'parentId': parentId,
              'childrenIds': <String>[answer],
              'role': 'user',
              'content': 'And the beans?',
            },
          ),
          MessageRowData(
            id: answer,
            chatId: 'c1',
            parentId: question,
            role: 'assistant',
            content: '',
            createdAt: 401,
            orderIndex: 0,
            payload: <String, dynamic>{
              'id': answer,
              'parentId': question,
              'childrenIds': <String>[],
              'role': 'assistant',
              'content': '',
              'isStreaming': true,
            },
          ),
        ],
        enqueueCompletion: true,
        completion: RequestCompletionPayload(
          assistantMessageId: answer,
          model: 'gpt',
        ),
      );

  // The follow-up asks after the cancelled answer's question: the answer
  // stays as an empty one, stopped as Stop leaves it, so the follow-up keeps
  // what it follows and its request still goes.
  for (final (name, take) in <(String, Future<int> Function())>[
    (
      'Cancel',
      () => db.chatsDao.cancelQueuedCompletion('c1', assistantMessageId: 'a2'),
    ),
    ('Stop', () => db.chatsDao.cancelPendingCompletion('c1', only: {'a2'})),
  ]) {
    test('$name on an answer with a message sent behind it leaves the answer '
        'empty and stopped', () async {
      await seedServerChat('c1');
      await send('u2', 'a2', 'm1');
      await send('u3', 'a3', 'a2');

      check(await take()).equals(1);
      final kept = await db.messagesDao.getMessage('c1', 'a2');
      check(kept).isNotNull().has((row) => row.dirty, 'an edit').isTrue();
      final payload = jsonDecode(kept!.payload) as Map<String, dynamic>;
      check(payload['isStreaming']).equals(false);
      check(payload['done']).equals(true);
      check((await db.messagesDao.getMessage('c1', 'u3'))!.parentId)
          .equals('a2');
      final waiting = await db.outboxDao
          .watchChatQueuesWithCompletions(chatId: 'c1')
          .first;
      check(
        waiting
            .where((op) => op.kind == OutboxKind.requestCompletion.name)
            .map((op) => (jsonDecode(op.payload) as Map)['assistantMessageId']),
      ).deepEquals(['a3']);
      // The server has the empty answer as running: it is told that it ended.
      check(waiting.map((op) => op.kind)).contains(OutboxKind.updateChat.name);
    });

    test('$name keeps an answer the server finished unheard, with a message '
        'sent behind it', () async {
      await seedServerChat('c1');
      await send('u2', 'a2', 'm1');
      await db.outboxDao.noteCompletionTry('c1', 'a2', listed: true);
      final server = FakeOpenWebUiServer()
        ..seedChat(
          id: 'c1',
          blob: ChatBlobMapper.rowsToBlob(
            chatRowsFromDb(
              (await db.chatsDao.getChat('c1'))!,
              await db.messagesDao.getForChat('c1'),
            ),
          ),
          createdAt: 1,
          updatedAt: 1,
        );
      final history = (server.getChatById('c1')!['chat'] as Map)['history'];
      final answered = jsonDecode(jsonEncode(history)) as Map<String, dynamic>;
      ((answered['messages'] as Map)['a2'] as Map<String, dynamic>)
        ..['content'] = 'Before the peas.'
        ..['done'] = true;
      server.saveFromTask('c1', {'history': answered});
      await send('u3', 'a3', 'a2');
      await take();

      await PushSync(
        client: FakeSyncApiClient(server),
        db: db,
        chatLocks: ConversationLocks(),
        folderLocks: FolderLocks(),
        clock: _Clock(),
        remapper: IdRemapper(db),
      ).pushUpdateChat('c1');

      final chat = server.getChatById('c1')!['chat'] as Map;
      final messages = (chat['history'] as Map)['messages'] as Map;
      check((messages['a2'] as Map)['content']).equals('Before the peas.');
      check(messages).containsKey('u3');
    });
  }

  for (final (name, take) in <(String, Future<int> Function())>[
    (
      'Cancel',
      () => db.chatsDao.cancelQueuedCompletion(
        'c1',
        assistantMessageId: 'a2',
        followed: {'a2'},
      ),
    ),
    (
      'Stop',
      () => db.chatsDao.cancelPendingCompletion(
        'c1',
        only: {'a2'},
        followed: {'a2'},
      ),
    ),
  ]) {
    test('$name as a message is being sent behind the answer leaves that '
        'message its place', () async {
      await seedServerChat('c1');
      await send('u2', 'a2', 'm1');
      check(await take()).equals(1);
      await send('u3', 'a3', 'a2');

      final kept = await db.messagesDao.getMessage('c1', 'a2');
      check(kept).isNotNull();
      check((jsonDecode(kept!.payload) as Map)['isStreaming']).equals(false);
    });
  }

  test('Cancel on the last answer still removes it', () async {
    await seedServerChat('c1');
    await send('u2', 'a2', 'm1');

    check(
      await db.chatsDao.cancelQueuedCompletion('c1', assistantMessageId: 'a2'),
    ).equals(1);
    check(await db.messagesDao.getMessage('c1', 'a2')).isNull();
  });
}
