import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_kept_deletes.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// What waits in a chat that is deleted here stays until its server has said
/// yes: a refusal brings the chat back whole.
void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late IdRemapper remapper;
  late PullSync pull;
  late OutboxDrainer drainer;
  late _Answers answers;
  late List<(ChatRefusal, String)> told;
  late Object session;

  setUp(() async {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000)
      ..seedChat(
        id: 'heron',
        blob: {
          'title': 'About the heron',
          'history': {
            'messages': {
              'q': {
                'id': 'q',
                'parentId': null,
                'childrenIds': <String>[],
                'role': 'user',
                'content': 'Where does it nest?',
                'timestamp': 1,
              },
            },
            'currentId': 'q',
          },
        },
        createdAt: 1,
        updatedAt: 2,
      );
    client = _Client(server);
    db = AppDatabase(NativeDatabase.memory());
    remapper = IdRemapper(db);
    answers = _Answers();
    told = [];
    session = Object();
    final locks = ConversationLocks();
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    drainer = OutboxDrainer(
      db: db,
      clock: _Clock(),
      backoff: Backoff(jitter: () => 0.5),
      isOnline: () => true,
      completion: answers,
      adapters: [
        ChatAdapter(
          pull: pull,
          push: PushSync(
            client: client,
            db: db,
            chatLocks: locks,
            folderLocks: FolderLocks(),
            clock: _Clock(),
            remapper: remapper,
          ),
          refused: RefusedChatChanges(
            db: db,
            locks: locks,
            pull: pull,
            session: () => session,
            tell: (refusal, title) => told.add((refusal, title)),
          ),
        ),
      ],
    );
    await pull.run();

    // Words not sent yet, their answer asked for, and a draft.
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: 'new',
            chatId: 'heron',
            role: 'user',
            content: 'And in spring?',
            payload: '{"childrenIds":[]}',
            createdAt: 3,
            orderIndex: 1,
            dirty: const Value(true),
          ),
        );
    await db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: 'heron');
    await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: 'heron',
      payload: {'assistantMessageId': 'a', 'model': 'm', 'toolIds': []},
    );
    await db.composerDraftsDao.saveDraft(
      scope: 'chat',
      chatId: 'heron',
      content: 'Half a thought',
      updatedAt: 4,
    );
    await db.chatsDao.tombstoneKeepingRest('heron');
    // The message box writes its last words as the chat closes.
    await db.composerDraftsDao.saveDraft(
      scope: 'chat',
      chatId: 'heron',
      content: 'Half a thought more',
      updatedAt: 5,
    );
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  Future<List<String>> queued() async => [
    for (final op in await db.select(db.outboxOps).get())
      '${op.kind} ${op.status}',
  ];
  Future<int> messages() async =>
      (await db.messagesDao.getForChat('heron')).length;
  Future<List<String>> drafts() async => [
    for (final draft in await db.select(db.composerDrafts).get()) draft.content,
  ];

  test('while it is out, nothing else of the chat is sent or lost', () async {
    client.failWriteIds.add('heron');
    await drainer.drain();

    check(client.deleteChatCalls).equals(1);
    check(client.updateChatCalls).equals(0);
    check(answers.asked).isEmpty();
    check(await queued()).length.equals(3);
    check(await messages()).equals(2);
    check(await drafts()).deepEquals(['Half a thought more']);
    // Hidden meanwhile, also from a pull that still finds it.
    await pull.run();
    check((await db.chatsDao.getChat('heron'))!.deleted).isTrue();
  });

  test('taken, the chat goes with all that waited in it', () async {
    await drainer.drain();

    check(server.getChatById('heron')).isNull();
    check(await db.chatsDao.getChat('heron')).isNull();
    check(client.updateChatCalls).equals(0);
    check(answers.asked).isEmpty();
    check(await queued()).isEmpty();
    check(await messages()).equals(0);
    check(await drafts()).isEmpty();
    check(told).isEmpty();
  });

  test(
    'refused, the chat is back with all of it, which is sent then',
    () async {
      client.terminalWriteIds.add('heron');
      client.onDeleteRefused = client.terminalWriteIds.clear;
      await drainer.drain();

      check(told).deepEquals([(ChatRefusal.changed, 'About the heron')]);
      check((await db.chatsDao.getChat('heron'))!.deleted).isFalse();
      check(await messages()).equals(2);
      check(await drafts()).deepEquals(['Half a thought more']);
      check(client.deleteChatCalls).equals(1);
      check(answers.asked).deepEquals(['heron']);
      check(
        ((server.getChatById('heron')!['chat'] as Map)['history']
            as Map)['messages'],
      ).isA<Map<Object?, Object?>>().containsKey('new');
      check(await queued()).isEmpty();
    },
  );

  test('it goes past an answer being written, which its server ends', () async {
    await drainer.drain();
    server.seedChat(
      id: 'egret',
      blob: {'title': 'Egrets'},
      createdAt: 1,
      updatedAt: 2,
    );
    await pull.pullChat('egret');
    await db.outboxDao.enqueue(
      kind: OutboxKind.requestCompletion,
      chatId: 'egret',
      payload: {'assistantMessageId': 'a', 'model': 'm', 'toolIds': []},
    );
    final writing = answers.writing = Completer<void>();
    final draining = drainer.drain();
    await answers.begun.future;

    await db.chatsDao.tombstoneKeepingRest('egret');
    final gone = db.outboxDao.deleteTaken('egret');
    drainer.drain().ignore();
    check(await gone).isTrue();
    check(server.getChatById('egret')).isNull();

    writing.complete();
    await draining;
    check(await queued()).isEmpty();
  });

  test('refused after another session began, it waits for that one', () async {
    client.terminalWriteIds.add('heron');
    client.onDeleteRefused = () => client.onRead = () => session = Object();
    await drainer.drain();

    check(told).isEmpty();
    check((await db.chatsDao.getChat('heron'))!.deleted).isTrue();
    check(await queued()).length.equals(3);
  });
}

class _Client extends FakeSyncApiClient {
  _Client(super.server);

  /// Run as a chat is read.
  void Function()? onRead;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) {
    onRead?.call();
    return super.getChatRaw(id);
  }
}

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

class _Answers implements RequestCompletionRunner {
  final asked = <String>[];

  /// While set, an answer is written until it completes; [begun] says one is.
  Completer<void>? writing;
  final begun = Completer<void>();

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    asked.add(chatId);
    if (writing case final writing?) {
      begun.complete();
      await writing.future;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
