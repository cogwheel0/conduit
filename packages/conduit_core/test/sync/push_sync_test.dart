import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/unsent_chat_deletes.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/chat_comparison.dart'
    show
        kSettledHereMetadataKey,
        kStoppedHereMetadataKey,
        kTakenFromServerMetadataKey;
import 'package:conduit_core/services/structured_output.dart'
    show parseOpenWebUIStructuredOutput;
import 'package:conduit_core/services/structured_output_renderer.dart'
    show renderStructuredOutputBlocks;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'package:conduit_core/testing.dart';

class FakeSyncClock implements SyncClock {
  int now = 0;
  @override
  int nowEpochSeconds() => now;
}

class _DeleteAfterArchiveToggleClient extends FakeSyncApiClient {
  _DeleteAfterArchiveToggleClient(super.server);

  @override
  Future<Map<String, dynamic>?> toggleArchive(String id) async {
    final response = await super.toggleArchive(id);
    server.deleteChat(id);
    return response;
  }
}

/// Reads the chat when asked, then holds the copy until [release]: a pull
/// whose read lands before a push and whose merge comes after it.
class _HeldChatReadClient extends FakeSyncApiClient {
  _HeldChatReadClient(
    super.server, {
    required this.read,
    required this.release,
    this.envelope = const {},
  });

  final Completer<void> read;
  final Completer<void> release;

  /// Laid over each copy as it is read: what Open WebUI keeps beside the
  /// chat without moving its `updated_at` (tags, a share link), which the
  /// fake server does not hold.
  Map<String, dynamic> envelope;

  /// How many times the chat was read.
  int reads = 0;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    reads++;
    final copy = await super.getChatRaw(id);
    final beside = envelope;
    if (!read.isCompleted) read.complete();
    await release.future;
    return copy == null ? null : {...copy, ...beside};
  }
}

/// Fails the pin that follows an update: the update has reached the server,
/// and the push has not finished.
/// Holds each chat update, once sent ([sent]), until [release].
class _HeldUpdateClient extends FakeSyncApiClient {
  _HeldUpdateClient(super.server);

  final Completer<void> sent = Completer<void>();
  final Completer<void> release = Completer<void>();

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    if (!sent.isCompleted) sent.complete();
    await release.future;
    return super.updateChat(id, fullBlob);
  }
}

class _PinFailsClient extends FakeSyncApiClient {
  _PinFailsClient(super.server);

  @override
  Future<Map<String, dynamic>?> togglePin(String id) async =>
      throw StateError('connection reset while pinning $id');
}

/// Lets a create reach the server, then holds its answer until [release]:
/// the chat is on the server, and still `local:` here.
class _HeldCreateClient extends FakeSyncApiClient {
  _HeldCreateClient(
    super.server, {
    required this.created,
    required this.release,
  });

  final Completer<String> created;
  final Completer<void> release;

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) async {
    final response = await super.createChat(chatBlob, folderId: folderId);
    created.complete(response['id'] as String);
    await release.future;
    return response;
  }
}

/// Runs [afterRead] after each read of a chat, before the copy is handed
/// back, and lays [envelope] over the copy (see [_HeldChatReadClient]).
/// Counts the chats read from the server, one by one.
class _CountingReadsClient extends FakeSyncApiClient {
  _CountingReadsClient(super.server);

  int chatReads = 0;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) {
    chatReads++;
    return super.getChatRaw(id);
  }
}

class _ReadHookClient extends FakeSyncApiClient {
  _ReadHookClient(super.server);

  Map<String, dynamic> envelope = const {};
  Future<void> Function()? afterRead;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    final copy = await super.getChatRaw(id);
    await afterRead?.call();
    return copy == null ? null : {...copy, ...envelope};
  }
}

class _RevertArchiveToggleClient extends FakeSyncApiClient {
  _RevertArchiveToggleClient(super.server);

  @override
  Future<Map<String, dynamic>?> toggleArchive(String id) async {
    final response = await super.toggleArchive(id);
    await super.toggleArchive(id);
    return response;
  }
}

/// Runs [beforeTogglePin] before a pin toggle reaches the server, and loses
/// the answer of the check that confirms a toggle once it has landed.
class _PinConfirmLostClient extends FakeSyncApiClient {
  _PinConfirmLostClient(super.server);

  Future<void> Function()? beforeTogglePin;
  var _toggled = false;

  @override
  Future<Map<String, dynamic>?> togglePin(String id) async {
    final hook = beforeTogglePin;
    beforeTogglePin = null;
    await hook?.call();
    _toggled = true;
    return super.togglePin(id);
  }

  @override
  Future<bool> getChatPinned(String id) async {
    if (_toggled) {
      _toggled = false;
      throw StateError('pin confirmation lost');
    }
    return super.getChatPinned(id);
  }
}

class _RevertPinToggleClient extends FakeSyncApiClient {
  _RevertPinToggleClient(super.server);

  @override
  Future<Map<String, dynamic>?> togglePin(String id) async {
    final response = await super.togglePin(id);
    await super.togglePin(id);
    return response;
  }
}

class _DeleteSourceAfterCreateClient extends FakeSyncApiClient {
  _DeleteSourceAfterCreateClient(
    super.server, {
    required this.db,
    required this.localId,
  });

  final AppDatabase db;
  final String localId;

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) async {
    final response = await super.createChat(chatBlob, folderId: folderId);
    // Reproduce a lifecycle purge after the server accepted the POST but
    // before PushSync can commit the local -> server id remap.
    await db.chatsDao.deleteLocalOnlyChat(localId);
    return response;
  }
}

/// Runs [beforeStop] as a chat's stop is asked, before the server takes it,
/// and fails every update after a stop when [failAfterStop] is set, or the
/// first read of the chat after one when [failReadAfterStop] is.
class _StopHookClient extends FakeSyncApiClient {
  _StopHookClient(super.server);

  void Function()? beforeStop;
  bool failAfterStop = false;
  bool failReadAfterStop = false;
  var _stopped = false;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    if (failReadAfterStop && _stopped) {
      failReadAfterStop = false;
      throw StateError('the chat could not be read after the stop');
    }
    return super.getChatRaw(id);
  }

  @override
  Future<void> stopChatTasks(String chatId) async {
    beforeStop?.call();
    await super.stopChatTasks(chatId);
    _stopped = true;
  }

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    if (failAfterStop && _stopped) {
      throw StateError('connection reset after the stop');
    }
    return super.updateChat(id, fullBlob);
  }
}

/// Keeps the messages an update leaves out, as Open WebUI's `merge_history`
/// does (`models/chats.py`, 0.13.4): another device's, saved since this
/// device last read the chat.
/// Loses the first chat update's connection before the server takes it, as
/// a dropped network does; every later one goes through.
class _FirstUpdateFailsClient extends FakeSyncApiClient {
  _FirstUpdateFailsClient(super.server);

  var _failed = false;

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    if (!_failed) {
      _failed = true;
      throw StateError('connection reset before the update reached $id');
    }
    return super.updateChat(id, fullBlob);
  }
}

class _MergingHistoryClient extends FakeSyncApiClient {
  _MergingHistoryClient(super.server);

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    final before = server.getChatById(id)?['chat'] as Map?;
    final response = await super.updateChat(id, fullBlob);
    final stored = (before?['history'] as Map?)?['messages'] as Map? ?? {};
    if (response == null) return null;
    final blob = Map<String, dynamic>.from(response['chat'] as Map);
    final history = Map<String, dynamic>.from(blob['history'] as Map);
    final messages = Map<String, dynamic>.from(history['messages'] as Map);
    for (final MapEntry(:key, :value) in stored.entries) {
      if (messages.containsKey(key)) continue;
      messages[key] = value;
      final parent = messages[(value as Map)['parentId']];
      if (parent is Map) {
        messages[value['parentId'] as String] = {
          ...parent,
          'childrenIds': [...parent['childrenIds'] as List, key],
        };
      }
    }
    history['messages'] = messages;
    blob['history'] = history;
    return server.saveFromTask(id, blob);
  }
}

/// Seeds a local (`local:`) chat + messages directly, dirty by default.
Future<void> seedLocalChat(
  AppDatabase db, {
  required String id,
  int messageCount = 2,
  String? folderId,
  bool pinned = false,
  bool archived = false,
  bool dirty = true,
  bool bodySynced = true,
  Map<String, dynamic>? extraBlobKeys,
}) async {
  await db
      .into(db.chats)
      .insert(
        ChatsCompanion.insert(
          id: id,
          title: 'Title $id',
          folderId: Value(folderId),
          pinned: Value(pinned),
          archived: Value(archived),
          currentMessageId: Value('$id-m$messageCount'),
          createdAt: 100,
          updatedAt: 200,
          dirty: Value(dirty),
          bodySynced: Value(bodySynced),
          rawExtra: Value(jsonEncode(extraBlobKeys ?? <String, dynamic>{})),
          blobMeta: Value(
            jsonEncode(<String, dynamic>{
              'v': 1,
              'blobHadTitle': true,
              'blobTitleValue': 'Title $id',
              'blobHadHistory': true,
              'historyHadMessages': true,
              'historyHadCurrentId': true,
              'historyExtra': <String, dynamic>{},
              'unmappableMessages': <String, dynamic>{},
            }),
          ),
        ),
      );
  for (var i = 1; i <= messageCount; i++) {
    final role = i.isOdd ? 'user' : 'assistant';
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            id: '$id-m$i',
            chatId: id,
            parentId: Value(i == 1 ? null : '$id-m${i - 1}'),
            role: role,
            content: 'message $i of $id',
            createdAt: 1000 + i,
            orderIndex: i - 1,
            payload: jsonEncode(<String, dynamic>{
              'id': '$id-m$i',
              'parentId': i == 1 ? null : '$id-m${i - 1}',
              'childrenIds': <String>[],
              'role': role,
              'content': 'message $i of $id',
              'timestamp': 1000 + i,
            }),
            dirty: Value(dirty),
          ),
        );
  }
}

Future<void> seedParkedFolderOp(
  AppDatabase db,
  String folderId, {
  OutboxKind kind = OutboxKind.folderUpsert,
}) {
  return db
      .into(db.outboxOps)
      .insert(
        OutboxOpsCompanion.insert(
          kind: kind.name,
          chatId: Value(folderId),
          status: const Value(OutboxStatus.failed),
          attempts: const Value(5),
          lastError: const Value('parked folder op'),
        ),
      );
}

/// Fails each statement holding [failing], while it is set.
final class _FailingStatements extends QueryInterceptor {
  String? failing;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final failing = this.failing;
    if (failing != null && statement.contains(failing)) {
      throw StateError('database or disk is full');
    }
    return executor.runUpdate(statement, args);
  }
}

Future<List<OutboxOp>> outboxOpsForChat(AppDatabase db, String chatId) {
  return (db.select(db.outboxOps)..where((t) => t.chatId.equals(chatId))).get();
}

void main() {
  late FakeOpenWebUiServer server;
  // The server's clock: 7000 unless a test moves it on.
  late int serverNow;
  late FakeSyncApiClient client;
  late _FailingStatements statements;
  late AppDatabase db;
  late ConversationLocks chatLocks;
  late FolderLocks folderLocks;
  late IdRemapper remapper;
  late FakeSyncClock clock;
  late PushSync push;

  setUp(() {
    serverNow = 7000;
    server = FakeOpenWebUiServer(nowEpochSeconds: () => serverNow);
    client = FakeSyncApiClient(server);
    statements = _FailingStatements();
    db = AppDatabase(NativeDatabase.memory().interceptWith(statements));
    chatLocks = ConversationLocks();
    folderLocks = FolderLocks();
    remapper = IdRemapper(db);
    clock = FakeSyncClock();
    push = PushSync(
      client: client,
      db: db,
      chatLocks: chatLocks,
      folderLocks: folderLocks,
      clock: clock,
      remapper: remapper,
    );
  });

  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  group('pushCreateChat', () {
    test('creates server chat, remaps local id, clears dirty', () async {
      const localId = 'local:new';
      await seedLocalChat(db, id: localId, messageCount: 2);

      final serverId = await push.pushCreateChat(localId);

      check(serverId).isNotNull();
      check(client.createChatCalls).equals(1);

      // Local row gone, server row present with body.
      check(await db.chatsDao.getChat(localId)).isNull();
      final chat = await db.chatsDao.getChat(serverId!);
      check(chat).isNotNull();
      check(chat!.createdAt).equals(7000);
      check(chat.updatedAt).equals(7000);
      check(chat.serverUpdatedAt).equals(7000);
      check(chat.dirty).isFalse();

      // Messages repointed + dirty cleared.
      final msgs = await db.messagesDao.getForChat(serverId);
      check(msgs.length).equals(2);
      check(msgs.every((m) => !m.dirty)).isTrue();

      // The server stored the full blob (id sent as '' is ignored).
      final stored = server.getChatById(serverId)!;
      final history = (stored['chat'] as Map)['history'] as Map;
      check((history['messages'] as Map).length).equals(2);
      check(locksIdle(chatLocks)).isTrue();
    });

    test('blob id is sent empty; the server mints the row id', () async {
      const localId = 'local:idcheck';
      await seedLocalChat(db, id: localId, messageCount: 1);
      final serverId = await push.pushCreateChat(localId);
      // Server-minted id is a fresh uuid, never the local id nor empty.
      check(serverId).isNotNull();
      check(serverId).not((it) => it.equals(localId));
      check(serverId!.startsWith('local:')).isFalse();
    });

    test(
      'returns null when the chat was deleted before the push ran',
      () async {
        check(await push.pushCreateChat('local:ghost')).isNull();
        check(client.createChatCalls).equals(0);
      },
    );

    test('consumes a successful create when its local source disappears before '
        'remap', () async {
      const localId = 'local:purged-after-create';
      await seedLocalChat(db, id: localId, messageCount: 1);
      final deletingClient = _DeleteSourceAfterCreateClient(
        server,
        db: db,
        localId: localId,
      );
      final deletingPush = PushSync(
        client: deletingClient,
        db: db,
        chatLocks: chatLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      );

      final serverId = await deletingPush.pushCreateChat(localId);

      check(serverId).isNotNull();
      check(deletingClient.createChatCalls).equals(1);
      check(await db.chatsDao.getChat(localId)).isNull();
      check(await db.chatsDao.getChat(serverId!)).isNull();
      check(server.getChatById(serverId)).isNotNull();

      // A stale retry sees that the local source is gone and cannot repeat
      // the already-successful remote create.
      check(await deletingPush.pushCreateChat(localId)).isNull();
      check(deletingClient.createChatCalls).equals(1);
      check(server.getChatList(page: 1)).length.equals(1);
    });

    test('re-run with an already-remapped (non-local) id does NOT POST a '
        'duplicate (Finding 2)', () async {
      // First create: local -> server, remap commits.
      const localId = 'local:dup';
      await seedLocalChat(db, id: localId, messageCount: 1);
      final serverId = await push.pushCreateChat(localId);
      check(client.createChatCalls).equals(1);

      // Simulate the crash window: the remap repointed the still-live op's
      // chat_id to serverId, but markDone never ran. A re-claim hands the op
      // back with the SERVER id. pushCreateChat must treat it as satisfied.
      final reResult = await push.pushCreateChat(serverId!);
      check(reResult).equals(serverId);
      // Still exactly one createChat POST — no duplicate chat on the server.
      check(client.createChatCalls).equals(1);
    });

    test('a re-run that sends nothing leaves a newer copy, read before it, '
        'to be stored', () async {
      const localId = 'local:rerun';
      await seedLocalChat(db, id: localId, messageCount: 1);
      final serverId = (await push.pushCreateChat(localId))!;

      // Edited on another device a second later.
      final blob =
          server.getChatById(serverId)!['chat'] as Map<String, dynamic>;
      final history = blob['history'] as Map<String, dynamic>;
      final messages = history['messages'] as Map<String, dynamic>;
      (messages['$localId-m1'] as Map<String, dynamic>)['content'] =
          'Sow the peas in March.';
      server.seedChat(
        id: serverId,
        blob: blob,
        createdAt: 7000,
        updatedAt: 7001,
      );

      // A pull reads that copy...
      final read = Completer<void>();
      final release = Completer<void>();
      final reader = _HeldChatReadClient(server, read: read, release: release);
      final pulling = PullSync(
        client: reader,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      ).pullChat(serverId);
      await read.future;
      // ...the create runs again (its done mark was lost) and finds the chat
      // on the server already, so nothing is sent...
      check(await push.pushCreateChat(serverId)).equals(serverId);
      check(client.createChatCalls).equals(1);
      // ...and the copy comes back after it.
      release.complete();
      await pulling;

      final stored = await db.messagesDao.getForChat(serverId);
      check(stored.single.content).equals('Sow the peas in March.');
      check(await db.chatsDao.getChat(serverId))
          .isNotNull()
          .has((c) => c.serverUpdatedAt, 'serverUpdatedAt')
          .equals(7001);
      // Stored as it was read, with no second read.
      check(reader.reads).equals(1);
    });

    test('a re-run after a params edit leaves the edit to the update still '
        'owed, past a copy from before it read in the same second', () async {
      const localId = 'local:params-edit';
      await seedLocalChat(db, id: localId, messageCount: 1);
      final contentHash = createChatContentHash(
        chatRowsFromDb(
          (await db.chatsDao.getChat(localId))!,
          await db.messagesDao.getForChat(localId),
        ),
      );
      final serverId = (await push.pushCreateChat(
        localId,
        contentHash: contentHash,
      ))!;

      // A pull reads the chat...
      final read = Completer<void>();
      final release = Completer<void>();
      final pulling = PullSync(
        client: _HeldChatReadClient(server, read: read, release: release),
        db: db,
        locks: chatLocks,
        remapper: remapper,
      ).pullChat(serverId);
      await read.future;
      // ...its temperature is changed here, in the same second...
      await chatLocks.runExclusive(
        serverId,
        () => db.chatsDao.patchChatParamsWithOutbox(
          serverId,
          set: {'temperature': 0.2},
          updatedAt: 7000,
        ),
      );
      // ...the create runs again (its done mark was lost) and sends
      // nothing...
      check(await push.pushCreateChat(serverId, contentHash: contentHash))
          .equals(serverId);
      check(client.createChatCalls).equals(1);
      // ...and the copy from before the edit comes back after it.
      release.complete();
      await pulling;

      check(await db.chatsDao.getChatParams(serverId))
          .isNotNull()
          .deepEquals({'temperature': 0.2});
      // The update the edit queued sends it.
      check(await outboxOpsForChat(db, serverId)).single
          .has((op) => op.kind, 'kind')
          .equals(OutboxKind.updateChat.name);
      await push.pushUpdateChat(serverId);
      check((server.getChatById(serverId)!['chat'] as Map)['params'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'temperature': 0.2});
    });

    test('a re-run after a pin, which its snapshot leaves out, leaves the pin '
        'to the update still owed', () async {
      const localId = 'local:pin-after-create';
      await seedLocalChat(db, id: localId, messageCount: 1);
      final contentHash = createChatContentHash(
        chatRowsFromDb(
          (await db.chatsDao.getChat(localId))!,
          await db.messagesDao.getForChat(localId),
        ),
      );
      final serverId = (await push.pushCreateChat(
        localId,
        contentHash: contentHash,
      ))!;

      // Pinned here, then the create runs again and sends nothing...
      await chatLocks.runExclusive(
        serverId,
        () => db.chatsDao.updateEnvelopeWithOutbox(
          serverId,
          pinned: const Value(true),
          enqueue: true,
        ),
      );
      check(await push.pushCreateChat(serverId, contentHash: contentHash))
          .equals(serverId);
      // ...and the chat is pulled by name, in the same second.
      await PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      ).pullChat(serverId);

      check(await db.chatsDao.getChat(serverId))
          .isNotNull()
          .has((c) => c.pinned, 'pinned')
          .isTrue();
      await push.pushUpdateChat(serverId);
      check(server.getChatById(serverId)!['pinned']).equals(true);
    });

    test('an edit made while a create that reached the server waits to run '
        'again is still sent', () async {
      const localId = 'local:waiting-create';
      await seedLocalChat(db, id: localId, messageCount: 1);
      final contentHash = createChatContentHash(
        chatRowsFromDb(
          (await db.chatsDao.getChat(localId))!,
          await db.messagesDao.getForChat(localId),
        ),
      );
      await db.transaction(
        () => db.outboxDao.enqueue(
          kind: OutboxKind.createChat,
          chatId: localId,
          contentHash: contentHash,
        ),
      );
      // The create reaches the server and its op takes the server id with
      // the row, but its done mark is lost...
      final serverId = (await push.pushCreateChat(
        localId,
        contentHash: contentHash,
      ))!;
      // ...and the temperature is changed before it runs again.
      await chatLocks.runExclusive(
        serverId,
        () => db.chatsDao.patchChatParamsWithOutbox(
          serverId,
          set: {'temperature': 0.2},
          updatedAt: 7000,
        ),
      );

      final ops = await outboxOpsForChat(db, serverId)
        ..sort((a, b) => a.seq.compareTo(b.seq));
      for (final op in ops) {
        if (op.kind == OutboxKind.createChat.name) {
          await push.pushCreateChat(op.chatId!, contentHash: op.contentHash);
        } else if (op.kind == OutboxKind.updateChat.name) {
          await push.pushUpdateChat(op.chatId!);
        }
        await db.outboxDao.markDone(op.seq);
      }

      check(client.createChatCalls).equals(1);
      check((server.getChatById(serverId)!['chat'] as Map)['params'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'temperature': 0.2});
    });

    test('a chat deleted while a create that reached the server waits to run '
        'again is deleted on the server too', () async {
      const localId = 'local:deleted-after-create';
      await seedLocalChat(db, id: localId, messageCount: 1);
      final contentHash = createChatContentHash(
        chatRowsFromDb(
          (await db.chatsDao.getChat(localId))!,
          await db.messagesDao.getForChat(localId),
        ),
      );
      await db.transaction(
        () => db.outboxDao.enqueue(
          kind: OutboxKind.createChat,
          chatId: localId,
          contentHash: contentHash,
        ),
      );
      // The create reaches the server and its op takes the server id with
      // the row, but its done mark is lost...
      final serverId = (await push.pushCreateChat(
        localId,
        contentHash: contentHash,
      ))!;
      check(server.getChatById(serverId)).isNotNull();
      // ...and the chat is deleted before the create runs again.
      await chatLocks.runExclusive(
        serverId,
        () => db.chatsDao.tombstoneWithOutbox(serverId),
      );

      final ops = await outboxOpsForChat(db, serverId)
        ..sort((a, b) => a.seq.compareTo(b.seq));
      for (final op in ops) {
        if (op.kind == OutboxKind.createChat.name) {
          await push.pushCreateChat(op.chatId!, contentHash: op.contentHash);
        } else if (op.kind == OutboxKind.deleteChat.name) {
          await push.pushDeleteChat(op.chatId!);
        }
        await db.outboxDao.markDone(op.seq);
      }

      check(server.getChatById(serverId)).isNull();
      check(await db.chatsDao.getChat(serverId)).isNull();
      check(client.createChatCalls).equals(1);
    });

    test('a checklist event that comes while a copy from before the create '
        'is read is kept', () async {
      const localId = 'local:checklist';
      await seedLocalChat(db, id: localId, messageCount: 1);
      final created = Completer<String>();
      final answered = Completer<void>();
      final creating = PushSync(
        client: _HeldCreateClient(server, created: created, release: answered),
        db: db,
        chatLocks: chatLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      ).pushCreateChat(localId);
      final serverId = await created.future;

      // A pull reads the new chat before the create's answer is back...
      final read = Completer<void>();
      final release = Completer<void>();
      final pulling = PullSync(
        client: _HeldChatReadClient(server, read: read, release: release),
        db: db,
        locks: chatLocks,
        remapper: remapper,
      ).pullChat(serverId);
      await read.future;
      // ...a checklist event comes for it, with no row under its id yet...
      final tasks = <Map<String, dynamic>>[
        {'id': '1', 'content': 'Water the seedlings', 'status': 'completed'},
      ];
      await chatLocks.runExclusive(
        serverId,
        () => db.chatsDao.updateServerTasks(serverId, tasks),
      );
      // ...the answer lands and the row takes the server id...
      answered.complete();
      await creating;
      // ...and the copy read before all that comes back.
      release.complete();
      await pulling;

      final meta = jsonDecode((await db.chatsDao.getChat(serverId))!.meta);
      check(meta as Map<String, dynamic>)
          .has((m) => m['_conduit_tasks'], 'tasks')
          .isA<List<dynamic>>()
          .deepEquals(tasks);
    });

    test(
      're-run with an already-remapped id keeps newer dirty messages dirty',
      () async {
        const localId = 'local:dirty-replay';
        await seedLocalChat(db, id: localId, messageCount: 1);
        final serverId = await push.pushCreateChat(localId);
        final message = (await db.messagesDao.getForChat(serverId!)).single;
        await (db.update(db.messages)..where(
              (t) => t.chatId.equals(serverId) & t.id.equals(message.id),
            ))
            .write(const MessagesCompanion(dirty: Value(true)));

        final reResult = await push.pushCreateChat(
          serverId,
          contentHash: 'older-snapshot',
        );

        check(reResult).equals(serverId);
        check(client.createChatCalls).equals(1);
        final messages = await db.messagesDao.getForChat(serverId);
        check(messages.single.dirty).isTrue();
      },
    );

    test('defers create while the target folder is still local', () async {
      const localId = 'local:foldered-chat';
      const folderId = 'local:folder';
      await db.foldersDao.upsertFolderWithOutbox(
        id: folderId,
        name: 'Folder',
        createIfAbsent: true,
      );
      await seedLocalChat(db, id: localId, folderId: folderId, messageCount: 1);

      await check(push.pushCreateChat(localId))
          .throws<OutboxDeferralException>();

      check(client.createChatCalls).equals(0);
      final chat = await db.chatsDao.getChat(localId);
      check(chat).isNotNull();
      check(chat!.folderId).equals(folderId);
      check(chat.dirty).isTrue();
      check(await db.messagesDao.getForChat(localId)).length.equals(1);
    });

    // A chat started on a folder's page, sent after the folder was deleted:
    // Open WebUI answers the create 404.
    test('a new chat whose folder the server no longer has is created once, '
        'outside any folder', () async {
      const localId = 'local:in-gone-folder';
      await seedLocalChat(
        db,
        id: localId,
        folderId: 'gone-folder',
        messageCount: 2,
      );

      final serverId = await push.pushCreateChat(localId);

      check(server.getChatList()).length.equals(1);
      final stored = server.getChatById(serverId!)!;
      check(stored['folder_id']).isNull();
      final history = (stored['chat'] as Map)['history'] as Map;
      check([for (final m in (history['messages'] as Map).values) m['content']])
          .deepEquals(['message 1 of $localId', 'message 2 of $localId']);
      final chat = (await db.chatsDao.getChat(serverId))!;
      check(chat.folderId).isNull();
      check(chat.dirty).isFalse();
      check(await db.chatsDao.getChat(localId)).isNull();
    });

    test('a create refused for another reason keeps its folder', () async {
      server.seedFolder('srv-folder');
      const localId = 'local:in-folder';
      await seedLocalChat(
        db,
        id: localId,
        folderId: 'srv-folder',
        messageCount: 1,
      );
      client.failCreateChats = 1;

      await check(push.pushCreateChat(localId)).throws<StateError>();

      check(client.createChatCalls).equals(1);
      check(server.getChatList()).isEmpty();
      check((await db.chatsDao.getChat(localId))!.folderId)
          .equals('srv-folder');
    });

    test('remap and dirty clear share one server-id lock span', () async {
      final recordingLocks = _RecordingChatLocks();
      final recordingPush = PushSync(
        client: client,
        db: db,
        chatLocks: recordingLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      );
      const localId = 'local:single-span';
      await seedLocalChat(db, id: localId, messageCount: 1);

      final serverId = await recordingPush.pushCreateChat(localId);

      check(serverId).isNotNull();
      check(recordingLocks.keys).deepEquals([localId, serverId!]);
      check(
        recordingLocks.activeSnapshots.any(
          (keys) => keys.contains(localId) && keys.contains(serverId),
        ),
      ).isTrue();
    });
  });

  group('pushUpdateChat', () {
    final pinEdit = ChatUpdateEdits.decode('{"v":2,"pinEdit":true}');
    final archiveEdit = ChatUpdateEdits.decode('{"v":2,"archiveEdit":true}');
    final folderEdit = ChatUpdateEdits.decode('{"v":2,"folderEdit":true}');
    final bothEdit = ChatUpdateEdits.decode(
      '{"v":2,"pinEdit":true,"archiveEdit":true}',
    );
    Map<String, dynamic> beanRows() => {
      'title': 'Bean rows',
      'history': {
        'messages': {
          'q1': {
            'id': 'q1',
            'parentId': null,
            'childrenIds': ['a1'],
            'role': 'user',
            'content': 'How far apart do bean rows go?',
          },
          'a1': {
            'id': 'a1',
            'parentId': 'q1',
            'childrenIds': <String>[],
            'role': 'assistant',
            'content': 'About 45 cm.',
            'done': true,
          },
        },
        'currentId': 'a1',
      },
    };

    // A folder deleted elsewhere, or by a delete whose cleanup an older
    // read undid: Open WebUI answers the move 404 and keeps the chat where
    // it is.
    test('a move into a folder the server no longer has leaves the chat '
        'where the server keeps it', () async {
      server.seedChat(
        id: 'srv-moved',
        blob: beanRows(),
        createdAt: 100,
        updatedAt: 7000,
      );
      await PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      ).pullChat('srv-moved');
      await db.chatsDao.updateEnvelopeWithOutbox(
        'srv-moved',
        folderId: const Value('gone-folder'),
        enqueue: true,
      );

      await push.pushUpdateChat('srv-moved');

      check(server.getChatById('srv-moved')!['folder_id']).isNull();
      check((await db.chatsDao.getChat('srv-moved'))!.folderId).isNull();
    });

    test('a compaction summary the server stored survives a save made here, '
        'on its message only', () async {
      final pull = PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      );
      final blob = beanRows();
      final messages =
          (blob['history'] as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      (messages['a1'] as Map<String, dynamic>)['contextSummary'] =
          'Bean rows go 45 cm apart.';
      server.seedChat(
        id: 'srv-compact',
        blob: blob,
        createdAt: 100,
        updatedAt: 7000,
      );
      await pull.pullChat('srv-compact');

      // The answer written again here from a copy read before the
      // compaction, as a turn's echo writes it, then a save of the chat.
      await db.messagesDao.upsertLocalEcho(
        MessageRowData(
          id: 'a1',
          chatId: 'srv-compact',
          parentId: 'q1',
          role: 'assistant',
          content: 'About 45 cm, or 50.',
          createdAt: 100,
          orderIndex: 0,
          payload: const <String, dynamic>{
            'id': 'a1',
            'parentId': 'q1',
            'childrenIds': <String>[],
            'role': 'assistant',
            'content': 'About 45 cm, or 50.',
            'done': true,
          },
        ),
      );
      await db.chatsDao.updateEnvelopeWithOutbox(
        'srv-compact',
        title: const Value('Bean rows, spaced'),
        enqueue: true,
      );
      await push.pushUpdateChat('srv-compact');

      final stored =
          ((server.getChatById('srv-compact')!['chat']
                      as Map<String, dynamic>)['history']
                  as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      final answer = stored['a1'] as Map<String, dynamic>;
      check(answer['content']).equals('About 45 cm, or 50.');
      check(answer['contextSummary']).equals('Bean rows go 45 cm apart.');
      check(
        (stored['q1'] as Map<String, dynamic>).containsKey('contextSummary'),
      ).isFalse();
    });

    test('a chat read here stays read when a save made here lands on the '
        'server later', () async {
      var now = 7000;
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => now);
      final client = FakeSyncApiClient(server);
      final push = PushSync(
        client: client,
        db: db,
        chatLocks: chatLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      );
      final pull = PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      );
      server.seedChat(
        id: 'srv-read',
        blob: beanRows(),
        createdAt: 100,
        updatedAt: 7000,
      );
      await pull.pullChat('srv-read');
      await db.chatsDao.setLastReadAt('srv-read', 7000);

      // Saved here, and pushed once the server can be reached: the server
      // dates the chat to the push.
      await db.chatsDao.updateEnvelopeWithOutbox(
        'srv-read',
        title: const Value('Bean spacing'),
        enqueue: true,
      );
      now = 7300;
      await push.pushUpdateChat('srv-read');

      final pulled = await pull.pullChat('srv-read');
      check(pulled!.updatedAt.millisecondsSinceEpoch).equals(7300 * 1000);
      check(isConversationUnread(pulled)).isFalse();
    });

    test('a save made here leaves a chat unread when the server keeps '
        "another device's message beside it, or the chat was marked unread "
        'here', () async {
      var now = 7000;
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => now);
      final client = _MergingHistoryClient(server);
      final push = PushSync(
        client: client,
        db: db,
        chatLocks: chatLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      );
      final pull = PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      );
      for (final id in ['srv-elsewhere', 'srv-marked']) {
        server.seedChat(
          id: id,
          blob: beanRows(),
          createdAt: 100,
          updatedAt: 7000,
        );
        await pull.pullChat(id);
        await db.chatsDao.setLastReadAt(id, 7000);
      }
      final previous = await db.chatsDao.markUnread('srv-marked');
      await db.chatsDao.finishUnread(
        'srv-marked',
        refused: false,
        previous: previous,
      );

      // Another device asks in the first chat; this one has not pulled it.
      now = 7200;
      final blob =
          server.getChatById('srv-elsewhere')!['chat'] as Map<String, dynamic>;
      final history = blob['history'] as Map<String, dynamic>;
      final messages = history['messages'] as Map<String, dynamic>;
      messages['q2'] = {
        'id': 'q2',
        'parentId': 'a1',
        'childrenIds': <String>[],
        'role': 'user',
        'content': 'And for runner beans?',
      };
      (messages['a1'] as Map<String, dynamic>)['childrenIds'] = ['q2'];
      history['currentId'] = 'q2';
      server.saveFromTask('srv-elsewhere', blob);

      now = 7300;
      for (final id in ['srv-elsewhere', 'srv-marked']) {
        await db.chatsDao.updateEnvelopeWithOutbox(
          id,
          title: const Value('Bean spacing'),
          enqueue: true,
        );
        await push.pushUpdateChat(id);
      }

      final elsewhere = await pull.pullChat('srv-elsewhere');
      check([
        for (final m in await db.messagesDao.getForChat('srv-elsewhere')) m.id,
      ]).contains('q2');
      check(isConversationUnread(elsewhere!)).isTrue();
      check(isConversationUnread((await pull.pullChat('srv-marked'))!))
          .isTrue();
    });

    test('a copy read before a send was pushed, in the same second, does not '
        'take the sent message and its placeholder back out', () async {
      // Open WebUI stamps whole seconds: the stored chat, the push below
      // and the copy a pull reads in between all carry 7000.
      server.seedChat(
        id: 'srv-race',
        blob: {
          'title': 'Seed beds',
          'models': ['llama3'],
          'history': {
            'messages': {
              'q1': {
                'id': 'q1',
                'parentId': null,
                'childrenIds': ['a1'],
                'role': 'user',
                'content': 'When do beans go in?',
              },
              'a1': {
                'id': 'a1',
                'parentId': 'q1',
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': 'After the last frost.',
                'done': true,
              },
            },
            'currentId': 'a1',
          },
        },
        createdAt: 100,
        updatedAt: 7000,
      );
      final pull = PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      );
      await pull.pullChat('srv-race');

      // A send, as `durableSend` commits it: the question and its answer's
      // empty placeholder, pending a push and a completion.
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: 'srv-race',
        messages: <MessageRowData>[
          MessageRowData(
            id: 'q2',
            chatId: 'srv-race',
            parentId: 'a1',
            role: 'user',
            content: 'And the herbs?',
            createdAt: 7000,
            orderIndex: 0,
            payload: <String, dynamic>{
              'id': 'q2',
              'parentId': 'a1',
              'childrenIds': ['a2'],
              'role': 'user',
              'content': 'And the herbs?',
            },
          ),
          MessageRowData(
            id: 'a2',
            chatId: 'srv-race',
            parentId: 'q2',
            role: 'assistant',
            content: '',
            createdAt: 7000,
            orderIndex: 1,
            payload: <String, dynamic>{
              'id': 'a2',
              'parentId': 'q2',
              'childrenIds': <String>[],
              'role': 'assistant',
              'content': '',
            },
          ),
        ],
        currentMessageId: 'a2',
        updatedAt: 7000,
        enqueueCompletion: false,
      );

      // Another pull reads the chat now, before the push...
      final read = Completer<void>();
      final release = Completer<void>();
      final racing = PullSync(
        client: _HeldChatReadClient(server, read: read, release: release),
        db: db,
        locks: chatLocks,
        remapper: remapper,
      );
      final pulling = racing.pullChat('srv-race');
      await read.future;
      // ...the push lands, in the same second...
      await push.pushUpdateChat('srv-race');
      check(await db.chatsDao.getChat('srv-race'))
          .isNotNull()
          .has((c) => c.serverUpdatedAt, 'serverUpdatedAt')
          .equals(7000);
      // ...and the copy from before it is stored after it.
      release.complete();
      await pulling;

      final ids = [
        for (final m in await db.messagesDao.getForChat('srv-race')) m.id,
      ];
      check(ids).deepEquals(['q1', 'a1', 'q2', 'a2']);
      // The answer is written on the server in that same second, and the
      // next pull, read after the push, takes it as before.
      final blob =
          server.getChatById('srv-race')!['chat'] as Map<String, dynamic>;
      final history = blob['history'] as Map<String, dynamic>;
      final messages = history['messages'] as Map<String, dynamic>;
      (messages['a2'] as Map<String, dynamic>)
        ..['content'] = 'Basil once the nights are warm.'
        ..['done'] = true;
      server.seedChat(
        id: 'srv-race',
        blob: blob,
        createdAt: 100,
        updatedAt: 7000,
      );
      await pull.pullChat('srv-race');
      final stored = await db.messagesDao.getForChat('srv-race');
      check([for (final m in stored) m.id])
          .deepEquals(['q1', 'a1', 'q2', 'a2']);
      check(stored.last.content).equals('Basil once the nights are warm.');
    });

    test('a copy read before an update reached the server is read again when '
        'the pin after the update fails', () async {
      server.seedChat(
        id: 'srv-pin-fails',
        blob: {
          'title': 'Potting mix',
          'history': {
            'messages': {
              'q1': {
                'id': 'q1',
                'parentId': null,
                'childrenIds': <String>[],
                'role': 'user',
                'content': 'What goes in a potting mix?',
              },
            },
            'currentId': 'q1',
          },
        },
        createdAt: 100,
        updatedAt: 7000,
      );
      await PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      ).pullChat('srv-pin-fails');

      // A message sent and the chat pinned here, pending one push.
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: 'srv-pin-fails',
        messages: <MessageRowData>[
          MessageRowData(
            id: 'q2',
            chatId: 'srv-pin-fails',
            parentId: 'q1',
            role: 'user',
            content: 'And for seedlings?',
            createdAt: 7000,
            orderIndex: 0,
            payload: <String, dynamic>{
              'id': 'q2',
              'parentId': 'q1',
              'childrenIds': <String>[],
              'role': 'user',
              'content': 'And for seedlings?',
            },
          ),
        ],
        currentMessageId: 'q2',
        updatedAt: 7000,
        enqueueCompletion: false,
      );
      await chatLocks.runExclusive(
        'srv-pin-fails',
        () => db.chatsDao.updateEnvelopeWithOutbox(
          'srv-pin-fails',
          pinned: const Value(true),
          enqueue: true,
        ),
      );

      // A pull reads the chat, with the link it is shared by, before the
      // push...
      final read = Completer<void>();
      final release = Completer<void>();
      final reader = _HeldChatReadClient(
        server,
        read: read,
        release: release,
        envelope: {'share_id': 'share-mix'},
      );
      final pulling = PullSync(
        client: reader,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      ).pullChat('srv-pin-fails');
      await read.future;
      // ...the update lands, in the same second, and the pin after it
      // fails...
      await check(
        PushSync(
          client: _PinFailsClient(server),
          db: db,
          chatLocks: chatLocks,
          folderLocks: folderLocks,
          clock: clock,
          remapper: remapper,
        ).pushUpdateChat('srv-pin-fails'),
      ).throws<StateError>();
      final history =
          (server.getChatById('srv-pin-fails')!['chat'] as Map)['history']
              as Map;
      check((history['messages'] as Map).keys).contains('q2');
      // ...the link is taken down elsewhere...
      reader.envelope = const {'share_id': null};
      // ...and the copy from before the update comes back after it.
      release.complete();
      await pulling;

      // None of it is stored: the chat is read again, link and all.
      check(reader.reads).equals(2);
      check(await db.chatsDao.getChat('srv-pin-fails'))
          .isNotNull()
          .has((c) => c.shareId, 'shareId')
          .isNull();
    });

    for (final byName in [false, true]) {
      test(
        'tags and a share link read with a copy from before a push still '
        'arrive (${byName ? 'a pull asked for by name' : 'a pull cycle'})',
        () async {
          server.seedChat(
            id: 'srv-tags',
            blob: {
              'title': 'Bean rows',
              'models': ['llama3'],
              'history': {
                'messages': {
                  'q1': {
                    'id': 'q1',
                    'parentId': null,
                    'childrenIds': ['a1'],
                    'role': 'user',
                    'content': 'How far apart are bean rows?',
                  },
                  'a1': {
                    'id': 'a1',
                    'parentId': 'q1',
                    'childrenIds': <String>[],
                    'role': 'assistant',
                    'content': 'About 45 cm.',
                    'done': true,
                  },
                },
                'currentId': 'a1',
              },
            },
            createdAt: 100,
            updatedAt: 7000,
          );
          await PullSync(
            client: client,
            db: db,
            locks: chatLocks,
            remapper: remapper,
          ).pullChat('srv-tags');

          // A message sent here, pending its push.
          await db.chatsDao.appendMessagesWithUpdateOp(
            chatId: 'srv-tags',
            messages: <MessageRowData>[
              MessageRowData(
                id: 'q2',
                chatId: 'srv-tags',
                parentId: 'a1',
                role: 'user',
                content: 'And for peas?',
                createdAt: 7000,
                orderIndex: 0,
                payload: <String, dynamic>{
                  'id': 'q2',
                  'parentId': 'a1',
                  'childrenIds': <String>[],
                  'role': 'user',
                  'content': 'And for peas?',
                },
              ),
            ],
            currentMessageId: 'q2',
            updatedAt: 7000,
            enqueueCompletion: false,
          );

          // Tagged and shared elsewhere, which leaves `updated_at` alone. A
          // pull reads the chat, tags and link included, before the push...
          final read = Completer<void>();
          final release = Completer<void>();
          final racing = PullSync(
            client: _HeldChatReadClient(
              server,
              read: read,
              release: release,
              envelope: {
                'meta': {
                  'tags': ['garden'],
                },
                'share_id': 'share-beans',
              },
            ),
            db: db,
            locks: chatLocks,
            remapper: remapper,
          );
          final Future<Object?> pulling = byName
              ? racing.pullChat('srv-tags')
              : racing.run();
          await read.future;
          // ...the push lands, in the same second...
          await push.pushUpdateChat('srv-tags');
          // ...and the copy from before it comes back after it.
          release.complete();
          await pulling;

          final chat = (await db.chatsDao.getChat('srv-tags'))!;
          check(jsonDecode(chat.meta) as Map<String, dynamic>)
              .has((m) => m['tags'], 'tags')
              .isA<List<dynamic>>()
              .deepEquals(['garden']);
          check(chat.shareId).equals('share-beans');
          check([
            for (final m in await db.messagesDao.getForChat('srv-tags')) m.id,
          ]).deepEquals(['q1', 'a1', 'q2']);
        },
      );
    }

    test('a cycle whose every read of a chat predates a push of it leaves the '
        'chat for the next cycle to read', () async {
      server.seedChat(
        id: 'srv-memo',
        blob: {
          'title': 'Compost',
          'history': {
            'messages': {
              'q1': {
                'id': 'q1',
                'parentId': null,
                'childrenIds': <String>[],
                'role': 'user',
                'content': 'How often to turn compost?',
              },
            },
            'currentId': 'q1',
          },
        },
        createdAt: 100,
        updatedAt: 7000,
      );
      var elapsedMs = 0;
      final memo = PullFetchMemo(elapsedMs: () => elapsedMs);
      final reader = _ReadHookClient(server);
      Future<void> cycle() => PullSync(
        client: reader,
        db: db,
        locks: chatLocks,
        remapper: remapper,
        fetchMemo: memo,
      ).run();
      Future<Object?> tags() async =>
          (jsonDecode((await db.chatsDao.getChat('srv-memo'))!.meta)
              as Map)['tags'];
      var sent = 1;
      Future<void> sendAndPush() async {
        final id = 'q${sent + 1}';
        final parentId = 'q$sent';
        sent++;
        await db.chatsDao.appendMessagesWithUpdateOp(
          chatId: 'srv-memo',
          messages: <MessageRowData>[
            MessageRowData(
              id: id,
              chatId: 'srv-memo',
              parentId: parentId,
              role: 'user',
              content: 'And $id?',
              createdAt: 7000,
              orderIndex: 0,
              payload: <String, dynamic>{
                'id': id,
                'parentId': parentId,
                'childrenIds': <String>[],
                'role': 'user',
                'content': 'And $id?',
              },
            ),
          ],
          currentMessageId: id,
          updatedAt: 7000,
          enqueueCompletion: false,
        );
        await push.pushUpdateChat('srv-memo');
      }

      // A cycle reads and stores the chat at its stamp.
      await cycle();
      check(await db.chatsDao.getChat('srv-memo')).isNotNull();

      // Tagged elsewhere, which leaves `updated_at` alone. The next cycle,
      // past the overlap window, reads it again, but each read is overtaken
      // by a send pushed in the same second: nothing of it is stored.
      reader.envelope = {
        'meta': {
          'tags': ['compost'],
        },
      };
      elapsedMs += kPullOverlapSeconds * 1000;
      reader.afterRead = sendAndPush;
      await cycle();
      check(await tags()).isNull();

      // That is not counted as a read of the stamp, so the cycle after reads
      // the chat again rather than skipping it, and stores the tags.
      reader.afterRead = null;
      elapsedMs += kPullOverlapSeconds * 1000;
      await cycle();
      check(await tags()).isA<List<dynamic>>().deepEquals(['compost']);
      check(await db.chatsDao.getChat('srv-memo'))
          .isNotNull()
          .has((c) => c.serverUpdatedAt, 'serverUpdatedAt')
          .equals(7000);
    });

    test(
      'pushes the FULL reconstructed blob (shallow-merge keeps it intact)',
      () async {
        // Seed a server chat first, then mutate a local row and push.
        server.seedChat(
          id: 'srv-1',
          blob: {
            'title': 'Title srv-1',
            'models': ['llama3'],
            'history': {
              'messages': {
                'srv-1-m1': {
                  'id': 'srv-1-m1',
                  'parentId': null,
                  'role': 'user',
                  'content': 'old content',
                },
              },
              'currentId': 'srv-1-m1',
            },
          },
          createdAt: 100,
          updatedAt: 150,
        );
        // Local edit: new content + a brand-new message.
        await seedLocalChat(db, id: 'srv-1', messageCount: 2, dirty: true);

        await push.pushUpdateChat('srv-1');

        final stored = server.getChatById('srv-1')!;
        final history = (stored['chat'] as Map)['history'] as Map;
        final messages = history['messages'] as Map;
        // Full blob replaced history.messages: both local messages present.
        check(messages.keys.toSet()).deepEquals({'srv-1-m1', 'srv-1-m2'});
        // Top-level `models` survived (full blob carried it).
        check((stored['chat'] as Map)['models'] as List).deepEquals(['llama3']);

        // serverUpdatedAt stored, dirty cleared for chat + its messages.
        final chat = await db.chatsDao.getChat('srv-1');
        check(chat!.serverUpdatedAt).equals(7000);
        check(chat.dirty).isFalse();
        final msgs = await db.messagesDao.getForChat('srv-1');
        check(msgs.every((m) => !m.dirty)).isTrue();
      },
    );

    test('clears dirty messages in batches for very large chats', () async {
      server.seedChat(
        id: 'srv-many',
        blob: {
          'title': 'Title srv-many',
          'history': {'messages': <String, dynamic>{}, 'currentId': null},
        },
        createdAt: 100,
        updatedAt: 150,
      );
      await seedLocalChat(db, id: 'srv-many', messageCount: 1200, dirty: true);

      await push.pushUpdateChat('srv-many');

      final chat = await db.chatsDao.getChat('srv-many');
      check(chat!.dirty).isFalse();
      final msgs = await db.messagesDao.getForChat('srv-many');
      check(msgs).length.equals(1200);
      check(msgs.every((m) => !m.dirty)).isTrue();
    });

    test('keeps a held turn waiting while its settle is unfinished', () async {
      // Open WebUI answers a held message only while nothing answers it, and
      // that answer's delete may have landed with the settle unfinished.
      server.seedChat(
        id: 'srv-held',
        blob: {
          'title': 'Title srv-held',
          'history': {'messages': <String, dynamic>{}, 'currentId': null},
        },
        createdAt: 100,
        updatedAt: 150,
      );
      await seedLocalChat(db, id: 'srv-held', messageCount: 1);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'srv-held-a1',
              chatId: 'srv-held',
              parentId: const Value('srv-held-m1'),
              role: 'assistant',
              content: '',
              createdAt: 1002,
              orderIndex: 1,
              payload: jsonEncode(<String, dynamic>{
                'id': 'srv-held-a1',
                'parentId': 'srv-held-m1',
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': '',
                'timestamp': 1002,
              }),
            ),
          );
      await (db.update(db.chats)..where((t) => t.id.equals('srv-held'))).write(
        const ChatsCompanion(currentMessageId: Value('srv-held-a1')),
      );
      await db.chatsDao.recordHeldTurn(
        'srv-held',
        questionId: 'srv-held-m1',
        assistantMessageIds: const ['srv-held-a1'],
      );
      // Its delete landed.
      await (db.delete(
        db.outboxOps,
      )..where((t) => t.kind.equals(OutboxKind.deleteMessages.name))).go();

      await push.pushUpdateChat('srv-held');

      final stored = server.getChatById('srv-held')!;
      final history = (stored['chat'] as Map)['history'] as Map;
      final messages = history['messages'] as Map;
      check(messages.keys.toSet()).deepEquals({'srv-held-m1'});
      check(history['currentId']).equals('srv-held-m1');
      check((messages['srv-held-m1'] as Map)['meta'])
          .isA<Map>()
          .deepEquals({'status': 'pending'});
    });

    test('leaves out the answer of a turn that will ask to be held until its '
        'request takes the ask', () async {
      // Open WebUI 0.13.5 walks from the question's parent to the newest
      // message before it holds the question: the answer must not be there.
      server.seedChat(
        id: 'srv-queue',
        blob: {
          'title': 'Title srv-queue',
          'history': {'messages': <String, dynamic>{}, 'currentId': null},
        },
        createdAt: 100,
        updatedAt: 150,
      );
      await seedLocalChat(db, id: 'srv-queue', messageCount: 1, dirty: true);
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'srv-queue-a1',
              chatId: 'srv-queue',
              parentId: const Value('srv-queue-m1'),
              role: 'assistant',
              content: '',
              createdAt: 1002,
              orderIndex: 1,
              dirty: const Value(true),
              payload: jsonEncode(<String, dynamic>{
                'id': 'srv-queue-a1',
                'parentId': 'srv-queue-m1',
                'childrenIds': <String>[],
                'role': 'assistant',
                'content': '',
                'timestamp': 1002,
              }),
            ),
          );
      await (db.update(db.chats)..where((t) => t.id.equals('srv-queue'))).write(
        const ChatsCompanion(currentMessageId: Value('srv-queue-a1')),
      );
      await db.transaction(
        () => db.outboxDao.enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: 'srv-queue',
          payload: const RequestCompletionPayload(
            assistantMessageId: 'srv-queue-a1',
            model: 'm',
            queue: true,
          ).toJson(),
        ),
      );

      Map<dynamic, dynamic> storedHistory() =>
          (server.getChatById('srv-queue')!['chat'] as Map)['history'] as Map;

      await push.pushUpdateChat('srv-queue');
      check((storedHistory()['messages'] as Map).keys.toSet())
          .deepEquals({'srv-queue-m1'});
      check(storedHistory()['currentId']).equals('srv-queue-m1');

      // Taken once, as the first attempt sends: a later one never asks.
      check(await db.outboxDao.takeQueueAsk('srv-queue', 'srv-queue-a1'))
          .isTrue();
      check(await db.outboxDao.takeQueueAsk('srv-queue', 'srv-queue-a1'))
          .isFalse();
      await push.pushUpdateChat('srv-queue');
      check((storedHistory()['messages'] as Map).keys.toSet())
          .deepEquals({'srv-queue-m1', 'srv-queue-a1'});
    });

    test('defers update when the chat body is only an envelope stub', () async {
      server.seedChat(
        id: 'stub',
        blob: {
          'title': 'Server title',
          'history': {
            'messages': {
              'server-old': {
                'id': 'server-old',
                'parentId': null,
                'role': 'user',
                'content': 'server history',
              },
            },
            'currentId': 'server-old',
          },
        },
        createdAt: 100,
        updatedAt: 150,
      );
      await seedLocalChat(
        db,
        id: 'stub',
        messageCount: 2,
        dirty: true,
        bodySynced: false,
      );

      await check(push.pushUpdateChat('stub'))
          .throws<OutboxDeferralException>();

      final stored = server.getChatById('stub')!;
      final history = (stored['chat'] as Map)['history'] as Map;
      final messages = history['messages'] as Map;
      check(messages.keys.toSet()).deepEquals({'server-old'});
      check((await db.chatsDao.getChat('stub'))!.dirty).isTrue();
    });

    test('respects the server shallow-merge + output->content re-derivation', () async {
      // Server has an assistant message with no output.
      server.seedChat(
        id: 'srv-out',
        blob: {
          'title': 'Title srv-out',
          'history': {
            'messages': {
              'a1': {'id': 'a1', 'role': 'assistant', 'content': 'stale'},
            },
            'currentId': 'a1',
          },
        },
        createdAt: 1,
        updatedAt: 2,
      );
      // Local row carries an assistant message whose payload has a NEW output
      // list; the server must re-derive content from it.
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'srv-out',
              title: 'Title srv-out',
              currentMessageId: const Value('a1'),
              createdAt: 1,
              updatedAt: 2,
              dirty: const Value(true),
              bodySynced: const Value(true),
              blobMeta: Value(
                jsonEncode(<String, dynamic>{
                  'v': 1,
                  'blobHadTitle': true,
                  'blobTitleValue': 'Title srv-out',
                  'blobHadHistory': true,
                  'historyHadMessages': true,
                  'historyHadCurrentId': true,
                  'historyExtra': <String, dynamic>{},
                  'unmappableMessages': <String, dynamic>{},
                }),
              ),
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'a1',
              chatId: 'srv-out',
              role: 'assistant',
              content: 'ignored-by-server',
              createdAt: 5,
              orderIndex: 0,
              payload: jsonEncode(<String, dynamic>{
                'id': 'a1',
                'role': 'assistant',
                'content': 'ignored-by-server',
                'output': [
                  {
                    'type': 'message',
                    'content': [
                      {'text': 'derived body'},
                    ],
                  },
                ],
              }),
              dirty: const Value(true),
            ),
          );

      await push.pushUpdateChat('srv-out');

      final stored = server.getChatById('srv-out')!;
      final msg =
          ((stored['chat'] as Map)['history'] as Map)['messages']['a1'] as Map;
      // Content was re-derived from output by the server, NOT the local value.
      check(msg['content']).equals('derived body');
    });

    test('pin/archive toggle-delta fires only on a real delta', () async {
      server.seedChat(
        id: 'srv-pin',
        blob: {
          'title': 'p',
          'history': {'messages': {}, 'currentId': null},
        },
        createdAt: 1,
        updatedAt: 2,
      );
      await seedLocalChat(
        db,
        id: 'srv-pin',
        messageCount: 0,
        pinned: true,
        archived: true,
      );

      await push.pushUpdateChat('srv-pin', edits: bothEdit);

      final stored = server.getChatById('srv-pin')!;
      check(stored['pinned']).equals(true);
      check(stored['archived']).equals(true);
    });

    test('pin-only toggle skips redundant chat body fetch', () async {
      server.seedChat(
        id: 'srv-pin-only',
        blob: {
          'title': 'p',
          'history': {'messages': {}, 'currentId': null},
        },
        createdAt: 1,
        updatedAt: 2,
      );
      await seedLocalChat(
        db,
        id: 'srv-pin-only',
        messageCount: 0,
        pinned: true,
      );

      await push.pushUpdateChat('srv-pin-only', edits: pinEdit);

      final stored = server.getChatById('srv-pin-only')!;
      check(stored['pinned']).equals(true);
      check(stored['archived']).equals(false);
      check(client.chatFetchStarts).isEmpty();
    });

    test(
      'pin mismatch adopts server state without parking updateChat',
      () async {
        final racingClient = _RevertPinToggleClient(server);
        push = PushSync(
          client: racingClient,
          db: db,
          chatLocks: chatLocks,
          folderLocks: folderLocks,
          clock: clock,
          remapper: remapper,
        );
        server.seedChat(
          id: 'srv-pin-mismatch',
          blob: {
            'title': 'pin',
            'history': {'messages': {}, 'currentId': null},
          },
          createdAt: 1,
          updatedAt: 2,
        );
        await seedLocalChat(
          db,
          id: 'srv-pin-mismatch',
          messageCount: 0,
          pinned: true,
        );

        await push.pushUpdateChat('srv-pin-mismatch', edits: pinEdit);

        final chat = await db.chatsDao.getChat('srv-pin-mismatch');
        check(chat).isNotNull();
        check(chat!.pinned).isFalse();
        check(chat.dirty).isFalse();
        final stored = server.getChatById('srv-pin-mismatch')!;
        check(stored['pinned']).equals(false);
      },
    );

    test('post-toggle archive 404 does not park updateChat', () async {
      final racingClient = _DeleteAfterArchiveToggleClient(server);
      push = PushSync(
        client: racingClient,
        db: db,
        chatLocks: chatLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      );
      server.seedChat(
        id: 'srv-archive-race',
        blob: {
          'title': 'archive',
          'history': {'messages': {}, 'currentId': null},
        },
        createdAt: 1,
        updatedAt: 2,
      );
      await seedLocalChat(
        db,
        id: 'srv-archive-race',
        messageCount: 0,
        archived: true,
      );

      await push.pushUpdateChat('srv-archive-race', edits: archiveEdit);

      final chat = await db.chatsDao.getChat('srv-archive-race');
      check(chat).isNotNull();
      check(chat!.dirty).isFalse();
      check(server.getChatById('srv-archive-race')).isNull();
    });

    test(
      'archive mismatch adopts server state without parking updateChat',
      () async {
        final racingClient = _RevertArchiveToggleClient(server);
        push = PushSync(
          client: racingClient,
          db: db,
          chatLocks: chatLocks,
          folderLocks: folderLocks,
          clock: clock,
          remapper: remapper,
        );
        server.seedChat(
          id: 'srv-archive-mismatch',
          blob: {
            'title': 'archive',
            'history': {'messages': {}, 'currentId': null},
          },
          createdAt: 1,
          updatedAt: 2,
        );
        await seedLocalChat(
          db,
          id: 'srv-archive-mismatch',
          messageCount: 0,
          archived: true,
        );

        await push.pushUpdateChat('srv-archive-mismatch', edits: archiveEdit);

        final chat = await db.chatsDao.getChat('srv-archive-mismatch');
        check(chat).isNotNull();
        check(chat!.archived).isFalse();
        check(chat.dirty).isFalse();
        final stored = server.getChatById('srv-archive-mismatch')!;
        check(stored['archived']).equals(false);
      },
    );

    test(
      'folder-move delta routes through the dedicated /folder endpoint',
      () async {
        server.seedFolder('srv-folder');
        server.seedChat(
          id: 'srv-mv',
          blob: {
            'title': 'm',
            'history': {'messages': {}, 'currentId': null},
          },
          createdAt: 1,
          updatedAt: 2,
        );
        await seedLocalChat(
          db,
          id: 'srv-mv',
          messageCount: 0,
          folderId: 'srv-folder',
        );

        await push.pushUpdateChat('srv-mv', edits: folderEdit);

        check(server.getChatById('srv-mv')!['folder_id']).equals('srv-folder');
      },
    );

    // Pullfrog 4651854470: an unpin that landed before the push failed was
    // put back by a pull that had read the pinned list before it, and the
    // push's retry then pinned the server again.
    test('an unpin that lands before its push fails is kept from a pull '
        'that read the pins before it', () async {
      server.seedChat(
        id: 'srv-unpin',
        blob: {
          'title': 'p',
          'history': {'messages': {}, 'currentId': null},
        },
        createdAt: 1,
        updatedAt: 2,
        pinned: true,
      );
      // Unpinned here, waiting to be pushed.
      await seedLocalChat(db, id: 'srv-unpin', messageCount: 0);
      final racing = _PinConfirmLostClient(server);
      push = PushSync(
        client: racing,
        db: db,
        chatLocks: chatLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      );
      final pull = PullSync(
        client: racing,
        db: db,
        locks: chatLocks,
        readerAccountId: () => FakeOpenWebUiServer.userId,
      );
      final listRead = Completer<void>();
      racing.whilePinnedListLoads = () async => listRead.complete();
      late final Future<PullResult> pulled;
      racing.beforeTogglePin = () async {
        pulled = pull.run();
        await listRead.future;
      };

      await check(push.pushUpdateChat('srv-unpin', edits: pinEdit))
          .throws<StateError>();
      await pulled;
      check((await db.chatsDao.getChat('srv-unpin'))!.pinned).isFalse();
      await push.pushUpdateChat('srv-unpin', edits: pinEdit);

      check(server.getChatById('srv-unpin')!['pinned']).equals(false);
    });

    // CodeRabbit #1206 (review body): a chat pinned and then archived
    // elsewhere was archived here unpinned, and the next push of an edit
    // unpinned the server's copy.
    test('a chat pinned and archived elsewhere stays pinned through an edit '
        'pushed from here', () async {
      server.seedChat(
        id: 'srv-shelved',
        blob: {
          'title': 'p',
          'history': {'messages': {}, 'currentId': null},
        },
        createdAt: 1,
        updatedAt: 2,
      );
      final pull = PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        readerAccountId: () => FakeOpenWebUiServer.userId,
      );
      await pull.run();
      server
        ..togglePin('srv-shelved')
        ..toggleArchive('srv-shelved');
      await pull.run();
      check((await db.chatsDao.getChat('srv-shelved'))!.archived).isTrue();
      await db.chatsDao.updateEnvelopeWithOutbox(
        'srv-shelved',
        title: const Value('Renamed here'),
        enqueue: false,
      );

      await push.pushUpdateChat('srv-shelved');

      final stored = server.getChatById('srv-shelved')!;
      check(stored['pinned']).equals(true);
      check(stored['archived']).equals(true);
    });

    test(
      '404 (chat gone) is non-fatal: logs and returns, no dirty cleared',
      () async {
        await seedLocalChat(db, id: 'absent', messageCount: 1, dirty: true);
        // No server chat seeded -> updateChat returns null (404).
        await push.pushUpdateChat('absent');
        // Dirty stays set (nothing confirmed).
        final chat = await db.chatsDao.getChat('absent');
        check(chat!.dirty).isTrue();
        check(chat.serverUpdatedAt).isNull();
      },
    );

    test('skips a tombstoned chat (a deleteChat op will handle it)', () async {
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'tomb',
              title: 't',
              createdAt: 1,
              updatedAt: 2,
              deleted: const Value(true),
              dirty: const Value(true),
            ),
          );
      await push.pushUpdateChat('tomb');
      check(client.updateChatCalls).equals(0);
    });
  });

  // Open WebUI keeps its stored copy of an answer it holds as not done,
  // whatever an update sends. Its server stopped in the middle of the
  // answer, so it holds it that way for good, empty, until the chat's stop
  // (with no task running) finishes it.
  group('pushUpdateChat, an answer the server holds unfinished', () {
    const chatId = 'srv-gale';
    const kept = 'Gales veer as the warm front passes';
    const lost = 'Connection lost. Please retry.';

    /// The chat on the server with its answer `a1` not done (or [done]),
    /// holding [stored] and [output], and pulled here. With [elsewhere],
    /// another device is answering a later question, its task running; with
    /// [approval] too, that answer waits for a tool's approval instead, with
    /// no task.
    Future<void> seed({
      String stored = '',
      bool? done = false,
      List<Map<String, dynamic>>? output,
      bool elsewhere = false,
      bool elsewhereRuns = true,
      bool approval = false,
      String? elsewhereAuthor,
    }) async {
      server.seedChat(
        id: chatId,
        blob: {
          'title': 'Weather log',
          'models': ['kettle-model'],
          'history': {
            'messages': {
              'q1': {
                'id': 'q1',
                'parentId': null,
                'childrenIds': ['a1'],
                'role': 'user',
                'content': 'Why do gales veer?',
              },
              'a1': {
                'id': 'a1',
                'parentId': 'q1',
                'childrenIds': [if (elsewhere) 'q2'],
                'role': 'assistant',
                'content': stored,
                'model': 'kettle-model',
                'done': ?done,
                'output': ?output,
              },
              if (elsewhere) ...{
                'q2': {
                  'id': 'q2',
                  'parentId': 'a1',
                  'childrenIds': ['a2'],
                  'role': 'user',
                  'content': 'Write the shopping list',
                },
                'a2': {
                  'id': 'a2',
                  'parentId': 'q2',
                  'childrenIds': <String>[],
                  'role': 'assistant',
                  'content': 'Eggs,',
                  'model': 'kettle-model',
                  'done': false,
                  'user_id': ?elsewhereAuthor,
                  if (approval)
                    'output': [
                      {
                        'type': 'function_call',
                        'call_id': 'call-1',
                        'name': 'order_groceries',
                        'arguments': '{}',
                        'status': 'requires_approval',
                      },
                    ],
                },
              },
            },
            'currentId': elsewhere ? 'a2' : 'a1',
          },
        },
        createdAt: 100,
        updatedAt: 7000,
      );
      if (elsewhere && elsewhereRuns && !approval) {
        server.runTask(chatId, 'task-elsewhere');
      }
      await PullSync(
        client: client,
        db: db,
        locks: chatLocks,
        remapper: remapper,
      ).pullChat(chatId);
    }

    /// The other device's answer ends: its task is gone, its copy finished.
    void finishElsewhere() {
      server.endTask(chatId, 'task-elsewhere');
      final blob = server.getChatById(chatId)!['chat'] as Map<String, dynamic>;
      ((blob['history'] as Map)['messages'] as Map)['a2'] as Map
        ..['content'] = 'Eggs, flour.'
        ..['done'] = true;
      server.seedChat(id: chatId, blob: blob, createdAt: 100, updatedAt: 7001);
    }

    Future<MessageRow> answerHere() async =>
        (await db.messagesDao.getMessage(chatId, 'a1'))!;

    Future<MessageRowData> answerWith(Map<String, dynamic> fields) async {
      final row = await answerHere();
      final payload = <String, dynamic>{
        ...jsonDecode(row.payload) as Map<String, dynamic>,
        ...fields,
      };
      return MessageRowData(
        id: row.id,
        chatId: chatId,
        parentId: row.parentId,
        role: row.role,
        content: payload['content'] as String,
        model: row.model,
        createdAt: row.createdAt,
        orderIndex: row.orderIndex,
        payload: payload,
      );
    }

    /// The answer as the core stores one the server stopped in the middle
    /// of: finished, with [text] and the connection-lost error, as an edit.
    /// Its stored `output` goes, as the settle drops one the answer it keeps
    /// does not carry.
    Future<void> settleCutOff([String text = kept]) async {
      final answer = await answerWith({
        'content': text,
        'done': true,
        'error': {'content': lost},
        'metadata': {kSettledHereMetadataKey: true},
      });
      answer.payload.remove('output');
      await db.chatsDao.appendMessagesWithUpdateOp(
        chatId: chatId,
        messages: [answer],
        updatedAt: 7000,
        enqueueCompletion: false,
      );
    }

    /// The answer as the core stores one stopped while the server was away:
    /// finished with [text] on this device alone, marked stopped here, its
    /// chat's update queued.
    Future<void> stopHere(String text) async {
      await db.messagesDao.upsertLocalEcho(
        await answerWith({
          'content': text,
          'done': true,
          'metadata': {
            kStoppedHereMetadataKey: true,
            kSettledHereMetadataKey: true,
          },
        }),
        keepDirty: true,
      );
      await db.outboxDao.enqueue(kind: OutboxKind.updateChat, chatId: chatId);
    }

    Map<String, dynamic> onServer(String id) =>
        ((server.getChatById(chatId)!['chat'] as Map)['history']
                as Map)['messages'][id]
            as Map<String, dynamic>;

    /// A later pull of the chat, read here before the server's clock moved
    /// on and the push landed.
    Future<Conversation> pulled() async => (await PullSync(
      client: client,
      db: db,
      locks: chatLocks,
      remapper: remapper,
    ).pullChat(chatId))!;

    /// A background sync cycle, which compares the chats' dates.
    Future<void> cycle({SyncApiClient? via, PullFetchMemo? memo}) => PullSync(
      client: via ?? client,
      db: db,
      locks: chatLocks,
      remapper: remapper,
      fetchMemo: memo,
    ).run();

    /// The answer's task writes on after this device last pulled the chat,
    /// read here at [readBefore]; then a save made here lands at 7300, and
    /// the server keeps its fuller answer.
    Future<void> saveOverFullerAnswer({int? readBefore}) async {
      await seed(stored: 'Gales veer');
      final blob = server.getChatById(chatId)!['chat'] as Map<String, dynamic>;
      (((blob['history'] as Map)['messages'] as Map)['a1'] as Map)['content'] =
          kept;
      server.saveFromTask(chatId, blob);
      if (readBefore != null) {
        await db.chatsDao.setLastReadAt(chatId, readBefore);
      }
      serverNow = 7300;
      await db.chatsDao.updateEnvelopeWithOutbox(
        chatId,
        title: const Value('Gale notes'),
        enqueue: true,
      );
      await push.pushUpdateChat(chatId);
      check(onServer('a1')).has((it) => it['content'], 'content').equals(kept);
    }

    /// Reads the chat here, then lets the server's clock move on.
    Future<void> readHere() async {
      await db.chatsDao.setLastReadAt(chatId, 7000);
      serverNow = 7300;
    }

    test('a cut-off answer reaches the server finished, with the text kept '
        'here and its error, the chat stopped first while no task '
        'runs; read here, it stays read, the text its own', () async {
      await seed();
      await settleCutOff();
      await readHere();

      await push.pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals(kept)
        ..has((it) => (it['error'] as Map?)?['content'], 'error').equals(lost);
      check(server.chatStops).deepEquals([chatId]);
      check((await answerHere()).dirty).isFalse();
      check(isConversationUnread(await pulled())).isFalse();
    });

    test('a cut-off answer that holds more than the output stored on the '
        'server clears that output by name', () async {
      // Open WebUI 0.13.5 keeps a stored field an update leaves out, and
      // shows an output's text over the content.
      await seed(
        stored: 'Gales',
        output: [
          {
            'type': 'message',
            'role': 'assistant',
            'content': [
              {'type': 'output_text', 'text': 'Gales'},
            ],
          },
        ],
      );
      await settleCutOff();

      await push.pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it['content'], 'content').equals(kept)
        ..has((it) => it.containsKey('output'), 'sends output').isTrue()
        ..has((it) => it['output'], 'output').isNull();
    });

    test('a cut-off answer with the same text as the output stored on the '
        'server but more reasoning clears that output by name', () async {
      List<Map<String, dynamic>> output(String reasoning) => [
        {
          'type': 'reasoning',
          'summary': [
            {'type': 'summary_text', 'text': reasoning},
          ],
        },
        {
          'type': 'message',
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': 'Gales veer'},
          ],
        },
      ];
      await seed(stored: 'Gales veer', output: output('Fronts turn.'));
      await settleCutOff(
        renderStructuredOutputBlocks(
          parseOpenWebUIStructuredOutput(
            output('Fronts turn the wind, and the sea answers.'),
          ),
        ),
      );

      await push.pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it.containsKey('output'), 'sends output').isTrue()
        ..has((it) => it['output'], 'output').isNull();
    });

    test('a cut-off answer whose unfinished copy on the server holds more '
        'text is finished with the server\'s text and the error here; that '
        'text was never shown here, so the chat goes unread', () async {
      await seed(stored: kept);
      await settleCutOff('Gales veer');
      await readHere();

      await push.pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals(kept)
        ..has((it) => (it['error'] as Map?)?['content'], 'error').equals(lost);
      check((await answerHere()).content).equals(kept);
      check((await db.chatsDao.getChat(chatId))!.heldUnread).isTrue();
      check(isConversationUnread(await pulled())).isTrue();
    });

    for (final landed in [false, true]) {
      test(
        'a message deleted here that the server\'s copy still holds is not '
        'news, its delete ${landed ? 'landed meanwhile' : 'waiting'}',
        () async {
          await seed(stored: kept);
          await readHere();
          await db.chatsDao.deleteMessagesHere(chatId, ['a1'], shown: {'a1'});
          if (landed) {
            await db.delete(db.outboxOps).go();
            db.chatsDao.noteMessageDeletesLanded(chatId, ['a1']);
          }

          await PushSync(
            client: _MergingHistoryClient(server),
            db: db,
            chatLocks: chatLocks,
            folderLocks: folderLocks,
            clock: clock,
            remapper: remapper,
          ).pushUpdateChat(chatId);

          check(onServer('a1')['content']).equals(kept);
          check(isConversationUnread(await pulled())).isFalse();
        },
      );
    }

    test('the server\'s text a push took, read here while the push is on its '
        'way, stays read once it lands', () async {
      await seed(stored: kept);
      await settleCutOff('Gales veer');
      await readHere();
      final holding = _HeldUpdateClient(server);
      final pushing = PushSync(
        client: holding,
        db: db,
        chatLocks: chatLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      );

      final landing = pushing.pushUpdateChat(chatId);
      await holding.sent.future;
      check((await answerHere()).content).equals(kept);
      await db.chatsDao.setLastReadAt(chatId, 7100);
      holding.release.complete();
      await landing;

      check((await db.chatsDao.getChat(chatId))!.heldUnread).isFalse();
      check(isConversationUnread(await pulled())).isFalse();
    });

    test('a finished answer whose copy on the server shows the same text and '
        'a reasoning block more goes as the server\'s; that reasoning was '
        'never shown here, so the chat goes unread', () async {
      await seed(
        stored: kept,
        done: true,
        output: [
          {
            'type': 'reasoning',
            'id': 'r1',
            'summary': [
              {'type': 'summary_text', 'text': 'Warm air rides up first'},
            ],
          },
          {
            'type': 'message',
            'id': 'm1',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'output_text', 'text': kept},
            ],
          },
        ],
      );
      await settleCutOff(kept);
      await readHere();

      await push.pushUpdateChat(chatId);

      check((await answerHere()).content).equals(kept);
      check(isConversationUnread(await pulled())).isTrue();
    });

    test('the server\'s text a failed push took stays news when the push is '
        'sent again and lands', () async {
      await seed(stored: kept);
      await settleCutOff('Gales veer');
      await readHere();
      final dropping = PushSync(
        client: _FirstUpdateFailsClient(server),
        db: db,
        chatLocks: chatLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      );

      await check(dropping.pushUpdateChat(chatId)).throws<StateError>();
      // The fuller answer is stored here now, as if it were this device's.
      check((await answerHere()).content).equals(kept);
      await dropping.pushUpdateChat(chatId);

      check(isConversationUnread(await pulled())).isTrue();
    });

    test('the server\'s text a landed push took stays news through a later '
        'save made here, pushed before any pull', () async {
      await seed(stored: kept);
      await settleCutOff('Gales veer');
      await readHere();
      await push.pushUpdateChat(chatId);

      await db.chatsDao.updateEnvelopeWithOutbox(
        chatId,
        title: const Value('Gale notes'),
        enqueue: true,
      );
      serverNow = 7600;
      await push.pushUpdateChat(chatId);

      check(isConversationUnread(await pulled())).isTrue();
    });

    test('the server\'s text a push took, beside another device\'s message '
        'the server keeps, stays news when the chat is read once the push '
        'lands, before a pull stores that message', () async {
      await seed(stored: kept);
      await settleCutOff('Gales veer');
      // Another device asks on; this one has not pulled the chat since.
      final blob = server.getChatById(chatId)!['chat'] as Map<String, dynamic>;
      final messages = (blob['history'] as Map)['messages'] as Map;
      messages['q2'] = {
        'id': 'q2',
        'parentId': 'a1',
        'childrenIds': <String>[],
        'role': 'user',
        'content': 'Which way do they veer?',
      };
      (messages['a1'] as Map)['childrenIds'] = ['q2'];
      server.saveFromTask(chatId, blob);
      serverNow = 7300;
      final merging = PushSync(
        client: _MergingHistoryClient(server),
        db: db,
        chatLocks: chatLocks,
        folderLocks: folderLocks,
        clock: clock,
        remapper: remapper,
      );

      await merging.pushUpdateChat(chatId);
      check(await db.messagesDao.getMessage(chatId, 'q2')).isNull();
      await db.chatsDao.setLastReadAt(chatId, 7300);

      check(isConversationUnread(await pulled())).isTrue();
    });

    for (final (moment, readAt) in [
      ('in the very second it lands', 7000),
      ('by a clock ahead of the server\'s', 7100),
    ]) {
      test('the server\'s text a push took is news when the chat was read '
          'here $moment, until it is read here again', () async {
        await seed(stored: kept);
        await settleCutOff('Gales veer');
        await db.chatsDao.setLastReadAt(chatId, readAt);

        await push.pushUpdateChat(chatId);

        check(isConversationUnread(await pulled())).isTrue();
        await db.chatsDao.setLastReadAt(chatId, readAt);
        check(isConversationUnread(await pulled())).isFalse();
      });
    }

    test('a push that took the server\'s text, whose landing could not be '
        'stored, keeps its marks: sent again, it leaves the chat '
        'unread', () async {
      await seed(stored: kept);
      await settleCutOff('Gales veer');
      await readHere();

      statements.failing = 'chats SET updated_at';
      await check(push.pushUpdateChat(chatId)).throws<StateError>();
      statements.failing = null;
      final metadata =
          (jsonDecode((await answerHere()).payload) as Map)['metadata'] as Map?;
      check(metadata?[kTakenFromServerMetadataKey]).equals(true);

      await push.pushUpdateChat(chatId);
      check(isConversationUnread(await pulled())).isTrue();
    });

    // The push lands at 7300 by the server's clock.
    for (final (moment, readAt, readOnceLanded, storedBy) in [
      ('before the push', 7000, false, _StoredBy.pull),
      ('in the very second it lands', 7300, false, _StoredBy.pull),
      ('by a clock ahead of the server\'s', 7400, false, _StoredBy.pull),
      (
        'once it lands, before a pull stores that text',
        7300,
        true,
        _StoredBy.pull,
      ),
      (
        'by a clock ahead of the server\'s once it lands, before a pull '
            'stores that text',
        7400,
        true,
        _StoredBy.pull,
      ),
      (
        'once it lands, before a sync cycle stores that text',
        7300,
        true,
        _StoredBy.cycle,
      ),
      (
        'once it lands, before a sync cycle whose window is past the push '
            'stores that text',
        7300,
        true,
        _StoredBy.cycleAfterWindow,
      ),
      (
        'once it lands, before a sync cycle that confirmed a fetch at the '
            'push\'s date stores that text',
        7300,
        true,
        _StoredBy.cycleWithConfirmedFetch,
      ),
    ]) {
      test('an unfinished answer the server goes on writing comes back fuller '
          'from a save made here, the chat read here $moment; that text was '
          'never shown here, so the chat goes unread until it is read here '
          'again', () async {
        await saveOverFullerAnswer(readBefore: readOnceLanded ? null : readAt);
        if (readOnceLanded) {
          // The read covers the older answer, the one stored here.
          check((await answerHere()).content).equals('Gales veer');
          await db.chatsDao.setLastReadAt(chatId, readAt);
        }
        switch (storedBy) {
          case _StoredBy.pull:
            break;
          case _StoredBy.cycle:
            await cycle();
          case _StoredBy.cycleAfterWindow:
            // An archived chat saved later moved the watermark on before a
            // cycle listed this one.
            await db.syncMetaDao.setPullWatermark(
              7300 + kPullOverlapSeconds + 10,
            );
            await cycle();
          case _StoredBy.cycleWithConfirmedFetch:
            var elapsedMs = 0;
            final memo = PullFetchMemo(elapsedMs: () => elapsedMs)
              ..recordFetched(chatId, 7300);
            elapsedMs = kPullOverlapSeconds * 1000;
            memo.recordFetched(chatId, 7300);
            await cycle(memo: memo);
        }
        if (storedBy != _StoredBy.pull) {
          check((await answerHere()).content).equals(kept);
          check((await db.chatsDao.getChat(chatId))!.heldTextAt).isNull();
        }
        final fuller = await pulled();
        check((await answerHere()).content).equals(kept);
        check(isConversationUnread(fuller)).isTrue();
        await db.chatsDao.setLastReadAt(chatId, 7300);
        check(isConversationUnread(await pulled())).isFalse();
      });
    }

    // The push lands at 7300 by the server's clock. With [saveAfter], a save
    // made here lands at 7600, before a pull stores that text; with
    // [written], beside another device's message the server keeps, written
    // at that time.
    for (final (moment, readAt, storedBy, saveAfter, written) in [
      ('once it lands', 7300, _StoredBy.pull, false, null),
      (
        'by a clock behind the server\'s once it lands',
        7100,
        _StoredBy.pull,
        false,
        null,
      ),
      (
        'by a clock ahead of the server\'s once it lands',
        7400,
        _StoredBy.pull,
        false,
        null,
      ),
      (
        'once it lands, before a sync cycle stores that text',
        7300,
        _StoredBy.cycle,
        false,
        null,
      ),
      (
        'once it lands, then a save made here lands before a pull',
        7300,
        _StoredBy.pull,
        true,
        null,
      ),
      (
        'once it lands, then a save made here lands before a pull, beside '
            'another device\'s message written before that read',
        7300,
        _StoredBy.pull,
        true,
        7250,
      ),
      (
        'once it lands, then a save made here lands before a pull, beside '
            'another device\'s message written after that read',
        7300,
        _StoredBy.pull,
        true,
        7500,
      ),
    ]) {
      final news = written != null && written > readAt;
      test('an unfinished answer the server goes on writing comes back fuller '
          'from a save made here; a read on leaving keeps the chat unread, '
          'but the user\'s own Mark as Read $moment ends that, and the chat '
          '${news ? 'goes unread for that message' : 'stays read'} once that '
          'text is stored', () async {
        await saveOverFullerAnswer();
        check((await answerHere()).content).equals('Gales veer');
        await db.chatsDao.setLastReadAt(chatId, readAt);
        check((await db.chatsDao.getChat(chatId))!.heldUnread).isTrue();

        await db.chatsDao.setLastReadAt(chatId, readAt, explicit: true);
        check((await db.chatsDao.getChat(chatId))!.heldUnread).isFalse();
        if (written != null) {
          final blob =
              server.getChatById(chatId)!['chat'] as Map<String, dynamic>;
          final messages = (blob['history'] as Map)['messages'] as Map;
          messages['q2'] = {
            'id': 'q2',
            'parentId': 'a1',
            'childrenIds': <String>[],
            'role': 'user',
            'content': 'Which way do they veer?',
            'timestamp': written,
          };
          (messages['a1'] as Map)['childrenIds'] = ['q2'];
          server.saveFromTask(chatId, blob);
        }
        if (saveAfter) {
          serverNow = 7600;
          await db.chatsDao.updateEnvelopeWithOutbox(
            chatId,
            title: const Value('Gale log'),
            enqueue: true,
          );
          await PushSync(
            client: _MergingHistoryClient(server),
            db: db,
            chatLocks: chatLocks,
            folderLocks: folderLocks,
            clock: clock,
            remapper: remapper,
          ).pushUpdateChat(chatId);
          check((await db.chatsDao.getChat(chatId))!.heldUnread).equals(news);
        }
        if (storedBy == _StoredBy.cycle) {
          await cycle();
          check((await answerHere()).content).equals(kept);
          check((await db.chatsDao.getChat(chatId))!.heldTextAt).isNull();
        }
        final fuller = await pulled();
        check((await answerHere()).content).equals(kept);
        check(isConversationUnread(fuller)).equals(news);
      });
    }

    test('a chat held for the server\'s text that the server no longer has '
        'is read from the server once, not on every cycle', () async {
      await saveOverFullerAnswer();
      server.deleteChat(chatId);
      final counting = _CountingReadsClient(server);

      await cycle(via: counting);
      check(counting.chatReads).equals(1);
      check((await db.chatsDao.getChat(chatId))!.heldTextAt).isNull();
      await cycle(via: counting);
      check(counting.chatReads).equals(1);
    });

    test('with a task running in the chat (another device answering), no '
        'stop is asked, neither answer the server holds is touched, and the '
        'push stays owed until the task ends', () async {
      await seed(elsewhere: true);
      await settleCutOff();

      await check(push.pushUpdateChat(chatId))
          .throws<OutboxDeferralException>();

      check(server.chatStops).isEmpty();
      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(false)
        ..has((it) => it['content'], 'content').equals('');
      check(onServer('a2'))
        ..has((it) => it['done'], 'done').equals(false)
        ..has((it) => it['content'], 'content').equals('Eggs,');
      check((await answerHere()).dirty).isTrue();

      finishElsewhere();
      await push.pushUpdateChat(chatId);

      check(server.chatStops).deepEquals([chatId]);
      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals(kept);
      check(onServer('a2'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals('Eggs, flour.');
    });

    test('with an answer in the chat waiting for a tool\'s approval, no stop '
        'is asked, which would refuse the call, and the push stays '
        'owed', () async {
      await seed(elsewhere: true, approval: true);
      await settleCutOff();

      await check(push.pushUpdateChat(chatId))
          .throws<OutboxDeferralException>();

      check(server.chatStops).isEmpty();
      check(onServer('a2'))
        ..has((it) => it['done'], 'done').equals(false)
        ..has(
          (it) => ((it['output'] as List).single as Map)['status'],
          'status',
        ).equals('requires_approval');
      check(onServer('a1')).has((it) => it['done'], 'done').equals(false);
    });

    test('a cut-off answer whose unfinished copy on the server holds as much '
        'text and more of its reasoning is stored with that copy\'s output, '
        'as it is sent', () async {
      final output = [
        {
          'type': 'reasoning',
          'summary': [
            {'type': 'summary_text', 'text': 'Fronts turn the wind.'},
          ],
        },
        {
          'type': 'message',
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': 'Gales veer'},
          ],
        },
      ];
      await seed(stored: 'Gales veer', output: output);
      await settleCutOff('Gales veer');

      await push.pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['output'], 'output').isA<List>().deepEquals(output);
      check((jsonDecode((await answerHere()).payload) as Map)['output'])
          .isA<List>()
          .deepEquals(output);
    });

    test('an answer stopped here whose stop the server took, with its answer '
        'then lost, keeps its text: the server\'s copy, finished and empty, '
        'takes it', () async {
      // The stop was taken and the answer finished with what the server had
      // stored, but its response, or this device, was gone before the
      // answer was stored here.
      await seed(done: true);
      await stopHere('Gales veer');

      await push.pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals('Gales veer');
      check(server.chatStops).isEmpty();
      final row = await answerHere();
      check(row.content).equals('Gales veer');
      check(
        (jsonDecode(row.payload) as Map)['metadata']?[kStoppedHereMetadataKey],
      ).isNull();
    });

    for (final approval in [false, true]) {
      test('an answer stopped here keeps its finish, on this device alone, '
          'over the server\'s unfinished copy with some text, while '
          '${approval ? 'an answer waits for a tool\'s approval' : 'a task runs'} '
          'in the chat', () async {
        await seed(stored: 'Gales', elsewhere: true, approval: approval);
        await stopHere('Gales veer as the warm front passes');

        await check(push.pushUpdateChat(chatId))
            .throws<OutboxDeferralException>();

        check(server.chatStops).isEmpty();
        check(onServer('a1'))
          ..has((it) => it['done'], 'done').equals(false)
          ..has((it) => it['content'], 'content').equals('Gales');
        final row = await answerHere();
        check(row.content).equals('Gales veer as the warm front passes');
        check(
          (jsonDecode(row.payload)
              as Map)['metadata']?[kStoppedHereMetadataKey],
        ).equals(true);
      });
    }

    test('a cut-off answer whose tool call was approved before the server '
        'stopped is finished there: it waits for no approval', () async {
      await seed(
        output: [
          {
            'type': 'function_call',
            'call_id': 'call-1',
            'name': 'trail_weather',
            'arguments': '{}',
            'status': 'queued',
            'approved': true,
          },
        ],
      );
      await settleCutOff();

      await push.pushUpdateChat(chatId);

      check(server.chatStops).deepEquals([chatId]);
      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals(kept);
    });

    PushSync pushWith(SyncApiClient client) => PushSync(
      client: client,
      db: db,
      chatLocks: chatLocks,
      folderLocks: folderLocks,
      clock: clock,
      remapper: remapper,
    );

    // Another device finishes the answer, with more of it, after this push
    // read the chat and before its stop: the stop leaves that answer alone.
    for (final stopped in [false, true]) {
      test('${stopped ? 'an answer stopped here' : 'a cut-off answer'} '
          'another device finishes as the stop is asked keeps that fuller '
          'answer: the push reads the chat again after the stop', () async {
        await seed();
        if (stopped) {
          await stopHere('Gales veer');
        } else {
          await settleCutOff('Gales veer');
        }
        final client = _StopHookClient(server)
          ..beforeStop = () {
            final blob =
                server.getChatById(chatId)!['chat'] as Map<String, dynamic>;
            ((blob['history'] as Map)['messages'] as Map)['a1'] = {
              ...onServer('a1'),
              'content': kept,
              'done': true,
            };
            server.saveFromTask(chatId, blob);
          };

        await pushWith(client).pushUpdateChat(chatId);

        check(onServer('a1'))
          ..has((it) => it['done'], 'done').equals(true)
          ..has((it) => it['content'], 'content').equals(kept);
        check((await answerHere()).content).equals(kept);
      });
    }

    test('another answer the stop finishes keeps the text the server holds, '
        'over the empty placeholder this device has of it', () async {
      await seed(elsewhere: true, elsewhereRuns: false);
      final placeholder = (await db.messagesDao.getMessage(chatId, 'a2'))!;
      await db.messagesDao.upsertLocalEcho(
        MessageRowData(
          id: 'a2',
          chatId: chatId,
          parentId: 'q2',
          role: 'assistant',
          content: '',
          createdAt: placeholder.createdAt,
          orderIndex: placeholder.orderIndex,
          payload: {
            'id': 'a2',
            'parentId': 'q2',
            'childrenIds': <String>[],
            'role': 'assistant',
            'content': '',
          },
        ),
      );
      await settleCutOff();

      await push.pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals(kept);
      check(onServer('a2'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals('Eggs,');
      check((await db.messagesDao.getMessage(chatId, 'a2'))!.content)
          .equals('Eggs,');
    });

    test('another answer the stop finishes keeps the text the server holds '
        'when the read after the stop fails and the push runs again', () async {
      await seed(elsewhere: true, elsewhereRuns: false);
      final placeholder = (await db.messagesDao.getMessage(chatId, 'a2'))!;
      await db.messagesDao.upsertLocalEcho(
        MessageRowData(
          id: 'a2',
          chatId: chatId,
          parentId: 'q2',
          role: 'assistant',
          content: '',
          createdAt: placeholder.createdAt,
          orderIndex: placeholder.orderIndex,
          payload: {
            'id': 'a2',
            'parentId': 'q2',
            'childrenIds': <String>[],
            'role': 'assistant',
            'content': '',
          },
        ),
      );
      await settleCutOff();
      final client = _StopHookClient(server)..failReadAfterStop = true;

      await check(pushWith(client).pushUpdateChat(chatId)).throws<StateError>(
        (it) => it
            .has((error) => error.message, 'message')
            .equals('the chat could not be read after the stop'),
      );
      check(onServer('a2'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals('Eggs,');

      await pushWith(client).pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals(kept);
      check(onServer('a2'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals('Eggs,');
      check((await db.messagesDao.getMessage(chatId, 'a2'))!.content)
          .equals('Eggs,');
    });

    test('another answer the server finished before the stop keeps its text '
        'over the empty placeholder this device has of it', () async {
      await seed(elsewhere: true, elsewhereRuns: false);
      finishElsewhere();
      final placeholder = (await db.messagesDao.getMessage(chatId, 'a2'))!;
      await db.messagesDao.upsertLocalEcho(
        MessageRowData(
          id: 'a2',
          chatId: chatId,
          parentId: 'q2',
          role: 'assistant',
          content: '',
          createdAt: placeholder.createdAt,
          orderIndex: placeholder.orderIndex,
          payload: {
            'id': 'a2',
            'parentId': 'q2',
            'childrenIds': <String>[],
            'role': 'assistant',
            'content': '',
          },
        ),
      );
      await stopHere('Gales veer');

      await push.pushUpdateChat(chatId);

      check(server.chatStops).deepEquals([chatId]);
      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals('Gales veer');
      check(onServer('a2'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals('Eggs, flour.');
      check((await db.messagesDao.getMessage(chatId, 'a2'))!.content)
          .equals('Eggs, flour.');
    });

    test('a stop the server took counts as a push that landed, even when the '
        'update after it fails: a copy read before it is older', () async {
      await seed();
      await settleCutOff();
      late int readBeforeStop;
      final client = _StopHookClient(server)
        ..failAfterStop = true
        ..beforeStop = () {
          readBeforeStop = db.chatsDao.pushVersion(chatId);
        };

      await check(pushWith(client).pushUpdateChat(chatId)).throws<StateError>(
        (it) => it
            .has((error) => error.message, 'message')
            .equals('connection reset after the stop'),
      );

      check(db.chatsDao.pushVersion(chatId)).isGreaterThan(readBeforeStop);
    });

    // The push takes the server's fuller finished copy, and its update fails.
    // Another device then sends the server more of the answer.
    for (final pulled in [false, true]) {
      test('a settled answer that took the server\'s fuller copy keeps '
          'giving way to more, after its update failed'
          '${pulled ? ' and a pull' : ''}', () async {
        await seed(stored: 'Gales veer', done: true);
        await db.chatsDao.appendMessagesWithUpdateOp(
          chatId: chatId,
          messages: [
            await answerWith({
              'content': 'Gales',
              'done': true,
              'error': {'content': lost},
              'metadata': {kSettledHereMetadataKey: true},
            }),
          ],
          updatedAt: 7000,
          enqueueCompletion: false,
        );
        client.failWriteIds.add(chatId);
        await check(push.pushUpdateChat(chatId)).throws<StateError>();
        check((await answerHere()).content).equals('Gales veer');

        final blob =
            server.getChatById(chatId)!['chat'] as Map<String, dynamic>;
        ((blob['history'] as Map)['messages'] as Map)['a1'] = {
          ...onServer('a1'),
          'content': 'Gales veer as the front passes',
        };
        server.saveFromTask(chatId, blob);
        client.failWriteIds.clear();
        if (pulled) {
          await PullSync(
            client: client,
            db: db,
            locks: chatLocks,
            remapper: remapper,
          ).pullChat(chatId);
        }
        await push.pushUpdateChat(chatId);

        check(onServer('a1'))
            .has((it) => it['content'], 'content')
            .equals('Gales veer as the front passes');
        check((await answerHere()).content)
            .equals('Gales veer as the front passes');
      });
    }

    // A copy the server saved while the answer streamed carries no `done`.
    // Open WebUI's guard does not keep it, and its stop leaves it as it is.
    for (final running in [false, true]) {
      test(
        'an answer stopped here whose server copy says neither done nor '
        'not done ${running ? 'stays owed while a task runs' : 'is sent, once no task runs'}',
        () async {
          await seed(stored: 'Gales', done: null, elsewhere: running);
          await stopHere('Gales veer as the warm front passes');

          if (running) {
            await check(push.pushUpdateChat(chatId))
                .throws<OutboxDeferralException>();
            check(onServer('a1'))
                .has((it) => it['content'], 'content')
                .equals('Gales');
            check(
              (jsonDecode((await answerHere()).payload)
                  as Map)['metadata']?[kStoppedHereMetadataKey],
            ).equals(true);
          } else {
            await push.pushUpdateChat(chatId);
            check(onServer('a1'))
              ..has((it) => it['done'], 'done').equals(true)
              ..has(
                (it) => it['content'],
                'content',
              ).equals('Gales veer as the warm front passes');
          }
        },
      );
    }

    test('another person\'s answer waiting for a tool\'s approval does not '
        'hold this account\'s answer back: the stop leaves theirs', () async {
      await seed(
        elsewhere: true,
        approval: true,
        elsewhereAuthor: 'user-other',
      );
      await settleCutOff();

      await push.pushUpdateChat(chatId);

      check(server.chatStops).deepEquals([chatId]);
      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals(kept);
      check(onServer('a2'))
        ..has((it) => it['done'], 'done').equals(false)
        ..has(
          (it) => ((it['output'] as List).single as Map)['status'],
          'status',
        ).equals('requires_approval');
    });

    test('a stop that fails leaves the push owed, and the next push asks it '
        'again', () async {
      await seed();
      await settleCutOff();
      client.failChatStopIds.add(chatId);

      await check(push.pushUpdateChat(chatId)).throws<StateError>(
        (it) => it
            .has((error) => error.message, 'message')
            .equals('injected chat stop failure ($chatId)'),
      );
      check(onServer('a1')).has((it) => it['done'], 'done').equals(false);
      check((await answerHere()).dirty).isTrue();

      client.failChatStopIds.clear();
      await push.pushUpdateChat(chatId);
      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals(kept);
    });

    test('an answer stopped here while the server was away has its stop '
        'asked again once the server is back, with no task running, and '
        'reaches the server finished with the text kept here', () async {
      await seed();
      await stopHere('Gales veer');

      await push.pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals('Gales veer');
      check(server.chatStops).deepEquals([chatId]);
      final row = await answerHere();
      check(row.content).equals('Gales veer');
      check(
        (jsonDecode(row.payload) as Map)['metadata']?[kStoppedHereMetadataKey],
      ).isNull();
      check(row.dirty).isFalse();
    });

    test('an answer stopped here whose unfinished copy on the server holds '
        'more text is finished with the server\'s text', () async {
      await seed(stored: kept);
      await stopHere('Gales veer');

      await push.pushUpdateChat(chatId);

      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(true)
        ..has((it) => it['content'], 'content').equals(kept);
      check((await answerHere()).content).equals(kept);
    });

    test('an answer stopped here, with a task running in the chat, asks no '
        'stop, stays stopped here and on this device alone, and leaves the '
        'push owed', () async {
      await seed(elsewhere: true);
      await stopHere('Gales veer');

      await check(push.pushUpdateChat(chatId))
          .throws<OutboxDeferralException>();

      check(server.chatStops).isEmpty();
      check(onServer('a1'))
        ..has((it) => it['done'], 'done').equals(false)
        ..has((it) => it['content'], 'content').equals('');
      check(onServer('a2'))
        ..has((it) => it['done'], 'done').equals(false)
        ..has((it) => it['content'], 'content').equals('Eggs,');
      final row = await answerHere();
      check(row.content).equals('Gales veer');
      check(
        (jsonDecode(row.payload) as Map)['metadata']?[kStoppedHereMetadataKey],
      ).equals(true);
    });
  });

  group('pushDeleteChat', () {
    test('confirms server delete then purges local rows', () async {
      server.seedChat(
        id: 'srv-del',
        blob: {
          'title': 'd',
          'history': {'messages': {}, 'currentId': null},
        },
        createdAt: 1,
        updatedAt: 2,
      );
      await seedLocalChat(db, id: 'srv-del', messageCount: 2);

      await push.pushDeleteChat('srv-del');

      check(server.getChatById('srv-del')).isNull();
      check(await db.chatsDao.getChat('srv-del')).isNull();
      check(await db.messagesDao.getForChat('srv-del')).isEmpty();
    });

    test('purges parked outbox ops for the deleted chat', () async {
      server.seedChat(
        id: 'srv-del-parked',
        blob: {
          'title': 'd',
          'history': {'messages': {}, 'currentId': null},
        },
        createdAt: 1,
        updatedAt: 2,
      );
      await seedLocalChat(db, id: 'srv-del-parked', messageCount: 1);
      await db
          .into(db.outboxOps)
          .insert(
            OutboxOpsCompanion.insert(
              kind: OutboxKind.updateChat.name,
              chatId: const Value('srv-del-parked'),
              status: const Value(OutboxStatus.failed),
              attempts: const Value(5),
              lastError: const Value('parked update'),
            ),
          );

      await push.pushDeleteChat('srv-del-parked');

      check(await db.chatsDao.getChat('srv-del-parked')).isNull();
      final remaining = await (db.select(
        db.outboxOps,
      )..where((t) => t.chatId.equals('srv-del-parked'))).get();
      check(remaining).isEmpty();
    });

    test(
      '404 (already gone) still purges local rows without throwing',
      () async {
        await seedLocalChat(db, id: 'srv-gone', messageCount: 1);
        // No server chat -> deleteChat returns false; purge proceeds.
        await push.pushDeleteChat('srv-gone');
        check(await db.chatsDao.getChat('srv-gone')).isNull();
      },
    );

    test('terminal 403 propagates and leaves local rows intact', () async {
      server.seedChat(
        id: 'srv-perm',
        blob: {
          'title': 'p',
          'history': {'messages': {}, 'currentId': null},
        },
        createdAt: 1,
        updatedAt: 2,
      );
      await seedLocalChat(db, id: 'srv-perm', messageCount: 1);
      client.terminalWriteIds.add('srv-perm');

      await check(push.pushDeleteChat('srv-perm')).throws<Exception>();
      // Rows NOT purged (drainer would park the op; tombstone stays).
      check(await db.chatsDao.getChat('srv-perm')).isNotNull();
    });
  });

  group('pushFolderUpsert / pushFolderDelete', () {
    test(
      'local folder create -> server create + remap + dirty clear',
      () async {
        const localId = 'local:fold';
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: localId,
                name: 'Work',
                createdAt: 100,
                updatedAt: 200,
                dirty: const Value(true),
              ),
            );

        await push.pushFolderUpsert(<String, dynamic>{
          'folderId': localId,
          'name': 'Work',
          'parentId': null,
          'data': {
            'files': ['file-1'],
          },
          'meta': {'color': '#336699'},
          'createIfAbsent': true,
        });

        // Local folder remapped to a server id; exactly one folder row, not
        // dirty.
        final folders = await db.select(db.folders).get();
        check(folders.length).equals(1);
        check(folders.single.id.startsWith('local:')).isFalse();
        check(folders.single.dirty).isFalse();
        final serverFolder = server.getFolders().single;
        check(serverFolder['name']).equals('Work');
        check(serverFolder['data']).isA<Map<String, dynamic>>().deepEquals({
          'files': ['file-1'],
        });
        check(serverFolder['meta'])
            .isA<Map<String, dynamic>>()
            .deepEquals({'color': '#336699'});
      },
    );

    test(
      'local folder create defers while its parent is still local',
      () async {
        const localId = 'local:child-folder';
        const parentId = 'local:parent-folder';
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: localId,
                name: 'Child',
                parentId: const Value(parentId),
                createdAt: 100,
                updatedAt: 200,
                dirty: const Value(true),
              ),
            );

        await check(
          push.pushFolderUpsert(<String, dynamic>{
            'folderId': localId,
            'name': 'Child',
            'parentId': parentId,
            'createIfAbsent': true,
          }),
        ).throws<OutboxDeferralException>();

        check(server.getFolders()).isEmpty();
        final row = await db.foldersDao.getFolder(localId);
        check(row).isNotNull();
        check(row!.dirty).isTrue();
      },
    );

    test('local folder create rejects a missing folder name', () async {
      await check(
        push.pushFolderUpsert(<String, dynamic>{
          'folderId': 'local:missing-name',
          'createIfAbsent': true,
        }),
      ).throws<SyncTerminalException>();

      check(server.getFolders()).isEmpty();
    });

    test('existing folder update pushes name + parent', () async {
      final created = server.createFolder(name: 'Old');
      final id = created['id'] as String;
      await db
          .into(db.folders)
          .insert(
            FoldersCompanion.insert(
              id: id,
              name: 'New',
              parentId: const Value('parent-x'),
              createdAt: 1,
              updatedAt: 2,
              dirty: const Value(true),
            ),
          );

      await push.pushFolderUpsert(<String, dynamic>{
        'folderId': id,
        'name': 'New',
        'parentId': 'parent-x',
        'createIfAbsent': false,
      });

      final stored = server.getFolders().firstWhere((f) => f['id'] == id);
      check(stored['name']).equals('New');
      check(stored['parent_id']).equals('parent-x');
      check((await db.select(db.folders).get()).single.dirty).isFalse();
    });

    test('existing folder update 404 purges the local row', () async {
      await db
          .into(db.folders)
          .insert(
            FoldersCompanion.insert(
              id: 'missing-folder',
              name: 'Ghost',
              createdAt: 1,
              updatedAt: 2,
              dirty: const Value(true),
            ),
          );
      await seedParkedFolderOp(db, 'missing-folder');

      await push.pushFolderUpsert(<String, dynamic>{
        'folderId': 'missing-folder',
        'name': 'Ghost',
        'createIfAbsent': false,
      });

      final row = await db.foldersDao.getFolder('missing-folder');
      check(row).isNull();
      check(await outboxOpsForChat(db, 'missing-folder')).isEmpty();
    });

    test('existing folder parent update 404 purges the local row', () async {
      await db
          .into(db.folders)
          .insert(
            FoldersCompanion.insert(
              id: 'missing-parent-folder',
              name: 'Ghost',
              createdAt: 1,
              updatedAt: 2,
              dirty: const Value(true),
            ),
          );
      await seedParkedFolderOp(db, 'missing-parent-folder');

      await push.pushFolderUpsert(<String, dynamic>{
        'folderId': 'missing-parent-folder',
        'parentId': 'parent-x',
        'createIfAbsent': false,
      });

      final row = await db.foldersDao.getFolder('missing-parent-folder');
      check(row).isNull();
      check(await outboxOpsForChat(db, 'missing-parent-folder')).isEmpty();
    });

    test(
      'existing folder parent update defers while parent is still local',
      () async {
        final created = server.createFolder(name: 'Old');
        final id = created['id'] as String;
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: id,
                name: 'Old',
                createdAt: 1,
                updatedAt: 2,
                dirty: const Value(true),
              ),
            );

        await check(
          push.pushFolderUpsert(<String, dynamic>{
            'folderId': id,
            'parentId': 'local:parent-folder',
            'createIfAbsent': false,
          }),
        ).throws<OutboxDeferralException>();

        final stored = server.getFolders().firstWhere((f) => f['id'] == id);
        check(stored['parent_id']).isNull();
        final row = await db.foldersDao.getFolder(id);
        check(row).isNotNull();
        check(row!.dirty).isTrue();
      },
    );

    test(
      'folder delete uses delete_contents=false and purges the row',
      () async {
        final created = server.createFolder(name: 'Doomed');
        final id = created['id'] as String;
        // A chat inside the folder must survive (re-parented to root).
        server.seedChat(
          id: 'kept',
          blob: {
            'title': 'k',
            'history': {'messages': {}, 'currentId': null},
          },
          createdAt: 1,
          updatedAt: 2,
          folderId: id,
        );
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: id,
                name: 'Doomed',
                createdAt: 1,
                updatedAt: 2,
              ),
            );

        await push.pushFolderDelete(id);

        // Folder gone server-side + locally; the contained chat survived.
        check(server.getFolders().where((f) => f['id'] == id)).isEmpty();
        check(server.getChatById('kept')).isNotNull();
        check(server.getChatById('kept')!['folder_id']).isNull();
        check((await db.select(db.folders).get()).where((f) => f.id == id))
            .isEmpty();
      },
    );

    test('folder delete purges parked outbox ops for the folder', () async {
      final created = server.createFolder(name: 'Parked');
      final id = created['id'] as String;
      await db
          .into(db.folders)
          .insert(
            FoldersCompanion.insert(
              id: id,
              name: 'Parked',
              createdAt: 1,
              updatedAt: 2,
              deleted: const Value(true),
              dirty: const Value(true),
            ),
          );
      await seedParkedFolderOp(db, id);

      await push.pushFolderDelete(id);

      check(await db.foldersDao.getFolder(id)).isNull();
      check(await outboxOpsForChat(db, id)).isEmpty();
    });

    test(
      'folder delete treats an already-gone server folder as success',
      () async {
        await db
            .into(db.folders)
            .insert(
              FoldersCompanion.insert(
                id: 'missing-folder',
                name: 'Missing',
                createdAt: 1,
                updatedAt: 2,
                deleted: const Value(true),
                dirty: const Value(true),
              ),
            );

        await push.pushFolderDelete('missing-folder');

        check(await db.foldersDao.getFolder('missing-folder')).isNull();
      },
    );
  });
}

class _RecordingChatLocks extends ConversationLocks {
  final List<String> keys = <String>[];
  final List<Set<String>> activeSnapshots = <Set<String>>[];
  final Set<String> _active = <String>{};

  @override
  Future<T> runExclusive<T>(String chatId, Future<T> Function() action) {
    keys.add(chatId);
    return super.runExclusive(chatId, () async {
      _active.add(chatId);
      activeSnapshots.add(Set<String>.of(_active));
      try {
        return await action();
      } finally {
        _active.remove(chatId);
      }
    });
  }
}

/// ChatLocks exposes `isIdle`; helper keeps call sites tidy.
bool locksIdle(ChatLocks locks) => locks.isIdle;

/// What stores the server's text a push left unstored here.
enum _StoredBy {
  /// A pull of the chat by name.
  pull,

  /// A sync cycle.
  cycle,

  /// A sync cycle whose window is already past the push.
  cycleAfterWindow,

  /// A sync cycle that already confirmed a fetch at the push's date.
  cycleWithConfirmedFetch,
}
