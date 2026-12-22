import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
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

  for (final (name, end, kept) in <(String, Map<String, Object?>, bool)>[
    ('has landed', {'done': true, 'content': 'Grey ones.'}, true),
    (
      'was refused before it went',
      {
        'done': true,
        'isStreaming': false,
        'error': {'content': 'No such model'},
        'metadata': {'completionRefused': true},
      },
      false,
    ),
  ]) {
    test('Cancel on a failed one whose answer $name '
        '${kept ? 'keeps' : 'removes'} the answer', () async {
      await db.outboxDao.markParked(unsent, error: 'timeout');
      final row = (await db.messagesDao.getMessage('c1', 'a2'))!;
      await db
          .update(db.messages)
          .replace(
            row.copyWith(
              content: '${end['content'] ?? ''}',
              payload: jsonEncode({
                ...jsonDecode(row.payload) as Map<String, dynamic>,
                ...end,
              }),
            ),
          );

      check(
        await db.chatsDao.cancelQueuedCompletion(
          'c1',
          assistantMessageId: 'a2',
        ),
      ).equals(1);
      check(await db.outboxDao.opBySeq(unsent)).isNull();
      check((await rows()).contains('a2')).equals(kept);
    });
  }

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
