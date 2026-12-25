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

  test('a name given as a request goes out loses no note that it was sent', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.chatsDao.upsertEnvelopeStub(
      id: 'c1',
      title: 'Birds',
      createdAt: 1,
      updatedAt: 1,
    );
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'a1',
            chatId: 'c1',
            role: 'assistant',
            content: '',
            createdAt: 1,
            orderIndex: 0,
            payload: '{}',
          ),
        );
    await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: 'c1',
      payload: const RequestCompletionPayload(
        assistantMessageId: 'a1',
        model: 'm',
      ).toJson(),
    );

    await Future.wait([
      db.outboxDao.nameCompletions('c1'),
      db.outboxDao.noteCompletionTry('c1', 'a1', listed: true),
    ]);

    expect(await db.outboxDao.completionNamed('c1', 'a1'), isTrue);
    expect(await db.outboxDao.completionTried('c1', 'a1'), isNotNull);
  });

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

  for (final answeredFrom in [true, false]) {
    test('a request made before a delete ${answeredFrom ? 'of what it is '
        'answered from goes behind it, and what follows it stays behind' : 'of '
        'something else is made again where it stands'}', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db.chatsDao.upsertEnvelopeStub(
        id: 'c1',
        title: 'Birds',
        createdAt: 1,
        updatedAt: 1,
      );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'a1',
              chatId: 'c1',
              role: 'assistant',
              content: '',
              createdAt: 1,
              orderIndex: 0,
              payload: '{}',
            ),
          );
      final outbox = db.outboxDao;
      Future<void> ask(String answerId) => outbox.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: RequestCompletionPayload(
          assistantMessageId: answerId,
          model: 'm',
        ).toJson(),
      );
      Future<bool> made() => outbox.noteCompletionTry('c1', 'a1', listed: true);
      await ask('a1');
      check(await outbox.claimNextRunnable(nowEpochSeconds: 1, busyChatIds: {})).isNotNull();
      check(await made()).isTrue();

      await outbox.enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: 'c1',
        payload: {
          kDeleteMessagesIdsKey: ['q0'],
        },
      );
      await outbox.requeueCompletionsWithout(
        'c1',
        {'q0'},
        parents: {'a1': 'q1', 'q1': answeredFrom ? 'q0' : null},
      );
      await ask('a2');
      await outbox.enqueue(kind: OutboxKind.updateChat, chatId: 'c1');

      check(await made()).equals(!answeredFrom);
      check([
        for (final op in await outbox.activeForChat('c1'))
          requestCompletionAnswerIds(op.payload).firstOrNull ?? op.kind,
      ]).deepEquals([
        if (!answeredFrom) 'a1',
        OutboxKind.deleteMessages.name,
        if (answeredFrom) 'a1',
        'a2',
        OutboxKind.updateChat.name,
      ]);
      check(await outbox.completionTried('c1', 'a1')).isNotNull();
    });
  }
}
