import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> seed(String id) async {
    for (final kind in OutboxKind.values) {
      await db
          .into(db.outboxOps)
          .insert(
            OutboxOpsCompanion.insert(kind: kind.name, chatId: Value(id)),
          );
    }
  }

  for (final local in [true, false]) {
    final id = local ? 'local:shared' : 'shared';
    test('removing folder $id preserves the chat and note queues', () async {
      await seed(id);
      if (local) {
        await db.foldersDao.dropLocalFolder(id);
      } else {
        await db.foldersDao.purgeReconciledFolder(id);
      }
      final remaining = await db.outboxDao.pendingForChat(id);
      check(remaining.map((op) => op.kind)).deepEquals([
        for (final kind in OutboxKind.values)
          if (!kind.isFolderKind) kind.name,
      ]);
    });
  }

  for (final operation in ['local', 'device', 'server', 'account']) {
    test(
      'removing a chat ($operation) preserves folder and note queues',
      () async {
        final id = operation == 'local' ? 'local:shared' : 'shared';
        await seed(id);
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: id,
                title: 'Fern',
                createdAt: 1,
                updatedAt: 2,
              ),
            );
        switch (operation) {
          case 'local':
            await db.chatsDao.dropLocalChat(id);
          case 'device':
            await db.chatsDao.deleteLocalOnlyChat(id);
          case 'server':
            await db.chatsDao.purgeReconciledChat(id);
          case 'account':
            await db.chatsDao.purgeServerWideChats('garden');
        }
        check(await db.chatsDao.getChat(id)).isNull();
        final remaining = await db.outboxDao.pendingForChat(id);
        check(remaining.map((op) => op.kind)).deepEquals([
          for (final kind in OutboxKind.values)
            if (kind.isNoteKind || kind.isFolderKind) kind.name,
        ]);
      },
    );
  }

  test('a delete passes the mark of a named chat on to the requests left', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    Future<void> ask(String answerId) => db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: 'c1',
      payload: RequestCompletionPayload(
        assistantMessageId: answerId,
        model: 'm',
      ).toJson(),
    );
    await ask('a1');
    await db.outboxDao.nameCompletions('c1');
    // Asked once the server had the name.
    await ask('a2');
    expect(await db.outboxDao.completionNamed('c1', 'a2'), isFalse);

    await db.outboxDao.requeueCompletionsWithout('c1', {'a1'});

    expect(await db.outboxDao.completionNamed('c1', 'a2'), isTrue);
  });
}
