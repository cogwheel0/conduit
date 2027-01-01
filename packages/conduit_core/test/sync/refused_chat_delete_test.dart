import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_kept_deletes.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart'
    show chatRowsFromDb;
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// What waits in a chat that is deleted here stays until its server has said
/// yes: a refusal brings the chat back whole.
void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late _Remapper remapper;
  late PullSync pull;
  late OutboxDrainer drainer;
  late _Answers answers;
  late List<(ChatRefusal, String)> told;
  late Object session;
  late _Clock clock;
  late ConversationLocks locks;
  late _Reads reads;

  setUp(() async {
    clock = _Clock();
    server = FakeOpenWebUiServer(nowEpochSeconds: clock.nowEpochSeconds)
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
    reads = _Reads();
    db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
    remapper = _Remapper(db);
    answers = _Answers();
    told = [];
    session = Object();
    locks = ConversationLocks();
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    drainer = OutboxDrainer(
      db: db,
      clock: clock,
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
            clock: clock,
            remapper: remapper,
          ),
          refused: RefusedChatChanges(
            db: db,
            locks: locks,
            pull: pull,
            session: () => session,
            tell: (refusal, _, title) => told.add((refusal, title)),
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

      check(told).deepEquals([(ChatRefusal.deleted, 'About the heron')]);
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

  for (final (from, body, back) in [
    ('Open WebUI itself', {'detail': 'Something went wrong'}, true),
    ('something in between', '<h1>Bad request</h1>', false),
  ]) {
    test(
      'a 400 of $from ${back ? 'is a refusal' : 'is tried again'}',
      () async {
        final request = RequestOptions(path: '/api/v1/chats/heron');
        client.deleteFails = DioException(
          requestOptions: request,
          response: Response(
            requestOptions: request,
            statusCode: 400,
            data: body,
          ),
        );
        await drainer.drain();

        check(told).length.equals(back ? 1 : 0);
        check((await db.chatsDao.getChat('heron'))!.deleted).equals(!back);
        check(await queued()).length.equals(back ? 0 : 3);
      },
    );
  }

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

  test('with every worker at an answer, a delete goes all the same', () async {
    await drainer.drain();
    final writing = answers.writing = Completer<void>();
    Future<void>? draining;
    for (final id in ['egret', 'crane', 'stork']) {
      server.seedChat(id: id, blob: {'title': id}, createdAt: 1, updatedAt: 2);
      await pull.pullChat(id);
      if (id == 'stork') break;
      answers.begun = Completer<void>();
      await db.outboxDao.enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: id,
        payload: {'assistantMessageId': 'a', 'model': 'm', 'toolIds': []},
      );
      final drain = drainer.drain();
      draining ??= drain;
      await answers.begun.future;
    }

    // One that is answering, and one that isn't.
    for (final id in ['egret', 'stork']) {
      await db.chatsDao.tombstoneKeepingRest(id);
      final gone = db.outboxDao.deleteTaken(id);
      drainer.drain().ignore();
      check(await gone).isTrue();
      check(server.getChatById(id)).isNull();
    }

    writing.complete();
    await draining;
    check(await queued()).isEmpty();
  });

  test('refused, it is never sent again, also when the app ends before the '
      'queue has settled it', () async {
    await db.chatsDao.bringBack(
      'heron',
      refusedSeq: (await db.select(db.outboxOps).get())
          .firstWhere((op) => op.kind == OutboxKind.deleteChat.name)
          .seq,
    );

    check(await queued()).deepEquals([
      'updateChat ${OutboxStatus.pending}',
      'requestCompletion ${OutboxStatus.pending}',
    ]);
  });

  /// Another device changes chat [id]: a pull has something to bring.
  Future<void> changedElsewhere(String id) async {
    clock.now += 10;
    server.updateChat(id, {
      'title': 'Egrets at dusk',
      'history': {
        'messages': {
          'q': {
            'id': 'q',
            'parentId': null,
            'childrenIds': <String>[],
            'role': 'user',
            'content': 'How many?',
            'timestamp': 5,
          },
        },
        'currentId': 'q',
      },
    });
    await pull.run();
  }

  // An update of the chat that was on its way as the chat was deleted: it is not
  // done, and the chat stays hidden, until the server has answered the delete.
  for (final (met, words) in [
    ('not read yet', false),
    ('taken', false),
    ('taken', true),
    ('refused', false),
  ]) {
    test(
      'an update ${words ? 'with a message ' : ''}$met as its chat is deleted goes on once the delete is '
      'refused',
      () async {
        await drainer.drain();
        server.seedChat(
          id: 'egret',
          blob: {'title': 'Egrets'},
          createdAt: 1,
          updatedAt: 2,
        );
        await pull.pullChat('egret');
        await db.chatsDao.updateEnvelopeWithOutbox(
          'egret',
          title: const Value('Little egrets'),
          enqueue: true,
        );
        if (words) {
          await db
              .into(db.messages)
              .insert(
                MessagesCompanion.insert(
                  id: 'more',
                  chatId: 'egret',
                  role: 'user',
                  content: 'And in spring?',
                  payload: '{"childrenIds":[]}',
                  createdAt: 3,
                  orderIndex: 1,
                  dirty: const Value(true),
                ),
              );
        }
        final onItsWay = Completer<void>();
        final goesOn = Completer<void>();
        Future<void> draining;
        if (met == 'not read yet') {
          locks.runExclusive('egret', () => goesOn.future).ignore();
          db.outboxDao
              .watchOpBySeq((await db.select(db.outboxOps).get()).single.seq)
              .firstWhere((op) => op?.status == OutboxStatus.inFlight)
              .then((_) => onItsWay.complete())
              .ignore();
          draining = drainer.drain();
        } else {
          client
            ..updateChatGate = goesOn.future
            ..onUpdateChat = (_, _) {
              if (!onItsWay.isCompleted) onItsWay.complete();
            };
          draining = drainer.drain();
        }
        await onItsWay.future;
        client.deleteFails = StateError('no answer');
        await db.chatsDao.tombstoneKeepingRest('egret');
        if (met == 'refused') client.terminalWriteIds.add('egret');
        goesOn.complete();
        await draining;

        check(await queued()).deepEquals([
          'updateChat ${OutboxStatus.pending}',
          'deleteChat ${OutboxStatus.pending}',
        ]);
        await changedElsewhere('egret');
        check((await db.chatsDao.getChat('egret'))!.deleted).isTrue();

        client.deleteFails = const SyncTerminalException(
          statusCode: 403,
          message: 'forbidden',
        );
        for (var i = 0; i < 2; i++) {
          clock.now += 1000;
          await drainer.drain();
        }
        final chat = (await db.chatsDao.getChat('egret'))!;
        check(chat.deleted).isFalse();
        check(chat.dirty).isFalse();
        check(chat.title)
            .equals(met == 'refused' ? 'Egrets at dusk' : 'Little egrets');
        check(server.getChatById('egret')!['title']).equals(chat.title);
        check(told).deepEquals([
          (ChatRefusal.deleted, 'Little egrets'),
          if (met == 'refused') (ChatRefusal.changed, 'Little egrets'),
        ]);
        check(await queued()).isEmpty();
      },
    );
  }

  Future<void> egret() async {
    await drainer.drain();
    server.seedChat(
      id: 'egret',
      blob: {'title': 'Egrets'},
      createdAt: 1,
      updatedAt: 2,
    );
    await pull.pullChat('egret');
  }

  // The app ended between the two: the chat has its server's id, and its create
  // is still in the queue.
  test('a chat whose create was not ticked off is deleted, and stays hidden '
      'until then', () async {
    await egret();
    final chat = (await db.chatsDao.getChat('egret'))!;
    await db.outboxDao.enqueue(
      kind: OutboxKind.createChat,
      chatId: 'egret',
      contentHash: createChatContentHash(
        chatRowsFromDb(chat, await db.messagesDao.getForChat('egret')),
      ),
    );
    await db.chatsDao.tombstoneKeepingRest('egret');
    client.deleteFails = StateError('no answer');
    await drainer.drain();
    await changedElsewhere('egret');
    check((await db.chatsDao.getChat('egret'))!.deleted).isTrue();

    client.deleteFails = null;
    clock.now += 1000;
    await drainer.drain();
    check(server.getChatById('egret')).isNull();
    check(await db.chatsDao.getChat('egret')).isNull();
    check(await queued()).isEmpty();
    check(client.createChatCalls).equals(0);
  });

  test('a chat deleted as its server makes it stays hidden until it is deleted '
      'there', () async {
    await drainer.drain();
    await db.chatsDao.upsertEnvelopeStub(
      id: 'local:crane',
      title: 'Cranes',
      createdAt: 1,
      updatedAt: 1,
    );
    await db.outboxDao.enqueue(
      kind: OutboxKind.createChat,
      chatId: 'local:crane',
      contentHash: 'invented',
    );
    client.deleteFails = StateError('no answer');
    late final String id;
    remapper.after = (serverId) {
      id = serverId;
      return db.chatsDao.tombstoneKeepingRest(serverId);
    };
    await drainer.drain();
    await changedElsewhere(id);
    check((await db.chatsDao.getChat(id))!.deleted).isTrue();
  });

  for (final (then, late) in [
    ('after another session began', false),
    ('as another session begins', true),
  ]) {
    test('refused $then, it waits for that one', () async {
      client.terminalWriteIds.add('heron');
      void begins() => session = Object();
      client.onDeleteRefused = () =>
          client.onRead = late ? () => reads.onChat = begins : begins;
      await drainer.drain();

      check(told).isEmpty();
      check((await db.chatsDao.getChat('heron'))!.deleted).isTrue();
      check(await queued()).length.equals(3);
    });
  }
}

class _Remapper extends IdRemapper {
  _Remapper(super.db);

  /// Run once a chat has its server's id, before its create goes on.
  Future<void> Function(String serverId)? after;

  @override
  Future<ChatRemapResult> remapChat({
    required String localId,
    required String serverId,
    required int serverCreatedAt,
    required int serverUpdatedAt,
    bool isReply = true,
  }) async {
    final result = await super.remapChat(
      localId: localId,
      serverId: serverId,
      serverCreatedAt: serverCreatedAt,
      serverUpdatedAt: serverUpdatedAt,
      isReply: isReply,
    );
    await after?.call(serverId);
    return result;
  }
}

/// Tells of each read of a chat here.
class _Reads extends QueryInterceptor {
  void Function()? onChat;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await super.runSelect(executor, statement, args);
    if (statement.contains('FROM "chats"')) onChat?.call();
    return rows;
  }
}

class _Client extends FakeSyncApiClient {
  _Client(super.server);

  /// Run as a chat is read.
  void Function()? onRead;

  /// While set, what a delete meets.
  Object? deleteFails;

  @override
  Future<bool> deleteChat(String id) async {
    if (deleteFails case final fails?) throw fails;
    return super.deleteChat(id);
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) {
    onRead?.call();
    return super.getChatRaw(id);
  }
}

class _Clock implements SyncClock {
  int now = 7000;

  @override
  int nowEpochSeconds() => now;
}

class _Answers implements RequestCompletionRunner {
  final asked = <String>[];

  /// While set, an answer is written until it completes; [begun] says one is.
  Completer<void>? writing;
  var begun = Completer<void>();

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
