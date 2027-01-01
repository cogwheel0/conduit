import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/services/chat_data_controls.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:drift/drift.dart'
    show
        ApplyInterceptor,
        QueryExecutor,
        QueryInterceptor,
        TransactionExecutor,
        Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'package:conduit_core/testing.dart';

/// Mutable epoch-seconds clock for deterministic backoff scheduling.
class FakeSyncClock implements SyncClock {
  FakeSyncClock(this.now);
  int now;
  @override
  int nowEpochSeconds() => now;
}

/// Recording [SyncApiClient] over [FakeOpenWebUiServer] exercising only the
/// write surface the drainer drives through [PushSync]. Pull reads throw —
/// the drainer never pulls.
class RecordingSyncApiClient with KeepsLeftOut implements SyncApiClient {
  RecordingSyncApiClient(this.server);
  final FakeOpenWebUiServer server;

  @override
  SyncApiClient? ownedBy(AppDatabase db) => this;
  final calls = <String>[], events = <String>[];

  /// chatIds whose next write throws the given error (transient unless a
  /// [SyncTerminalException]). Consumed once per failure scheduled.
  final Map<String, List<Object>> failuresByChat = <String, List<Object>>{};

  /// Records the wall-order in which createChat/updateChat/deleteChat STARTED
  /// (id as passed), to assert per-chat FIFO + pool interleave.
  final List<String> writeStarts = <String>[];
  int _active = 0;
  int maxConcurrent = 0;

  Object? _nextFailure(String chatId) {
    final list = failuresByChat[chatId];
    if (list == null || list.isEmpty) return null;
    return list.removeAt(0);
  }

  /// chatIds whose writes wait, once started, for the completer.
  final Map<String, Completer<void>> holds = <String, Completer<void>>{};

  /// Completed, and cleared, as the next write starts.
  Completer<void>? writeStarted;

  Future<T> _track<T>(String chatId, Future<T> Function() body) async {
    writeStarts.add(chatId);
    writeStarted?.complete();
    writeStarted = null;
    _active++;
    maxConcurrent = _active > maxConcurrent ? _active : maxConcurrent;
    try {
      await Future<void>.delayed(Duration.zero);
      await holds[chatId]?.future;
      final failure = _nextFailure(chatId);
      if (failure != null) throw failure;
      return await body();
    } finally {
      _active--;
    }
  }

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) {
    calls.add('createChat');
    final localId = chatBlob['__localId'] as String? ?? 'create';
    events.add('createChat:$localId');
    return _track(
      localId,
      () async => server.createChat(chatBlob, folderId: folderId),
    );
  }

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) {
    calls.add('updateChat:$id');
    events.add('updateChat:$id');
    return _track(id, () async => server.updateChat(id, fullBlob));
  }

  @override
  Future<List<String>> getChatTaskIds(String chatId) async =>
      server.getTaskIdsByChat(chatId);

  @override
  Future<void> stopChatTasks(String chatId) async =>
      server.stopTasksByChat(chatId);

  @override
  Future<String?> sessionUserId() async => FakeOpenWebUiServer.userId;

  @override
  Future<bool> deleteChat(String id) {
    calls.add('deleteChat:$id');
    events.add('deleteChat:$id');
    return _track(id, () async => server.deleteChat(id));
  }

  @override
  Future<void> deleteChatMessages(String chatId, List<String> messageIds) {
    for (final messageId in messageIds) {
      calls.add('deleteChatMessage:$chatId/$messageId');
      events.add('deleteChatMessage:$chatId/$messageId');
    }
    return _track(chatId, () async {
      for (final messageId in messageIds) {
        server.deleteChatMessage(chatId, messageId);
      }
    });
  }

  @override
  Future<bool> getChatPinned(String id) async => false;
  @override
  Future<Map<String, dynamic>?> togglePin(String id) async => null;
  // Note write surface: the chat-op drainer tests never drive note kinds, so
  // these are unreachable here.
  @override
  Future<(List<Map<String, dynamic>>, bool)> getNoteListRaw({int? page}) =>
      throw UnsupportedError('notes not exercised by chat-op drainer tests');
  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) =>
      throw UnsupportedError('notes');
  @override
  Future<Map<String, dynamic>> createNote({
    required String title,
    required Map<String, dynamic> data,
    Map<String, dynamic>? meta,
  }) => throw UnsupportedError('notes');
  @override
  Future<Map<String, dynamic>?> updateNote(
    String id,
    Map<String, dynamic> patch,
  ) => throw UnsupportedError('notes');
  @override
  Future<bool> deleteNote(String id) => throw UnsupportedError('notes');
  @override
  Future<Map<String, dynamic>?> togglePinNote(String id) =>
      throw UnsupportedError('notes');
  @override
  Future<Map<String, dynamic>?> toggleArchive(String id) async => null;
  @override
  Future<Map<String, dynamic>?> moveChatToFolder(_, _) async => null;

  // ---- unused pull / folder surface ----
  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) async =>
      throw UnimplementedError();
  @override
  bool get pagesChatsAsKnown => false;
  @override
  Future<List<Map<String, dynamic>>> getArchivedChatListPage(int page) async =>
      throw UnimplementedError();
  @override
  Future<Set<String>> getPinnedChatIds() async => throw UnimplementedError();
  @override
  Future<Set<String>> getPinnedNoteIds() async => throw UnimplementedError();
  @override
  Future<int?> getArchivedChatCount() async => throw UnimplementedError();
  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async =>
      throw UnimplementedError();
  @override
  Future<bool> probeChatExists(String id) async => throw UnimplementedError();
  @override
  Future<(List<Map<String, dynamic>>, bool)> getFoldersRaw() async =>
      throw UnimplementedError();
  @override
  Future<Map<String, dynamic>> createFolder({
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    calls.add('createFolder');
    events.add('createFolder:$name');
    await Future<void>.delayed(Duration.zero);
    return server.createFolder(
      name: name,
      parentId: parentId,
      data: data,
      meta: meta,
    );
  }

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    calls.add('updateFolder:$id');
    events.add('updateFolder:$id');
    await Future<void>.delayed(Duration.zero);
    final exists = server.getFolders().any((folder) => folder['id'] == id);
    if (!exists) return null;
    server.updateFolder(id, name: name, data: data, meta: meta);
    return server.getFolders().firstWhere((folder) => folder['id'] == id);
  }

  @override
  Future<bool> updateFolderParent(String id, String? parentId) async {
    calls.add('updateFolderParent:$id');
    events.add('updateFolderParent:$id');
    await Future<void>.delayed(Duration.zero);
    final exists = server.getFolders().any((folder) => folder['id'] == id);
    if (!exists) return false;
    server.updateFolderParent(id, parentId);
    return true;
  }

  @override
  Future<bool> updateFolderExpanded(String id, bool isExpanded) async {
    calls.add('updateFolderExpanded:$id');
    events.add('updateFolderExpanded:$id');
    await Future<void>.delayed(Duration.zero);
    final exists = server.getFolders().any((folder) => folder['id'] == id);
    if (!exists) return false;
    server.updateFolderExpanded(id, isExpanded);
    return true;
  }

  @override
  Future<bool> deleteFolder(String id, {bool deleteContents = false}) async {
    calls.add('deleteFolder:$id');
    events.add('deleteFolder:$id');
    await Future<void>.delayed(Duration.zero);
    return server.deleteFolder(id, deleteContents: deleteContents);
  }
}

/// Programmable completion seam: counts runs per chat and can fail a fixed
/// number of times.
class FakeCompletionRunner implements RequestCompletionRunner {
  int runs = 0;
  final List<String> ranChats = <String>[];
  List<String>? events;

  /// Number of times [run] should throw before succeeding (per the whole
  /// runner, not per chat — tests use a single completion op).
  int failuresRemaining = 0;
  Object error = StateError('completion boom');

  /// Runs inside each attempt, before it fails or succeeds.
  Future<void> Function(Map<String, dynamic> payload)? onRun;

  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) async {
    runs++;
    ranChats.add(chatId);
    events?.add('completion:$chatId');
    await Future<void>.delayed(Duration.zero);
    await onRun?.call(payload);
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw error;
    }
  }
}

void main() {
  late AppDatabase db;
  late OutboxDao dao;
  late FakeOpenWebUiServer server;
  late RecordingSyncApiClient client;
  late ConversationLocks chatLocks;
  late FolderLocks folderLocks;
  late NoteLocks noteLocks;
  late IdRemapper remapper;
  late PushSync push;
  late FakeSyncClock clock;
  late FakeCompletionRunner completion;
  late _EmptyClaimWatch claims;
  var online = true;

  setUp(() {
    claims = _EmptyClaimWatch();
    db = AppDatabase(NativeDatabase.memory().interceptWith(claims));
    dao = db.outboxDao;
    server = FakeOpenWebUiServer();
    client = RecordingSyncApiClient(server);
    chatLocks = ConversationLocks();
    folderLocks = FolderLocks();
    noteLocks = NoteLocks();
    clock = FakeSyncClock(1000);
    remapper = IdRemapper(db);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: chatLocks,
      folderLocks: folderLocks,
      clock: clock,
      remapper: remapper,
    );
    completion = FakeCompletionRunner();
    completion.events = client.events;
    online = true;
  });

  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  OutboxDrainer buildDrainer({
    Backoff? backoff,
    TerminalErrorClassifier? terminal,
    List<SyncEntityAdapter>? adapters,
    Future<void> Function()? testGate,
  }) {
    return OutboxDrainer(
      db: db,
      clock: clock,
      backoff: backoff ?? Backoff(jitter: () => 0.0),
      isOnline: () => online,
      completion: completion,
      terminalClassifier: terminal,
      testGate: testGate,
      adapters:
          adapters ??
          [
            ChatAdapter(
              pull: PullSync(
                client: client,
                db: db,
                locks: chatLocks,
                remapper: remapper,
              ),
              push: push,
            ),
            NoteAdapter(
              pull: NotePullSync(
                client: client,
                db: db,
                locks: noteLocks,
                remapper: remapper,
              ),
              push: NotePushSync(
                client: client,
                db: db,
                noteLocks: noteLocks,
                remapper: remapper,
              ),
            ),
          ],
    );
  }

  Future<void> seedServerChat(String id) async {
    await db.chatsDao.upsertServerChat(rows: _serverChatRows(id));
  }

  Future<int> enqueue({
    required OutboxKind kind,
    String? chatId,
    Map<String, dynamic> payload = const {},
    String? contentHash,
  }) => db.transaction(
    () => dao.enqueue(
      kind: kind,
      chatId: chatId,
      // An update that names nothing sends nothing.
      payload: {if (kind == .updateChat) 'branchEdit': true, ...payload},
      contentHash: contentHash,
    ),
  );

  group('drain dispatch', () {
    // Pushed, then removed; with the test gate held, nothing is claimed or
    // sent until it opens.
    for (final held in <bool>[false, true]) {
      test('updateChat op pushes then is removed'
          '${held ? ', once its test gate opens' : ''}', () async {
        await seedServerChat('c1');
        await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
        final gate = Completer<void>();
        final entered = Completer<void>();

        final draining = buildDrainer(
          testGate: held
              ? () {
                  entered.complete();
                  return gate.future;
                }
              : null,
        ).drain();
        if (held) {
          // The drain is at the gate. The turns after that are not a wait
          // for anything: they are room for a drain that did not stop there
          // to send.
          await entered.future;
          await pumpEventQueue();
          check(client.calls).isEmpty();
          check(
            (await dao.pendingForChat('c1')).map((op) => op.status),
          ).deepEquals(['pending']);
          gate.complete();
        }
        await draining;

        check(client.calls).contains('updateChat:c1');
        check(await dao.pendingForChat('c1')).isEmpty();
      });
    }

    test('deleteChat op deletes server-side and removes the op', () async {
      await seedServerChat('c1');
      server.seedChat(
        id: 'c1',
        blob: const {'title': 'x'},
        createdAt: 1,
        updatedAt: 1,
      );
      await enqueue(kind: OutboxKind.deleteChat, chatId: 'c1');

      await buildDrainer().drain();

      check(server.getChatById('c1')).isNull();
      check(await dao.pendingForChat('c1')).isEmpty();
    });

    test(
      'malformed note op without a noteId parks instead of disappearing',
      () async {
        final seq = await enqueue(
          kind: OutboxKind.noteUpdate,
          payload: {'title': 'orphan'},
        );

        await buildDrainer().drain();

        final row = await (db.select(
          db.outboxOps,
        )..where((t) => t.seq.equals(seq))).getSingle();
        check(row.status).equals(OutboxStatus.failed);
        check(row.attempts).equals(1);
        check(row.lastError!).contains('missing noteId');
        check(client.calls).isEmpty();
      },
    );

    test(
      'kind with no owning adapter parks without being marked done',
      () async {
        await seedServerChat('c1');
        final seq = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');

        await buildDrainer(adapters: const []).drain();

        final row = await (db.select(
          db.outboxOps,
        )..where((t) => t.seq.equals(seq))).getSingle();
        check(row.status).equals(OutboxStatus.failed);
        check(row.lastError!).contains('no adapter for updateChat');
        check(client.calls).isEmpty();
      },
    );

    test(
      'folderUpsert uses remapped op chatId over stale payload folderId',
      () async {
        const localId = 'local:folder';
        const serverId = 'server-folder';
        server.seedFolderRaw({
          'id': serverId,
          'name': 'Old',
          'parent_id': null,
          'created_at': 1,
          'updated_at': 1,
        });
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: serverId,
                name: 'Renamed',
                createdAt: 1,
                updatedAt: 2,
                serverUpdatedAt: const Value(1),
                dirty: const Value(true),
              ),
            );
        await enqueue(
          kind: OutboxKind.folderUpsert,
          chatId: serverId,
          payload: {
            'folderId': localId,
            'createIfAbsent': false,
            'name': 'Renamed',
          },
        );

        await buildDrainer().drain();

        check(client.calls).contains('updateFolder:$serverId');
        check(client.calls)
            .not((calls) => calls.contains('updateFolder:$localId'));
        check(server.getFolders().single['name']).equals('Renamed');
        check((await db.foldersDao.getFolder(serverId))!.dirty).isFalse();
        check(await dao.pendingForChat(serverId)).isEmpty();
      },
    );

    test(
      'folderDelete uses remapped op chatId over stale payload folderId',
      () async {
        const localId = 'local:folder';
        const serverId = 'server-folder';
        server.seedFolderRaw({
          'id': serverId,
          'name': 'Delete Me',
          'parent_id': null,
          'created_at': 1,
          'updated_at': 1,
        });
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: serverId,
                name: 'Delete Me',
                createdAt: 1,
                updatedAt: 2,
                serverUpdatedAt: const Value(1),
                dirty: const Value(true),
                deleted: const Value(true),
              ),
            );
        await enqueue(
          kind: OutboxKind.folderDelete,
          chatId: serverId,
          payload: {'folderId': localId},
        );

        await buildDrainer().drain();

        check(client.calls).contains('deleteFolder:$serverId');
        check(client.calls)
            .not((calls) => calls.contains('deleteFolder:$localId'));
        check(server.getFolders()).isEmpty();
        check(await db.foldersDao.getFolder(serverId)).isNull();
        check(await dao.pendingForChat(serverId)).isEmpty();
      },
    );
  });

  group('per-chat FIFO + pool of 2', () {
    test('a chat\'s ops run strictly in seq order', () async {
      await seedServerChat('c1');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: const RequestCompletionPayload(
          assistantMessageId: 'a1',
          model: 'm',
        ).toJson(),
      );

      await buildDrainer().drain();
      check(client.events).deepEquals(['updateChat:c1', 'completion:c1']);
      check(await dao.pendingForChat('c1')).isEmpty();
    });

    test('two independent chats run concurrently (pool of 2)', () async {
      await seedServerChat('cA');
      await seedServerChat('cB');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'cA');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'cB');

      await buildDrainer().drain();

      check(client.maxConcurrent).equals(2);
      check(await dao.pendingForChat('cA')).isEmpty();
      check(await dao.pendingForChat('cB')).isEmpty();
    });

    test('pool of 2 caps concurrency even with 3 ready chats', () async {
      await seedServerChat('c1');
      await seedServerChat('c2');
      await seedServerChat('c3');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c2');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c3');

      await buildDrainer().drain();
      // pool of 2 caps concurrency at 2 even with 3 ready chats.
      check(client.maxConcurrent).isLessOrEqual(2);
      check(client.maxConcurrent).equals(2);
    });
  });

  group('requestCompletion parking (N=5)', () {
    test('parks after exactly 5 failed attempts', () async {
      await seedServerChat('c1');
      completion.failuresRemaining = 100; // always fail
      final seq = await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: {
          'assistantMessageId': 'a1',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      final drainer = buildDrainer();

      // Each drain pass runs the op once (then it backs off to nextAttemptAt).
      // Advance the clock past the backoff each pass so it is re-claimable.
      for (var i = 0; i < 5; i++) {
        await drainer.drain();
        clock.now += 10000; // jump well past any backoff window
      }

      check(completion.runs).equals(5);
      // Op is parked, not pending.
      check(await dao.pendingForChat('c1')).isEmpty();
      final parked = await dao.watchParkedForChat('c1').first;
      check(parked).length.equals(1);
      check(parked.single.seq).equals(seq);
      check(parked.single.attempts).equals(5);
    });

    test(
      'a parked op is no longer claimed; requeue re-arms a fresh N=5',
      () async {
        await seedServerChat('c1');
        completion.failuresRemaining = 100;
        final seq = await enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c1',
          payload: {
            'assistantMessageId': 'a1',
            'model': 'm',
            'toolIds': <String>[],
          },
        );
        final drainer = buildDrainer();
        for (var i = 0; i < 5; i++) {
          await drainer.drain();
          clock.now += 10000;
        }
        check(completion.runs).equals(5);

        // Parked: another drain does nothing.
        await drainer.drain();
        check(completion.runs).equals(5);

        // Manual retry: fresh N=5 budget.
        await dao.requeueParked(seq, nowEpochSeconds: clock.now);
        for (var i = 0; i < 5; i++) {
          await drainer.drain();
          clock.now += 10000;
        }
        check(completion.runs).equals(10);
      },
    );

    for (final (cause, error, attemptsBefore) in <(String, Object, int)>[
      (
        'a terminal error',
        const SyncTerminalException(statusCode: 403, message: 'refused'),
        0,
      ),
      ('the error of its last attempt', StateError('completion boom'), 4),
    ]) {
      test('a stopped op whose settlement fails once is retried, never parked '
          'behind $cause, and the chat\'s next op then runs', () async {
        await seedServerChat('c1');
        final seq = await enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'c1',
          payload: const RequestCompletionPayload(
            assistantMessageId: 'a1',
            model: 'm',
          ).toJson(),
        );
        await (db.update(db.outboxOps)..where((t) => t.seq.equals(seq))).write(
          OutboxOpsCompanion(attempts: Value(attemptsBefore)),
        );
        await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
        completion
          ..failuresRemaining = 2
          ..onRun = (payload) async {
            if (completion.runs == 1) {
              // Stopped while its attempt runs, which then fails.
              await db.chatsDao.cancelPendingCompletion('c1');
              completion.error = error;
            } else {
              check(payload['stopped']).equals(true);
              completion.error = StateError('the stopped answer not written');
            }
          };
        final drainer = buildDrainer();

        await drainer.drain();

        check(await dao.watchParkedForChat('c1').first).isEmpty();
        check(await dao.opBySeq(seq))
            .isNotNull()
            .has((op) => op.attempts, 'attempts')
            .equals(attemptsBefore);
        check(client.calls).isEmpty();

        clock.now += 10;
        await drainer.drain();

        check(completion.runs).equals(3);
        check(await dao.opBySeq(seq)).isNull();
        check(client.calls).deepEquals(['updateChat:c1']);
      });
    }

    test(
      'malformed requestCompletion without chatId parks immediately',
      () async {
        final seq = await db
            .into(db.outboxOps)
            .insert(
              OutboxOpsCompanion.insert(
                kind: OutboxKind.requestCompletion.name,
                payload: const Value(
                  '{"assistantMessageId":"a1","model":"m","toolIds":[]}',
                ),
              ),
            );
        final drainer = buildDrainer();

        await drainer.drain();

        check(completion.runs).equals(0);
        final row = await (db.select(
          db.outboxOps,
        )..where((t) => t.seq.equals(seq))).getSingle();
        check(row.status).equals(OutboxStatus.failed);
        check(row.attempts).equals(1);
        check(row.lastError!)
            .contains('malformed requestCompletion op: missing chatId');
      },
    );
  });

  group('backoff scheduling honored', () {
    test(
      'a transient failure schedules nextAttemptAt and is skipped early',
      () async {
        await seedServerChat('c1');
        await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
        client.failuresByChat['c1'] = [StateError('transient')];
        // base 2000ms, jitter ~1.0 -> ~2s delay -> nextAttemptAt = now + 2.
        final drainer = buildDrainer(backoff: Backoff(jitter: () => 0.999999));

        await drainer.drain();
        final afterFail = await dao.pendingForChat('c1');
        check(afterFail.single.attempts).equals(1);
        check(afterFail.single.status).equals('pending');
        // delay window for attempt 0 is [0,2000) -> 1999ms -> ceil(1.999)=2s.
        check(afterFail.single.nextAttemptAt).equals(clock.now + 2);

        // Before the backoff elapses, the op is not claimed (no new write).
        final callsBefore = client.calls.length;
        await drainer.drain();
        check(client.calls.length).equals(callsBefore);

        // After the backoff window, it succeeds and is removed.
        clock.now += 2;
        await drainer.drain();
        check(await dao.pendingForChat('c1')).isEmpty();
      },
    );

    test('connectivity regained resets backoff to now and drains', () async {
      await seedServerChat('c1');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      client.failuresByChat['c1'] = [StateError('transient')];
      final drainer = buildDrainer(backoff: Backoff(jitter: () => 0.999999));

      await drainer.drain();
      check((await dao.pendingForChat('c1')).single.nextAttemptAt)
          .equals(clock.now + 2);

      // Regain connectivity WITHOUT advancing the clock: backoff is reset to
      // now so the op runs immediately and (no more failures) completes.
      await drainer.onConnectivityRegained();
      check(await dao.pendingForChat('c1')).isEmpty();
    });
  });

  group('a message the server must delete', () {
    // The empty answer of a question Open WebUI holds behind a running reply:
    // the server answers the question only once nothing answers it, so its
    // delete is tried again until it lands, and the completion never is.
    test(
      'a delete that fails is tried again until the message is gone',
      () async {
        await seedServerChat('c1');
        server.seedChat(
          id: 'c1',
          blob: const {
            'title': 'x',
            'history': {
              'currentId': 'a1',
              'messages': {
                'u1': {
                  'id': 'u1',
                  'role': 'user',
                  'content': 'Is the kettle on?',
                  'childrenIds': ['a1'],
                  'meta': {'status': 'pending'},
                },
                'a1': {
                  'id': 'a1',
                  'parentId': 'u1',
                  'role': 'assistant',
                  'content': '',
                  'childrenIds': <String>[],
                },
              },
            },
          },
          createdAt: 1,
          updatedAt: 1,
        );
        await enqueue(
          kind: OutboxKind.deleteMessages,
          chatId: 'c1',
          payload: {
            kDeleteMessagesIdsKey: ['a1'],
          },
        );
        client.failuresByChat['c1'] = [StateError('transient')];
        final drainer = buildDrainer(backoff: Backoff(jitter: () => 0.999999));
        final pushes = db.chatsDao.pushVersion('c1');

        await drainer.drain();
        final waiting = (await dao.pendingForChat('c1')).single;
        check(waiting.attempts).equals(1);
        check(waiting.nextAttemptAt).equals(clock.now + 2);
        check(db.chatsDao.pushVersion('c1')).equals(pushes);

        clock.now += 2;
        await drainer.drain();

        check(await dao.pendingForChat('c1')).isEmpty();
        // Landed as a push does: a copy of the chat read before it still has
        // the answer, and a pull stores nothing of it.
        check(db.chatsDao.pushVersion('c1')).equals(pushes + 1);
        final history =
            (server.getChatById('c1')!['chat'] as Map)['history'] as Map;
        check((history['messages'] as Map).keys.toList()).deepEquals(['u1']);
        check(((history['messages'] as Map)['u1'] as Map)['childrenIds'])
            .isA<List>()
            .isEmpty();
        check(client.calls)
            .deepEquals(['deleteChatMessage:c1/a1', 'deleteChatMessage:c1/a1']);
        check(completion.runs).equals(0);
      },
    );

    test('one parked on a refusal holds up no later work', () async {
      await seedServerChat('c1');
      final delete = await enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: 'c1',
        payload: {
          kDeleteMessagesIdsKey: ['a1'],
        },
      );
      await dao.markParked(delete, error: 'deleteChatMessages forbidden');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');

      await buildDrainer().drain();

      check(client.calls).deepEquals(['updateChat:c1']);
      check(await dao.pendingForChat('c1')).isEmpty();
      check((await dao.opBySeq(delete))!.status).equals(OutboxStatus.failed);
    });

    test('one re-armed once the workers ran out of work is sent by that '
        'drain', () async {
      final delete = await enqueue(
        kind: OutboxKind.deleteMessages,
        chatId: 'c1',
        payload: {
          kDeleteMessagesIdsKey: ['a1'],
        },
      );
      await dao.markParked(delete, error: 'deleteChatMessages forbidden');
      final recovery = _GatedRecovery(dao, delete);
      var emptyClaims = 0;
      // Both workers' claims found nothing: the re-arm requeues the delete
      // and ends before the claim that found nothing last returns.
      claims.onEmptyClaim = () async {
        if (++emptyClaims != OutboxDrainer.kPoolSize) return;
        recovery.gate.complete();
        await recovery.rearmed.future;
      };
      final drainer = buildDrainer(
        adapters: [
          ChatAdapter(
            pull: PullSync(
              client: client,
              db: db,
              locks: chatLocks,
              remapper: remapper,
            ),
            push: push,
          ),
          recovery,
        ],
      );

      await drainer.drain();

      check(client.calls).deepEquals(['deleteChatMessage:c1/a1']);
      check(await dao.opBySeq(delete)).isNull();
    });
  });

  // CodeRabbit 4651804341.
  test('a drain whose worker fails ends only once the re-arm it started '
      'has', () async {
    final delete = await enqueue(
      kind: OutboxKind.deleteMessages,
      chatId: 'c1',
      payload: {
        kDeleteMessagesIdsKey: ['a1'],
      },
    );
    await dao.markParked(delete, error: 'deleteChatMessages forbidden');
    final recovery = _GatedRecovery(dao, delete);
    final ended = <String>[];
    unawaited(recovery.rearmed.future.then((_) => ended.add('re-arm')));
    var emptyClaims = 0;
    claims.onEmptyClaim = () async {
      // Each worker's claim fails. The re-arm goes on once the work of that
      // turn is done, by when a drain that does not wait for it has ended.
      if (++emptyClaims == OutboxDrainer.kPoolSize) {
        Timer.run(recovery.gate.complete);
      }
      throw StateError('claim failed');
    };
    final drainer = buildDrainer(adapters: [recovery]);

    await check(drainer.drain()).throws();
    ended.add('drain');
    await recovery.rearmed.future;

    check(ended).deepEquals(['re-arm', 'drain']);
  });

  group('parked ops whose check could not tell', () {
    test('are checked again by a drain asked for once that is due, while one '
        'that began before then runs', () async {
      final recovery = _UndecidedOnce();
      final drainer = buildDrainer(adapters: [recovery]);
      // The first drain's re-arm could not tell: it is checked again later.
      await drainer.drain();
      check(recovery.checks).equals(1);

      var asked = false;
      claims.onEmptyClaim = () async {
        if (asked) return;
        asked = true;
        clock.now += 3600;
        unawaited(drainer.drain());
      };
      await drainer.drain();

      check(asked).isTrue();
      check(recovery.checks).equals(2);
    });

    test('are checked by a drain asked for while a re-arm runs once it ends, '
        'when one parked meanwhile', () async {
      await seedServerChat('c1');
      final update = await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      client.failuresByChat['c1'] = [
        const SyncTerminalException(
          statusCode: 403,
          message: 'ownership unknown',
          mayRecover: true,
        ),
      ];
      final recovery = _GatedChecks();
      final drainer = buildDrainer(
        adapters: [
          ChatAdapter(
            pull: PullSync(
              client: client,
              db: db,
              locks: chatLocks,
              remapper: remapper,
            ),
            push: push,
          ),
          recovery,
        ],
      );
      var emptyClaims = 0;
      claims.onEmptyClaim = () async {
        switch (++emptyClaims) {
          // The update parked while the first drain's re-arm waits, and its
          // recheck is due by the drain asked for then.
          case OutboxDrainer.kPoolSize:
            clock.now += 3600;
            unawaited(drainer.drain());
          case const (OutboxDrainer.kPoolSize + 1):
            recovery.gate.complete();
        }
      };

      await drainer.drain();

      check((await dao.opBySeq(update))!.status).equals(OutboxStatus.failed);
      check(recovery.checks).equals(2);
    });
  });

  group('offline handling', () {
    test('sync op offline never parks; retries with short backoff', () async {
      await seedServerChat('c1');
      online = false;
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      final drainer = buildDrainer();

      await drainer.drain();
      final pending = await dao.pendingForChat('c1');
      check(pending.single.status).equals('pending');
      // Offline is a no-op, not a real send attempt: it must NOT bump attempts
      // (so it cannot burn the requestCompletion N=5 budget — §7.2, Finding 7).
      check(pending.single.attempts).equals(0);
      check(pending.single.lastError).equals('offline');
      // No server write happened.
      check(client.calls).isEmpty();

      // Back online + due: it runs.
      online = true;
      clock.now += 10;
      await drainer.drain();
      check(await dao.pendingForChat('c1')).isEmpty();
    });

    test('requestCompletion offline does NOT count toward N=5', () async {
      await seedServerChat('c1');
      online = false;
      await enqueue(
        kind: OutboxKind.requestCompletion,
        chatId: 'c1',
        payload: {
          'assistantMessageId': 'a1',
          'model': 'm',
          'toolIds': <String>[],
        },
      );
      final drainer = buildDrainer();
      for (var i = 0; i < 8; i++) {
        await drainer.drain();
        clock.now += 100;
      }
      // Never ran (offline) and never parked.
      check(completion.runs).equals(0);
      check(await dao.watchParkedForChat('c1').first).isEmpty();
      check((await dao.pendingForChat('c1')).single.status).equals('pending');
    });
  });

  group('terminal server errors', () {
    // Open WebUI answers 401 on a note or folder route when the session has
    // ended; on a chat route also for a chat that is gone.
    for (final (kind, answer, outcome) in [
      for (final kind in [
        OutboxKind.noteCreate,
        OutboxKind.noteUpdate,
        OutboxKind.noteDelete,
        OutboxKind.notePin,
        OutboxKind.folderUpsert,
        OutboxKind.folderDelete,
      ]) ...[
        (kind, 401, 'waits for the next drain'),
        (kind, 403, 'is parked'),
        (kind, 500, 'is retried after its backoff'),
      ],
      for (final kind in [
        OutboxKind.createChat,
        OutboxKind.updateChat,
        OutboxKind.deleteChat,
      ])
        (kind, 401, 'is parked'),
    ]) {
      test('${kind.name} answered $answer $outcome', () async {
        final seq = await db
            .into(db.outboxOps)
            .insert(
              OutboxOpsCompanion.insert(
                kind: kind.name,
                chatId: const Value('item-1'),
              ),
            );
        final push = _ScriptedPush({
          'item-1': answer == 500
              ? StateError('server error')
              : SyncTerminalException(statusCode: answer, message: 'refused'),
        });
        final drainer = buildDrainer(adapters: [push]);

        await drainer.drain();

        check(push.pushes).length.equals(1);
        final row = (await dao.opBySeq(seq))!;
        switch (outcome) {
          case 'waits for the next drain':
            check(row.status).equals(OutboxStatus.pending);
            check(row.attempts).equals(0);
            await drainer.drain();
            check(push.pushes).length.equals(2);
            check(await dao.opBySeq(seq)).isNull();
          case 'is parked':
            check(row.status).equals(OutboxStatus.failed);
          default:
            check(row.status).equals(OutboxStatus.pending);
            check(row.attempts).equals(1);
            check(row.nextAttemptAt!).isGreaterThan(clock.now);
        }
      });
    }

    test('a note that met an ended session holds only itself for the rest '
        'of the drain', () async {
      Future<int> insert(OutboxKind kind, String id) => db
          .into(db.outboxOps)
          .insert(
            OutboxOpsCompanion.insert(kind: kind.name, chatId: Value(id)),
          );
      await insert(OutboxKind.noteUpdate, 'note-1');
      await insert(OutboxKind.notePin, 'note-1');
      await insert(OutboxKind.noteUpdate, 'note-2');
      final push = _ScriptedPush({
        'note-1': const SyncTerminalException(
          statusCode: 401,
          message: 'refused',
        ),
      });
      final drainer = buildDrainer(adapters: [push]);

      await drainer.drain();

      check(push.pushes)
          .unorderedEquals(['noteUpdate:note-1', 'noteUpdate:note-2']);
      await drainer.drain();
      check(push.pushes.skip(2))
          .deepEquals(['noteUpdate:note-1', 'notePin:note-1']);
      check(await (db.select(db.outboxOps)).get()).isEmpty();
    });

    test('deleteChat 404 is treated as success (markDone)', () async {
      await seedServerChat('c1');
      // No server-side chat ⇒ deleteChat returns false; PushSync treats false
      // as already-gone success, so the op completes without a terminal park.
      await enqueue(kind: OutboxKind.deleteChat, chatId: 'c1');
      final drainer = buildDrainer();
      await drainer.drain();
      check(await dao.pendingForChat('c1')).isEmpty();
      check(await dao.watchParkedForChat('c1').first).isEmpty();
    });

    test('malformed folderDelete payload parks without retrying', () async {
      final seq = await db
          .into(db.outboxOps)
          .insert(
            OutboxOpsCompanion.insert(
              kind: OutboxKind.folderDelete.name,
              payload: const Value('{}'),
            ),
          );
      final drainer = buildDrainer();

      await drainer.drain();

      final row = await (db.select(
        db.outboxOps,
      )..where((t) => t.seq.equals(seq))).getSingle();
      check(row.status).equals(OutboxStatus.failed);
      check(row.lastError!).contains('malformed folderDelete payload');
    });
  });

  group('single-flight', () {
    test('overlapping drains collapse to one queued rerun', () async {
      await seedServerChat('cA');
      await seedServerChat('cB');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'cA');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'cB');
      final drainer = buildDrainer();

      // Fire two drains without awaiting the first; the second must collapse.
      final f1 = drainer.drain();
      final f2 = drainer.drain();
      await Future.wait([f1, f2]);

      check(await dao.pendingForChat('cA')).isEmpty();
      check(await dao.pendingForChat('cB')).isEmpty();
    });
  });

  // The connection coming back resets the backoff of every op waiting to go.
  // One whose attempt is under way then is not waiting: if that attempt
  // fails, it goes once more at once, as the others do, and nobody waits
  // for the running drain to see to it.
  group('an attempt under way as the connection comes back', () {
    /// Holds c1's update at the server, fails it with [errors] in turn, and
    /// reports the connection back while it is held.
    Future<void> regainedWhileHeld(
      OutboxDrainer drainer,
      List<Object> errors,
    ) async {
      await seedServerChat('c1');
      await enqueue(kind: OutboxKind.updateChat, chatId: 'c1');
      client.failuresByChat['c1'] = errors;
      final held = client.holds['c1'] = Completer<void>();
      final started = client.writeStarted = Completer<void>();
      final draining = drainer.drain();
      await started.future;
      check(client.writeStarts).deepEquals(['c1']);

      final regained = drainer.onConnectivityRegained();
      check(drainer.isDraining).isTrue();
      held.complete();
      client.holds.remove('c1');
      await Future.wait([draining, regained]);
    }

    for (final (outcome, error) in <(String, Object)>[
      ('fails', StateError('not yet')),
      ('is put off', _PutOff()),
    ]) {
      test('goes again in that drain when it $outcome', () async {
        final drainer = buildDrainer();
        await regainedWhileHeld(drainer, [error]);

        check(client.writeStarts).deepEquals(['c1', 'c1']);
        check(await dao.pendingForChat('c1')).isEmpty();
      });
    }

    test('goes again once only, then waits out its backoff', () async {
      final drainer = buildDrainer();
      await regainedWhileHeld(drainer, [
        StateError('not yet'),
        StateError('still not'),
      ]);

      check(client.writeStarts).deepEquals(['c1', 'c1']);
      final op = (await dao.pendingForChat('c1')).single;
      check(op.attempts).equals(2);
      check(op.nextAttemptAt).isNotNull().isGreaterThan(clock.now);
    });

    test('is parked, not tried again, when refused for good', () async {
      final drainer = buildDrainer();
      await regainedWhileHeld(drainer, [
        const SyncTerminalException(statusCode: 403, message: 'forbidden'),
      ]);

      check(client.writeStarts).deepEquals(['c1']);
      check(await dao.pendingForChat('c1')).isEmpty();
      final parked = await (db.select(
        db.outboxOps,
      )..where((t) => t.chatId.equals('c1'))).get();
      check(parked.single.status).equals(OutboxStatus.failed);
    });
  });

  group('an account-wide delete', () {
    ChatDataControlsService deleteAllService(_DeleteAllApi api) =>
        ChatDataControlsService(
          database: db,
          locks: chatLocks,
          api: api,
          accountId: 'me',
          ownerIsCurrent: () => true,
          activeChatIds: () => const <String>{},
          nowEpochSeconds: () => clock.nowEpochSeconds(),
        );

    test('stops an admitted update from being pushed, keeps device-only work '
        'and lets the next drain recreate nothing', () async {
      await seedServerChat('c1');
      await db.chatsDao.updateEnvelopeWithOutbox(
        'c1',
        title: const Value('edited offline'),
        enqueue: true,
      );
      final rows = _serverChatRows('local:abc');
      await db.chatsDao.insertLocalChatWithCreateOp(
        chat: rows.chat,
        messages: rows.messages,
        blobRows: rows,
        contentHash: 'hash',
      );
      final api = _DeleteAllApi();
      final deleting = deleteAllService(api).deleteAll(
        discardUnsyncedWork: true,
        knownLocalOnlyChatIds: {'local:abc'},
      );
      await api.requestSent.future;

      // The drain starts while the server is deleting: its workers claim the
      // queued update and the queued create, then have to wait.
      final draining = buildDrainer().drain();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      check(client.calls).isEmpty();

      api.reply.complete(true);
      await Future.wait([deleting, draining]);

      // The update for the deleted chat never reached the server, and the chat
      // is not back. The chat that existed only on the device was created
      // afterwards: it is new work, not something the delete covered.
      check(client.calls).not((it) => it.contains('updateChat:c1'));
      check(client.calls).contains('createChat');
      check(await db.chatsDao.getChat('c1')).isNull();
      check(server.getChatById('c1')).isNull();
      final remaining = (await db.select(db.chats).get()).map((c) => c.id);
      check(remaining).length.equals(1);
      check(remaining.single).not((it) => it.startsWith('local:'));
      check(await db.select(db.outboxOps).get()).isEmpty();

      // A later drain and a later pull find nothing to bring c1 back.
      client.calls.clear();
      await buildDrainer().drain();
      check(client.calls).isEmpty();
      check(await db.chatsDao.getChat('c1')).isNull();
    });
  });
}

/// Runs [onEmptyClaim] once a drainer's claim that found nothing to run has
/// committed, before that claim returns, but outside its ending transaction.
final class _EmptyClaimWatch extends QueryInterceptor {
  Future<void> Function()? onEmptyClaim;
  final _empty = <TransactionExecutor>{}, _zone = Zone.current;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (rows.isEmpty &&
        executor is TransactionExecutor &&
        statement.contains('"next_attempt_at" <=')) {
      _empty.add(executor);
    }
    return rows;
  }

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    await inner.send();
    if (_empty.remove(inner)) await _zone.run(() async => onEmptyClaim?.call());
  }
}

/// Recovery that re-arms parked op [seq] once [gate] opens, and owns no kind.
final class _GatedRecovery implements SyncEntityAdapter, ParkedOpRecovery {
  _GatedRecovery(this.dao, this.seq);

  final OutboxDao dao;
  final int seq;
  final gate = Completer<void>();
  final rearmed = Completer<void>();

  @override
  Future<bool> rearmRecoverable({required int nowEpochSeconds}) async {
    await gate.future;
    try {
      await dao.requeueParked(seq, nowEpochSeconds: nowEpochSeconds);
    } catch (error, stackTrace) {
      // The claim waiting on it reports the failure instead of timing out.
      rearmed.completeError(error, stackTrace);
      rethrow;
    }
    rearmed.complete();
    return false;
  }

  @override
  bool ownsKind(OutboxKind kind) => false;

  @override
  String get watermarkKey => throw UnimplementedError();
  @override
  int get pullOverlap => throw UnimplementedError();
  @override
  Future<List<SyncListItem>> getListPage(int page) =>
      throw UnimplementedError();
  @override
  int get listPageSize => throw UnimplementedError();
  @override
  bool get listEnvelopeIsFullRaw => throw UnimplementedError();
  @override
  Future<Map<String, dynamic>?> fetchRaw(String id) =>
      throw UnimplementedError();
  @override
  Future<bool> mergeServer(Map<String, dynamic> raw) =>
      throw UnimplementedError();
  @override
  Future<void> pushOp(OutboxOp op) => throw UnimplementedError();
}

/// Recovery whose first check could not tell, and whose later ones re-arm
/// nothing; it owns no kind.
final class _UndecidedOnce implements SyncEntityAdapter, ParkedOpRecovery {
  int checks = 0;

  @override
  Future<bool> rearmRecoverable({required int nowEpochSeconds}) async =>
      ++checks == 1;

  @override
  bool ownsKind(OutboxKind kind) => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// Recovery that counts its checks, the first of which waits for [gate]; it
/// re-arms nothing and owns no kind.
final class _GatedChecks implements SyncEntityAdapter, ParkedOpRecovery {
  final gate = Completer<void>();
  int checks = 0;

  @override
  Future<bool> rearmRecoverable({required int nowEpochSeconds}) async {
    if (++checks == 1) await gate.future;
    return false;
  }

  @override
  bool ownsKind(OutboxKind kind) => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// Answers only delete all, and holds the answer until the test releases it.
final class _DeleteAllApi implements ChatDataControlsApi {
  final requestSent = Completer<void>();
  final reply = Completer<bool>();

  @override
  Future<bool> deleteAllChats() {
    requestSent.complete();
    return reply.future;
  }

  @override
  Future<Stream<List<int>>> openLibraryExport({CancelToken? cancelToken}) =>
      throw UnimplementedError();

  @override
  Future<Map<String, dynamic>?> getChatRaw(String chatId) =>
      throw UnimplementedError();

  @override
  Future<List<Map<String, dynamic>>> importChats(Uint8List body) =>
      throw UnimplementedError();

  @override
  Future<bool> archiveAllChats() => throw UnimplementedError();

  @override
  Future<bool> unarchiveAllChats() => throw UnimplementedError();

  @override
  Future<bool> unshareAllChats() => throw UnimplementedError();
}

/// A one-message server chat whose blob round-trips cleanly so
/// `upsertServerChat` persists it and `PushSync` can reconstruct it.
ChatRows _serverChatRows(String id) {
  return ChatBlobMapper.blobToRows(
    chatId: id,
    title: 'Chat $id',
    createdAt: 1,
    updatedAt: 1,
    blob: <String, dynamic>{
      'title': 'Chat $id',
      'history': <String, dynamic>{
        'currentId': 'm1',
        'messages': <String, dynamic>{
          'm1': <String, dynamic>{
            'id': 'm1',
            'parentId': null,
            'childrenIds': <String>[],
            'role': 'user',
            'content': 'hello $id',
            'timestamp': 1,
          },
        },
      },
    },
  );
}

/// A push the server cannot take yet, which waits without spending an
/// attempt ([OutboxDeferralException]).
final class _PutOff implements OutboxDeferralException {}

/// Owns every kind. The first push for an id answers with the error given
/// for it; every other push goes through.
final class _ScriptedPush implements SyncEntityAdapter {
  _ScriptedPush(this.errors);

  final Map<String, Object> errors;
  final pushes = <String>[];

  @override
  bool ownsKind(OutboxKind kind) => true;

  @override
  Future<void> pushOp(OutboxOp op) async {
    pushes.add('${op.kind}:${op.chatId}');
    if (errors.remove(op.chatId) case final error?) throw error;
  }

  @override
  String get watermarkKey => throw UnimplementedError();
  @override
  int get pullOverlap => throw UnimplementedError();
  @override
  Future<List<SyncListItem>> getListPage(int page) =>
      throw UnimplementedError();
  @override
  int get listPageSize => throw UnimplementedError();
  @override
  bool get listEnvelopeIsFullRaw => throw UnimplementedError();
  @override
  Future<Map<String, dynamic>?> fetchRaw(String id) =>
      throw UnimplementedError();
  @override
  Future<bool> mergeServer(Map<String, dynamic> raw) =>
      throw UnimplementedError();
}
