import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

// A request the server has accepted waits in the outbox, pending, for its
// answer. It is not one still to be sent.
void main() {
  late AppDatabase db;
  late int accepted;
  late int unsent;

  Future<int> request(String answerId, {bool submitted = false}) =>
      db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: RequestCompletionPayload(
          assistantMessageId: answerId,
          model: 'gpt',
          submitted: submitted,
        ).toJson(),
      );

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'c1',
            title: 'Herons',
            createdAt: 1,
            updatedAt: 1,
            bodySynced: const Value(true),
            currentMessageId: const Value('a2'),
          ),
        );
    for (final (index, (id, parent, role)) in const [
      ('u1', null, 'user'),
      ('a1', 'u1', 'assistant'),
      ('u2', 'a1', 'user'),
      ('a2', 'u2', 'assistant'),
    ].indexed) {
      final content = role == 'user' ? 'Question $id' : '';
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: id,
              chatId: 'c1',
              parentId: Value(parent),
              role: role,
              content: content,
              createdAt: 1,
              orderIndex: index,
              payload: jsonEncode({
                'id': id,
                'parentId': parent,
                'childrenIds': <String>[],
                'role': role,
                'content': content,
                'timestamp': 1,
              }),
            ),
          );
    }
    accepted = await request('a1', submitted: true);
    unsent = await request('a2');
  });

  tearDown(() => db.close());

  Future<bool?> stopped(int seq) async {
    final op = await db.outboxDao.opBySeq(seq);
    if (op == null) return null;
    return (jsonDecode(op.payload) as Map)['stopped'] == true;
  }

  Future<Set<String>> rows() async => {
    for (final row in await db.messagesDao.getForChat('c1')) row.id,
  };

  test(
    'Stop keeps it, marked stopped, and removes only the one not sent',
    () async {
      check(await db.chatsDao.cancelPendingCompletion('c1')).equals(1);

      check(await stopped(accepted)).equals(true);
      check(await stopped(unsent)).isNull();
      check(await rows()).deepEquals({'u1', 'a1', 'u2'});
    },
  );

  test(
    'Cancel on its answer takes nothing back; on one not sent it does',
    () async {
      check(
        await db.chatsDao.cancelQueuedCompletion(
          'c1',
          assistantMessageId: 'a1',
        ),
      ).equals(0);
      check(await stopped(accepted)).equals(false);
      check(await rows()).contains('a1');

      check(
        await db.chatsDao.cancelQueuedCompletion(
          'c1',
          assistantMessageId: 'a2',
        ),
      ).equals(1);
      check(await stopped(unsent)).isNull();
    },
  );

  test(
    'its chat counts as running a response, and one not sent does not',
    () async {
      check((await db.chatsDao.serverWideScope('user-ada')).runningResponses)
          .equals(1);

      await (db.delete(
        db.outboxOps,
      )..where((t) => t.seq.equals(accepted))).go();
      final scope = await db.chatsDao.serverWideScope('user-ada');
      check(scope.runningResponses).equals(0);
      check(scope.queuedResponses).equals(1);
    },
  );

  test('one that was stopped no longer counts as running', () async {
    await db.chatsDao.cancelPendingCompletion('c1');
    check(await stopped(accepted)).equals(true);
    final scope = await db.chatsDao.serverWideScope('user-ada');
    check(scope.runningResponses).equals(0);
    check(scope.queuedResponses).equals(1);
  });

  test('a server copy that lists its answer, with no history, shows the '
      "server's", () async {
    await db.chatsDao.mergeServerChat(
      refreshWhenClean: true,
      server: ChatBlobMapper.blobToRows(
        chatId: 'c1',
        title: 'Herons',
        createdAt: 1,
        updatedAt: 2,
        blob: const {
          'title': 'Herons',
          'messages': [
            {'id': 'u1', 'role': 'user', 'content': 'Question u1'},
            {'id': 'a1', 'role': 'assistant', 'content': 'Grey.', 'done': true},
          ],
        },
      ),
    );

    final shown = assembleConversation(
      (await db.chatsDao.getChat('c1'))!,
      await db.messagesDao.getForChat('c1'),
    );
    check(shown.messages.map((m) => m.content))
        .deepEquals(['Question u1', 'Grey.']);
  });

  test('a server copy with no history leaves it and its turn in place, as one '
      'being sent', () async {
    await db.chatsDao.mergeServerChat(
      refreshWhenClean: true,
      server: ChatBlobMapper.blobToRows(
        chatId: 'c1',
        title: 'Herons',
        createdAt: 1,
        updatedAt: 2,
        blob: const {'title': 'Herons'},
      ),
    );

    check(await stopped(accepted)).equals(false);
    check(await rows()).deepEquals({'u1', 'a1'});
    check(await stopped(unsent)).isNull();
  });
}
