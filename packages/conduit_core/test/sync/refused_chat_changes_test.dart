import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/deletion_reconcile.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor, Value;
import 'package:drift/drift.dart' show ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

const _gone = "We could not find what you're looking for :/";
const _prohibited =
    'You do not have permission to access this resource. '
    'Please contact your administrator for assistance.';

/// Open WebUI refusing the changes of the chats in [terminalWriteIds], and
/// answering a read of one in [readRefusals] with a 401 in those words.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  final readRefusals = <String, String>{};

  /// Run while the server is asked to move a chat.
  void Function()? onMove;

  @override
  Future<Map<String, dynamic>?> moveChatToFolder(String id, String? folderId) {
    onMove?.call();
    return moveRefused.contains(id)
        ? throw _refusal
        : super.moveChatToFolder(id, folderId);
  }

  /// Chats whose archive is refused, and nothing else.
  final archiveRefused = <String>{};

  @override
  Future<Map<String, dynamic>?> toggleArchive(String id) =>
      archiveRefused.contains(id) ? throw _refusal : super.toggleArchive(id);

  /// Chats whose move is refused, and nothing else.
  final moveRefused = <String>{};

  /// Thrown by a read while set.
  Object? readError;

  /// Chats whose pin is refused, and nothing else.
  final pinRefused = <String>{};

  /// Chats whose pin is taken, and refused to whoever reads it after.
  final pinReadRefused = <String>{};
  final _pinTaken = <String>{};

  /// A pin is answered with a 404: nothing was pinned.
  bool pinMissing = false;

  @override
  Future<bool> getChatPinned(String id) =>
      _pinTaken.contains(id) ? throw _refusal : super.getChatPinned(id);

  /// Listed before the account's own.
  Map<String, dynamic>? sharedFolder;

  @override
  Future<(List<Map<String, dynamic>>, bool)> getFoldersRaw() async {
    final (own, enabled) = await super.getFoldersRaw();
    return ([?sharedFolder, ...own], enabled);
  }

  /// The next deletion of a folder gets no answer.
  bool failNextFolderDelete = false;

  @override
  Future<bool> deleteFolder(String id, {bool deleteContents = false}) {
    if (failNextFolderDelete) {
      failNextFolderDelete = false;
      throw StateError('no answer');
    }
    return super.deleteFolder(id, deleteContents: deleteContents);
  }

  /// Thrown for a new folder while set.
  Object? folderError;

  @override
  Future<Map<String, dynamic>> createFolder({
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    if (folderError case final error?) throw error;
    return super.createFolder(
      name: name,
      parentId: parentId,
      data: data,
      meta: meta,
    );
  }

  /// While set, a read waits for it; [reading] says one does.
  Completer<void>? holdRead;
  Completer<void> reading = Completer<void>();

  static const _refusal = SyncTerminalException(
    statusCode: 401,
    message: 'refused',
  );

  @override
  Future<Map<String, dynamic>?> togglePin(String id) {
    if (pinRefused.contains(id)) throw _refusal;
    if (pinReadRefused.contains(id)) _pinTaken.add(id);
    return pinMissing ? Future.value() : super.togglePin(id);
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    if (readError case final error?) throw error;
    if (holdRead case final hold?) {
      if (!reading.isCompleted) reading.complete();
      await hold.future;
    }
    final raw = await super.getChatRaw(id);
    final words = readRefusals[id];
    if (words == null) return raw;
    final request = RequestOptions(path: '/api/v1/chats/$id');
    throw DioException(
      requestOptions: request,
      response: Response<dynamic>(
        requestOptions: request,
        statusCode: 401,
        data: {'detail': words},
      ),
    );
  }
}

/// Says when what the server has of a chat's pin is stored.
final class _PinStored extends QueryInterceptor {
  void Function()? then;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runUpdate(statement, args);
    if (statement.startsWith('UPDATE "chats" SET "pinned"')) then?.call();
    return rows;
  }
}

class _Clock implements SyncClock {
  int now = 7000;

  @override
  int nowEpochSeconds() => now;
}

class _Answers implements RequestCompletionRunner {
  final asked = <String>[];

  /// Looks at the server as an answer is asked for.
  List<Object?> Function()? before;
  List<Object?>? found;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    found = before?.call();
    asked.add(chatId);
  }
}

void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late _PinStored pinStored;
  late IdRemapper remapper;
  late _Clock clock;
  late _Answers answers;
  late List<(ChatRefusal, String)> told;
  late PullSync pull;
  late Object session;
  late OutboxDrainer drainer;
  late ConversationLocks locks;
  late RefusedChatChanges refusals;

  setUp(() async {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000)
      ..seedFolder('marsh');
    client = _Client(server);
    pinStored = _PinStored();
    db = AppDatabase(NativeDatabase.memory().interceptWith(pinStored));
    remapper = IdRemapper(db);
    clock = _Clock();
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
          refused: refusals = RefusedChatChanges(
            db: db,
            locks: locks,
            pull: pull,
            session: () => session,
            tell: (refusal, title) => told.add((refusal, title)),
          ),
        ),
      ],
    );
    for (final id in ['heron', 'egret']) {
      server.seedChat(
        id: id,
        blob: {
          'title': 'About the $id',
          'history': {
            'messages': {
              '$id-q': {
                'id': '$id-q',
                'parentId': null,
                'childrenIds': <String>[],
                'role': 'user',
                'content': 'Where does it nest?',
                'timestamp': 1,
              },
            },
            'currentId': '$id-q',
          },
        },
        createdAt: 1,
        updatedAt: 2,
      );
    }
    await pull.run();
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  Future<ChatRow?> chat([String id = 'heron']) => db.chatsDao.getChat(id);
  Future<List<String>> queued() async => [
    for (final op in await db.select(db.outboxOps).get())
      '${op.kind} ${op.status}',
  ];
  Future<void> change({
    String id = 'heron',
    Value<String> title = const Value.absent(),
    Value<bool> pinned = const Value.absent(),
    Value<bool> archived = const Value.absent(),
    Value<String?> folderId = const Value.absent(),
  }) => db.chatsDao.updateEnvelopeWithOutbox(
    id,
    title: title,
    pinned: pinned,
    archived: archived,
    folderId: folderId,
    enqueue: true,
  );
  Future<void> writes(String text) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          id: 'heron-new',
          chatId: 'heron',
          role: 'user',
          content: text,
          payload: '{"childrenIds":[]}',
          createdAt: 3,
          orderIndex: 1,
          dirty: const Value(true),
        ),
      );

  Future<void> ask() => db.outboxDao.enqueue(
    kind: OutboxKind.requestCompletion,
    chatId: 'heron',
    payload: {'assistantMessageId': 'heron-a', 'model': 'm', 'toolIds': []},
  );
  Future<void> pulls() => pull.run().then((_) {});

  group('the server still shows the chat', () {
    setUp(() => client.terminalWriteIds.add('heron'));

    // The whole row: its models, settings and branch too.
    test('a refused change stays here as it is and is told once', () async {
      await change(title: const Value('Nests'));
      await db.chatsDao.patchChatParamsWithOutbox(
        'heron',
        set: const {'seed': 3},
        updatedAt: 2,
      );
      final before = await chat();

      await drainer.drain();
      for (var i = 0; i < 3; i++) {
        clock.now += 3600;
        await pulls();
        await drainer.drain();
      }

      check(await chat()).equals(before);
      check(told).deepEquals([(ChatRefusal.changed, 'Nests')]);
      check(await queued()).deepEquals(['updateChat failed']);
    });

    test('the next change takes it along, before what waits behind '
        'it', () async {
      await change(title: const Value('Nests'));
      await drainer.drain();
      await writes('And in spring?');
      await ask();
      await drainer.drain();
      check(answers.asked).isEmpty();
      client.terminalWriteIds.clear();

      await change(archived: const Value(true));
      answers.before = () =>
          (((server.getChatById('heron')!['chat'] as Map)['history']
                      as Map)['messages']
                  as Map)
              .keys
              .toList();
      await drainer.drain();

      final sent = server.getChatById('heron')!;
      check(sent['title']).equals('Nests');
      check(sent['archived']).equals(true);
      check(answers.asked).deepEquals(['heron']);
      check(answers.found!).contains('heron-new');
      check(await queued()).isEmpty();
      check(told).length.equals(1);
    });

    test('an answer behind it still waits while the next change takes it '
        'along', () async {
      await change(title: const Value('Nests'));
      await drainer.drain();
      await ask();
      await change(archived: const Value(true));

      final sent = await db.outboxDao.claimNextRunnable(
        nowEpochSeconds: clock.now,
        busyChatIds: {},
      );

      check(sent!.kind).equals(OutboxKind.updateChat.name);
      final ops = await db.outboxDao.chatQueueWithCompletions('heron');
      check(answerStates(ops, isOnline: true)).deepEquals({
        'heron': {'heron-a': AnswerState.waiting},
      });
      check(queuedCompletionDisplaysOf(ops, isOnline: true)['heron-a'])
          .isNotNull()
        ..has((shown) => shown.showsFailed, 'showsFailed').isFalse()
        ..has((shown) => shown.lastError, 'lastError').isNull();
    });

    /// Runs [meanwhile] while the server is asked about a refused rename.
    Future<void> whileAsked(Future<void> Function() meanwhile) async {
      final hold = client.holdRead = Completer<void>();
      await change(title: const Value('Nests'));
      final drained = drainer.drain();
      await client.reading.future;
      await meanwhile();
      client.holdRead = null;
      hold.complete();
      await drained;
    }

    test('a chat deleted while the server is asked stays deleted', () async {
      await whileAsked(() async {
        await db.chatsDao.tombstoneWithOutbox('heron');
        client.terminalWriteIds.clear();
      });

      check(await chat()).isNull();
      check(server.getChatById('heron')).isNull();
      check(told).isEmpty();
    });

    for (final again in [false, true]) {
      test('a message written while the server is asked has the refused change '
          'tried once more${again ? ', and no more than that' : ''}', () async {
        await whileAsked(() async {
          await writes('And in spring?');
          await db.outboxDao.enqueue(
            kind: OutboxKind.updateChat,
            chatId: 'heron',
          );
          await ask();
          if (!again) client.terminalWriteIds.clear();
        });

        check(client.updateChatCalls).equals(2);
        check(answers.asked).deepEquals([if (!again) 'heron']);
        check(await queued()).deepEquals([
          if (again) ...['updateChat failed', 'requestCompletion pending'],
        ]);
        check((await chat())!.title).equals('Nests');
        if (!again) {
          check(server.getChatById('heron')!['title']).equals('Nests');
        }
      });
    }

    test('what one session is told settles nothing for the next', () async {
      await whileAsked(() async => session = Object());

      check(told).isEmpty();
      check(await queued()).deepEquals(['updateChat pending']);
    });
  });

  test('a pin refused once the server took the messages holds up no reply, '
      'and the next pull has the server\'s', () async {
    client.pinRefused.add('heron');
    await change(pinned: const Value(true));
    await writes('And in spring?');
    await ask();

    await drainer.drain();
    await pulls();
    await drainer.drain();

    check(answers.asked).deepEquals(['heron']);
    check((await chat())!.pinned).isFalse();
    check(told).deepEquals([(ChatRefusal.changed, 'About the heron')]);
    check(await queued()).isEmpty();
  });

  for (final sameSession in [true, false]) {
    test('a change of a chat found gone by the read before it is told '
        '${sameSession ? 'once' : 'to no other session'}', () async {
      await (db.update(db.chats)..where((t) => t.id.equals('heron'))).write(
        const ChatsCompanion(serverUpdatedAt: Value(null)),
      );
      client.readRefusals['heron'] = _gone;
      await db.chatsDao.patchChatParamsWithOutbox(
        'heron',
        set: const {'seed': 3},
        updatedAt: 2,
      );
      final hold = client.holdRead = Completer<void>();
      final drained = drainer.drain();
      await client.reading.future;
      if (!sameSession) session = Object();
      hold.complete();
      await drained;

      check(client.updateChatCalls).equals(0);
      check(told)
          .deepEquals([if (sameSession) (ChatRefusal.gone, 'About the heron')]);
      check(await queued())
          .deepEquals(['updateChat ${sameSession ? 'failed' : 'pending'}']);
    });
  }

  test('a pin the server took is not told as refused when it cannot be read '
      'after', () async {
    client.pinReadRefused.add('heron');
    await change(pinned: const Value(true));

    await drainer.drain();

    check(server.getChatById('heron')!['pinned']).equals(true);
    check((await chat())!.pinned).isTrue();
    check(told).isEmpty();
    check(await queued()).isEmpty();
  });

  test('a pin the server answers with a 404 is not taken for one it '
      'took', () async {
    client
      ..pinMissing = true
      ..pinReadRefused.add('heron');
    await change(pinned: const Value(true));

    await drainer.drain();

    check((await chat())!.pinned).isFalse();
    check(told).deepEquals([(ChatRefusal.changed, 'About the heron')]);
  });

  test('a chat goes into a folder made while the server is asked for the '
      'chat', () async {
    final hold = client.holdRead = Completer<void>();
    await db.foldersDao.upsertFolderWithOutbox(
      id: 'local:reeds',
      name: 'Reeds',
      createIfAbsent: true,
    );
    await change(folderId: const Value('local:reeds'));
    final made = db.foldersDao.watchFolders().firstWhere(
      (folders) =>
          folders.any((f) => f.name == 'Reeds' && f.id != 'local:reeds'),
    );
    final drained = drainer.drain();
    await client.reading.future;
    await made;
    client.holdRead = null;
    hold.complete();
    await drained;

    final reeds = server.getFolders().singleWhere((f) => f['name'] == 'Reeds');
    check(server.getChatById('heron')!['folder_id']).equals(reeds['id']);
    check(await queued()).isEmpty();
  });

  test('a refused pin waits when the session changes as it is put '
      'back', () async {
    client.pinRefused.add('heron');
    await change(pinned: const Value(true));
    pinStored.then = () => session = Object();

    await drainer.drain();

    check(told).isEmpty();
    check((await chat())!.pinned).isTrue();
    check(await queued()).deepEquals(['updateChat pending']);
  });

  test('a refused pin is put back at once, also with a newer change '
      'behind it', () async {
    client.pinRefused.add('heron');
    final hold = client.holdRead = Completer<void>();
    await change(pinned: const Value(true));
    final drained = drainer.drain();
    await client.reading.future;
    await change(title: const Value('Nests'));
    client
      ..holdRead = null
      ..terminalWriteIds.add('heron');
    hold.complete();
    await drained;

    check((await chat())!.pinned).isFalse();
    check((await chat())!.title).equals('Nests');
  });

  test('a pin made anew while its refusal is looked into stands', () async {
    client.pinRefused.add('heron');
    final hold = client.holdRead = Completer<void>();
    await change(pinned: const Value(true));
    final drained = drainer.drain();
    await client.reading.future;
    client.pinRefused.clear();
    await change(pinned: const Value(false));
    await change(pinned: const Value(true));
    client.holdRead = null;
    hold.complete();
    await drained;

    check((await chat())!.pinned).isTrue();
    check(server.getChatById('heron')!['pinned']).equals(true);
  });

  for (final (what, error) in <(String, Object)>[
    (
      'for good',
      const SyncTerminalException(statusCode: 403, message: 'refused'),
    ),
    (
      'for a time',
      DioException.badResponse(
        statusCode: 500,
        requestOptions: RequestOptions(path: '/api/v1/folders/'),
        response: Response(
          requestOptions: RequestOptions(path: '/api/v1/folders/'),
          statusCode: 500,
        ),
      ),
    ),
  ]) {
    test('a chat that is gone is told so though its new folder is refused '
        '$what', () async {
      client
        ..folderError = error
        ..terminalWriteIds.add('heron')
        ..readRefusals['heron'] = _gone;
      await db.foldersDao.upsertFolderWithOutbox(
        id: 'local:reeds',
        name: 'Reeds',
        createIfAbsent: true,
      );
      await writes('And in spring?');
      await change(folderId: const Value('local:reeds'));
      await ask();

      for (var i = 0; i < 3; i++) {
        await drainer.drain();
        clock.now += 3600;
      }

      check(told).deepEquals([(ChatRefusal.gone, 'About the heron')]);
      check(await queued()).deepEquals([
        'folderUpsert ${what == 'for good' ? 'failed' : 'pending'}',
        'updateChat failed',
        'requestCompletion pending',
      ]);
      check(await db.messagesDao.getForChat('heron')).length.equals(2);
    });
  }

  group('a folder made here', () {
    Future<void> make(
      String id,
      String name, {
      String? parent,
      Map<String, dynamic>? data,
    }) => db.foldersDao.upsertFolderWithOutbox(
      id: id,
      name: name,
      parentId: Value(parent),
      data: data,
      createIfAbsent: true,
    );
    Future<void> asksIn(String folderId) async {
      await writes('And in spring?');
      await change(folderId: Value(folderId));
      await ask();
    }

    Future<void> drains() async {
      for (var i = 0; i < 4; i++) {
        await drainer.drain();
        clock.now += 3600;
      }
    }

    List<Object?> names() => [for (final f in server.getFolders()) f['name']];
    Object? folderOf(String id) => server.getChatById(id)!['folder_id'];

    test('that the server has by that name is the server\'s, and keeps what it '
        'has there', () async {
      final there = server.createFolder(
        name: 'REEDS',
        data: {'system_prompt': 'Be brief.'},
      )['id'];
      server.createFolder(name: 'Reeds', parentId: 'marsh');
      client.sharedFolder = {
        'id': 'bens',
        'name': 'Reeds',
        'parent_id': null,
        'shared': true,
        'created_at': 1,
        'updated_at': 1,
      };
      await make(
        'local:reeds',
        'Reeds',
        data: {
          'system_prompt': 'Be long.',
          'model_ids': ['m'],
        },
      );
      await asksIn('local:reeds');
      await drains();

      check(folderOf('heron')).equals(there);
      check((await chat())!.folderId).equals(there as String);
      check(answers.asked).deepEquals(['heron']);
      check(server.getFolders()).length.equals(3);
      check(server.getFolders().firstWhere((f) => f['id'] == there)['data'])
          .isA<Map<String, dynamic>>()
          .deepEquals({
            'system_prompt': 'Be brief.',
            'model_ids': ['m'],
          });
      check(await db.foldersDao.getFolder('local:reeds')).isNull();
      check(told).isEmpty();
      check(await queued()).isEmpty();
    });

    test('by the name of one deleted here is another', () async {
      final old = server.createFolder(name: 'Reeds')['id'] as String;
      await pulls();
      await db.foldersDao.tombstoneFolderWithOutbox(old);
      client.failNextFolderDelete = true;
      await make('local:reeds', 'Reeds');
      await asksIn('local:reeds');
      await drains();

      check(folderOf('heron')).isA<String>().not((it) => it.equals(old));
      check(names()).unorderedEquals(['marsh', 'Reeds']);
      check(await queued()).isEmpty();
    });

    test('has the new id of its parent', () async {
      await make('local:reeds', 'Reeds');
      await make('local:nests', 'Nests', parent: 'local:reeds');
      await asksIn('local:nests');
      await drains();

      final byName = {for (final f in server.getFolders()) f['name']: f};
      check(byName['Nests']!['parent_id']).equals(byName['Reeds']!['id']);
      check(folderOf('heron')).equals(byName['Nests']!['id']);
      check(answers.asked).deepEquals(['heron']);
      check(await queued()).isEmpty();
    });

    for (final (status, inside) in [(400, false), (403, false), (403, true)]) {
      test('and refused ($status${inside ? ', with one in it' : ''}) holds up '
          'no message: the chat is where it was, and the folder is named', () async {
        client.folderError = SyncTerminalException(
          statusCode: status,
          message: 'refused',
        );
        await make('local:reeds', 'Reeds');
        if (inside) await make('local:nests', 'Nests', parent: 'local:reeds');
        await asksIn(inside ? 'local:nests' : 'local:reeds');
        await db
            .into(db.chats)
            .insert(
              ChatsCompanion.insert(
                id: 'local:new',
                title: 'Made in it',
                createdAt: 1,
                updatedAt: 1,
                folderId: Value(inside ? 'local:nests' : 'local:reeds'),
                bodySynced: const Value(true),
              ),
            );
        await db.outboxDao.enqueue(
          kind: OutboxKind.createChat,
          chatId: 'local:new',
          contentHash: 'h',
        );
        await drains();

        check(answers.asked).deepEquals(['heron']);
        check((await chat())!.folderId).isNull();
        check(told).deepEquals(
          List.filled(2, (ChatRefusal.folder, inside ? 'Nests' : 'Reeds')),
        );
        final made = (await db.select(db.chats).get()).singleWhere(
          (c) => c.id != 'heron' && c.id != 'egret',
        );
        check(made.id.startsWith('local:')).isFalse();
        check(made.folderId).isNull();
        check(await db.foldersDao.getFolder('local:reeds')).isNotNull();
        check(await queued()).deepEquals([
          'folderUpsert failed',
          if (inside) 'folderUpsert failed',
        ]);
      });
    }

    test('is waited for while the server can\'t be reached or fails', () async {
      final request = RequestOptions(path: '/api/v1/folders/');
      await make('local:reeds', 'Reeds');
      await asksIn('local:reeds');
      for (final error in [
        DioException.connectionError(requestOptions: request, reason: 'none'),
        DioException.receiveTimeout(
          timeout: Duration.zero,
          requestOptions: request,
        ),
        DioException.badResponse(
          statusCode: 503,
          requestOptions: request,
          response: Response(requestOptions: request, statusCode: 503),
        ),
      ]) {
        client.folderError = error;
        await drains();
        check((await chat())!.folderId).equals('local:reeds');
        check(answers.asked).isEmpty();
        check(told).isEmpty();
      }

      client.folderError = null;
      await drains();
      check(folderOf('heron')).equals(server.getFolders().last['id']);
      check(answers.asked).deepEquals(['heron']);
      check(told).isEmpty();
    });

    test('that was refused before holds up no chat that waits for it '
        'already', () async {
      await make('local:reeds', 'Reeds');
      await db
          .update(db.outboxOps)
          .write(
            const OutboxOpsCompanion(
              status: Value(OutboxStatus.failed),
              attempts: Value(3),
              lastError: Value('createFolder forbidden'),
            ),
          );
      await asksIn('local:reeds');
      await (db.update(db.outboxOps)
            ..where((t) => t.kind.equals(OutboxKind.updateChat.name)))
          .write(
            OutboxOpsCompanion(
              lastError: const Value('deferred: until the folder is there'),
              nextAttemptAt: Value(clock.now + 60),
            ),
          );
      await drains();

      check(answers.asked).deepEquals(['heron']);
      check((await chat())!.folderId).isNull();
      check(told).deepEquals([(ChatRefusal.folder, 'Reeds')]);
      check(await queued()).deepEquals(['folderUpsert failed']);
    });

    test('and refused is made once it is changed, or goes when it is '
        'deleted', () async {
      client.folderError = const SyncTerminalException(
        statusCode: 403,
        message: 'refused',
      );
      await make('local:reeds', 'Reeds', data: {'system_prompt': 'Be brief.'});
      await make('local:nests', 'Nests');
      await drains();
      check(await queued())
          .deepEquals(['folderUpsert failed', 'folderUpsert failed']);

      client.folderError = null;
      await db.foldersDao.upsertFolderWithOutbox(
        id: 'local:reeds',
        name: 'Rushes',
        createIfAbsent: false,
      );
      await db.foldersDao.tombstoneFolderWithOutbox('local:nests');
      await drains();

      check(names()).unorderedEquals(['marsh', 'Rushes']);
      check(server.getFolders().last['data'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'system_prompt': 'Be brief.'});
      check(await db.foldersDao.getFolder('local:nests')).isNull();
      check(await queued()).isEmpty();
    });
  });

  for (final piece in ['pin', 'archive', 'move']) {
    test('a refused $piece keeps no other part of the update from the server, '
        'and what the server took is no longer unsent', () async {
      final refuses = switch (piece) {
        'pin' => client.pinRefused,
        'archive' => client.archiveRefused,
        _ => client.moveRefused,
      };
      refuses.add('heron');
      await change(
        pinned: const Value(true),
        archived: const Value(true),
        folderId: const Value('marsh'),
      );
      await writes('And in spring?');

      await drainer.drain();

      final sent = server.getChatById('heron')!;
      check(sent['archived']).equals(piece != 'archive');
      check(sent['pinned']).equals(piece != 'pin');
      check(sent['folder_id']).equals(piece == 'move' ? null : 'marsh');
      check(told).deepEquals([(ChatRefusal.changed, 'About the heron')]);
      check((await db.messagesDao.getForChat('heron')).any((m) => m.dirty))
          .isFalse();

      // At once: a pull looks at the chat again only for a newer date.
      check(await chat()).isNotNull()
        ..has((c) => c.pinned, 'pinned').equals(piece != 'pin')
        ..has(
          (c) => c.folderId,
          'folderId',
        ).equals(piece == 'move' ? null : 'marsh')
        ..has((c) => c.archived, 'archived').equals(piece != 'archive');
      check(await queued()).isEmpty();
    });
  }

  test('a change that waits because Tailscale is not there goes once it '
      'is', () async {
    client.terminalWriteIds.add('heron');
    client.readError = DioException(
      requestOptions: RequestOptions(path: '/api/v1/chats/heron'),
      error: const TailscaleRouteRefused(TailscaleRefusalReason.needsLogin),
    );
    await change(title: const Value('Nests'));
    await drainer.drain();
    check(await queued()).deepEquals(['updateChat pending']);

    client
      ..terminalWriteIds.clear()
      ..readError = null;
    await drainer.onTailscaleReady();
    check(server.getChatById('heron')!['title']).equals('Nests');
  });

  test('a refused move is not told once another session is in use', () async {
    await change(folderId: const Value('drained'));
    client.onMove = () => session = Object();

    await drainer.drain();

    check((await chat())!.folderId).isNull();
    check(told).isEmpty();
  });

  test('a move into a folder that takes none is put back and told', () async {
    await change(folderId: const Value('drained'));

    await drainer.drain();

    check((await chat())!.folderId).isNull();
    check(told).deepEquals([(ChatRefusal.moved, 'About the heron')]);
    check(await queued()).isEmpty();
  });

  group('the server says the chat is gone', () {
    setUp(() {
      client.terminalWriteIds.add('heron');
      client.readRefusals['heron'] = _gone;
    });

    test('a refused change says so and removes nothing', () async {
      await writes('And in spring?');
      await change(title: const Value('Nests'));

      await drainer.drain();

      check(await db.messagesDao.getForChat('heron')).length.equals(2);
      check(told).deepEquals([(ChatRefusal.gone, 'Nests')]);
      check(await queued()).deepEquals(['updateChat failed']);
    });

    /// The full pass finds the chat gone, and lets it go.
    Future<void> letGo() async {
      client
        ..hideFromListIds.add('heron')
        ..probe401GoneIds.add('heron');
      await DeletionReconcile(
        client: client,
        db: db,
        locks: locks,
        clock: clock,
        onChangeLost: (title) => told.add((ChatRefusal.gone, title)),
      ).run(ReconcileReason.manualRefresh);
    }

    test('a refused change is told once when the full pass lets the chat go '
        'before it is settled', () async {
      final hold = client.holdRead = Completer<void>();
      await change(title: const Value('Nests'));
      final drained = drainer.drain();
      await client.reading.future;
      await letGo();
      client.holdRead = null;
      hold.complete();
      await drained;

      check(await chat()).isNull();
      check(told).deepEquals([(ChatRefusal.gone, 'Nests')]);
    });

    test('and when it does after, with the change not set aside yet', () async {
      await change(title: const Value('Nests'));
      final op = await db.outboxDao.claimNextRunnable(
        nowEpochSeconds: clock.now,
        busyChatIds: {},
      );
      await check(refusals.settle(op!, _Client._refusal)).throws();
      await letGo();

      check(await chat()).isNull();
      check(told).deepEquals([(ChatRefusal.gone, 'Nests')]);
    });
  });

  test('a refused change is work that waits only once a newer one stands '
      'behind it', () async {
    Future<bool> waits() => db.outboxDao.watchWaitingToBeSent().first;
    client.terminalWriteIds.add('heron');
    await change(title: const Value('Nests'));
    await drainer.drain();
    await ask();
    check(await waits()).isFalse();

    await writes('And in spring?');
    await db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: 'heron');
    check(await waits()).isTrue();

    // Behind something else that only a Retry moves, neither goes.
    await db
        .into(db.outboxOps)
        .insert(
          OutboxOpsCompanion.insert(
            seq: const Value(0),
            kind: OutboxKind.createChat.name,
            chatId: const Value('heron'),
            status: const Value(OutboxStatus.failed),
          ),
        );
    final before = await queued();
    check(await waits()).isFalse();
    await drainer.drain();
    check(await queued()).deepEquals(before);
  });

  for (final ended in [false, true]) {
    test('in the app a change lost with its chat is '
        '${ended ? 'not said to the next session' : 'said'}', () {
      onFakeTime(() async {
        await change(title: const Value('Nests'));
        client
          ..hideFromListIds.add('heron')
          ..probe401GoneIds.add('heron');
        final said = <(ChatRefusal, String)>[];
        var inUse = Object();
        final container = ProviderContainer(
          overrides: [
            ...openWebUiStorageOpenOverrides(database: db),
            isAuthenticatedProvider2.overrideWithValue(true),
            reviewerModeProvider.overrideWithValue(false),
            apiServiceProvider.overrideWithValue(null),
            socketServiceProvider.overrideWithValue(null),
            syncApiClientProvider.overrideWithValue(client),
            // The change waits.
            isOnlineProvider.overrideWithValue(false),
            openWebUiAuthSessionEpochProvider.overrideWith((ref) => inUse),
            hostChatChangeRefusedProvider.overrideWithValue(
              (refusal, title) => said.add((refusal, title)),
            ),
          ],
        );
        try {
          container.listen(syncEngineProvider, (_, _) {});
          final sync = container.read(syncEngineProvider.notifier);
          final done = sync.reconcileNow();
          if (ended) {
            inUse = Object();
            container.invalidate(openWebUiAuthSessionEpochProvider);
          }
          await done;
          await Future<void>.delayed(const Duration(seconds: 5));

          if (!ended) check(await chat()).isNull();
          check(said).deepEquals([if (!ended) (ChatRefusal.gone, 'Nests')]);
        } finally {
          container.dispose();
          await Future<void>.delayed(Duration.zero);
        }
      });
    });
  }

  test('in the app a refused move is said, and an open folder shows '
      'it', () {
    onFakeTime(() async {
      await change(folderId: const Value('drained'));
      final said = <(ChatRefusal, String)>[];
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          isAuthenticatedProvider2.overrideWithValue(true),
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWithValue(client),
          isOnlineProvider.overrideWithValue(true),
          hostChatChangeRefusedProvider.overrideWithValue(
            (refusal, title) => said.add((refusal, title)),
          ),
        ],
      );
      try {
        final folder = folderConversationSummariesProvider('drained');
        container
          ..listen(syncEngineProvider, (_, _) {})
          ..listen(folder, (_, _) {});
        check(await container.read(folder.future)).length.equals(1);
        await container.read(syncEngineProvider.notifier).drainNow();
        await Future<void>.delayed(const Duration(seconds: 5));

        check(said).deepEquals([(ChatRefusal.moved, 'About the heron')]);
        check((await chat())!.folderId).isNull();
        check(await container.read(folder.future)).isEmpty();
      } finally {
        container.dispose();
        await Future<void>.delayed(Duration.zero);
      }
    });
  });

  // An account waiting for approval is refused in the same words as a person
  // without the right; a server that cannot find a chat for a moment, or a
  // proxy, answers 404.
  for (final (why, set) in <(String, void Function(_Client))>[
    ('refuses the read too', (c) => c.readRefusals['heron'] = _prohibited),
    ('ended the session', (c) => c.readRefusals['heron'] = 'Invalid token'),
    ('answers with a 404', (c) => c.nullChatIds.add('heron')),
    ('does not answer', (c) => c.failChatIds.add('heron')),
  ]) {
    test('a change waits when the server $why, asks once a try, and holds up '
        'no other chat', () async {
      client.terminalWriteIds.add('heron');
      set(client);
      await change(title: const Value('Nests'));
      await change(id: 'egret', title: const Value('White ones'));
      client.chatFetchStarts.clear();

      await drainer.drain();
      await drainer.drain();

      check((await chat())!.title).equals('Nests');
      check(told).isEmpty();
      check(client.chatFetchStarts).deepEquals(['heron']);
      check(await queued()).deepEquals(['updateChat pending']);
      check((server.getChatById('egret')!)['title']).equals('White ones');

      client
        ..terminalWriteIds.clear()
        ..readRefusals.clear()
        ..nullChatIds.clear()
        ..failChatIds.clear();
      clock.now += 3600;
      await drainer.drain();
      check((server.getChatById('heron')!)['title']).equals('Nests');
      check(await queued()).isEmpty();
    });
  }
}
