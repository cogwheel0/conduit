import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/deletion_reconcile.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// A chat deleted, archived or pinned here while a pull holds what it read
/// before then: what it read does not undo the change.
void main() {
  late FakeOpenWebUiServer server;
  late AppDatabase db;
  late ConversationLocks locks;
  late _HeldClient client;
  late PullSync pull;

  setUp(() {
    server = FakeOpenWebUiServer();
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    locks = ConversationLocks();
    client = _HeldClient(server);
    pull = PullSync(client: client, db: db, locks: locks);
  });

  void seed({
    bool archived = false,
    int updatedAt = 100,
    String title = 'Kite festival',
  }) => server.seedChat(
    id: 'chat-kite',
    blob: {
      'title': title,
      'history': {
        'currentId': 'q1',
        'messages': {
          'q1': {
            'id': 'q1',
            'parentId': null,
            'childrenIds': <String>[],
            'role': 'user',
            'content': 'When is the kite festival?',
            'timestamp': 1001,
          },
        },
      },
    },
    archived: archived,
    createdAt: 100,
    updatedAt: updatedAt,
  );

  // As `changeOpenWebUiChatOnServer` does: noted once the server has
  // answered, then stored, in the chat's lock.
  Future<void> changeHere(
    void Function() onServer,
    Future<void> Function() store,
  ) => locks.runExclusive('chat-kite', () async {
    onServer();
    db.chatsDao.noteEnvelopeChanged('chat-kite');
    await store();
  });
  Future<void> deleteHere() => changeHere(
    () => server.deleteChat('chat-kite'),
    () => db.chatsDao.hardDelete('chat-kite'),
  );
  Future<void> foundGone() async {
    server.deleteChat('chat-kite');
    final check = DeletionReconcile(
      client: client,
      db: db,
      locks: locks,
      clock: const SystemSyncClock(),
    );
    await check.run(ReconcileReason.manualRefresh);
  }

  test('a pull of a chat that was read before the list told its new title '
      'keeps that title', () async {
    seed();
    server.seedChat(
      id: 'chat-later',
      blob: {'title': 'Lanterns'},
      createdAt: 100000,
      updatedAt: 100000,
    );
    await pull.run();
    final held = client.holdChat();
    final pulling = pull.pullChat('chat-kite');
    await held.taken;

    seed(title: 'Kites');
    final reads = client.chatFetchStarts.length;
    await pull.run();
    // The list alone told of it.
    check(client.chatFetchStarts.skip(reads)).not(
      (it) => it.contains('chat-kite'),
    );
    check((await db.chatsDao.getChat('chat-kite'))!.title).equals('Kites');
    held.release();
    await pulling;

    check((await db.chatsDao.getChat('chat-kite'))!.title).equals('Kites');
  });

  test('an archived chat older than the last pull has the title the list '
      'tells', () async {
    seed(archived: true);
    server.seedChat(
      id: 'chat-later',
      blob: {'title': 'Lanterns'},
      archived: true,
      createdAt: 100000,
      updatedAt: 100000,
    );
    server.seedChat(
      id: 'chat-between',
      blob: {'title': 'Drums'},
      archived: true,
      createdAt: 200,
      updatedAt: 200,
    );
    await pull.run();
    seed(archived: true, title: 'Kites');
    await pull.run();

    check((await db.chatsDao.getChat('chat-kite'))!.title).equals('Kites');
  });

  for (final (how, fetch) in <(String, Future<void> Function())>[
    ('a pull of the chat', () => pull.pullChat('chat-kite')),
    ('a sync cycle', () => pull.run()),
  ]) {
    for (final (where, delete) in <(String, Future<void> Function())>[
      ('here', deleteHere),
      ('on another device, and found gone', foundGone),
    ]) {
      test('$how that read a chat before it was deleted $where does not '
          'bring it back', () async {
        seed();
        await pull.run();
        final readsBefore = client.chatFetchStarts.length;
        final held = client.holdChat();

        final pulling = fetch();
        await held.taken;
        await delete();
        check(await db.chatsDao.getChat('chat-kite')).isNull();
        held.release();
        await pulling;

        check(await db.chatsDao.getChat('chat-kite')).isNull();
        // Nor asks for it again, which the server refuses.
        check(client.chatFetchStarts.skip(readsBefore)).length.equals(1);

        // Restored on the server, it is listed again.
        seed(updatedAt: 200);
        await pull.pullChat('chat-kite');
        check(await db.chatsDao.getChat('chat-kite')).isNotNull();
      });
    }

    for (final (what, here, elsewhere, store)
        in <
          (String, void Function(), void Function(), Future<void> Function())
        >[
          (
            'archived here',
            () => server.toggleArchive('chat-kite'),
            () => server.togglePin('chat-kite'),
            () => db.chatsDao.updateEnvelope(
              'chat-kite',
              archived: const Value(true),
            ),
          ),
          (
            'pinned here',
            () => server.togglePin('chat-kite'),
            () => server.toggleArchive('chat-kite'),
            () => db.chatsDao.updateEnvelope(
              'chat-kite',
              pinned: const Value(true),
            ),
          ),
        ]) {
      test('$how that read a chat before it was $what takes what another '
          'device changed', () async {
        seed();
        await pull.run();
        seed(updatedAt: 200);
        elsewhere();
        final held = client.holdChat();

        final pulling = fetch();
        await held.taken;
        await changeHere(here, store);
        held.release();
        await pulling;

        final stored = (await db.chatsDao.getChat('chat-kite'))!;
        check(stored.archived).isTrue();
        check(stored.pinned).isTrue();
      });
    }

    test('$how that read a chat before its share link changed here takes a '
        'pin made on another device', () async {
      seed();
      await pull.run();
      seed(updatedAt: 200);
      server.togglePin('chat-kite');
      final held = client.holdChat();

      final pulling = fetch();
      await held.taken;
      await changeHere(
        () {},
        () => db.chatsDao.updateEnvelope(
          'chat-kite',
          shareId: const Value('share-here'),
        ),
      );
      held.release();
      await pulling;

      final stored = (await db.chatsDao.getChat('chat-kite'))!;
      check(stored.pinned).isTrue();
      check(stored.shareId).equals('share-here');
    });

    test('$how that read a chat not stored yet before it was pinned here '
        'stores it, pinned', () async {
      seed();
      final held = client.holdChat();

      final pulling = fetch();
      await held.taken;
      await changeHere(
        () => server.togglePin('chat-kite'),
        () =>
            db.chatsDao.updateEnvelope('chat-kite', pinned: const Value(true)),
      );
      held.release();
      await pulling;

      check((await db.chatsDao.getChat('chat-kite'))!.pinned).isTrue();
    });

    test('$how that read a chat before it was archived and pinned here '
        'leaves both', () async {
      seed();
      await pull.run();
      // News of it, from another device: the copy is not the one stored.
      seed(updatedAt: 200);
      final held = client.holdChat();

      final pulling = fetch();
      await held.taken;
      await changeHere(
        () => server
          ..toggleArchive('chat-kite')
          ..togglePin('chat-kite'),
        () => db.chatsDao.updateEnvelope(
          'chat-kite',
          archived: const Value(true),
          pinned: const Value(true),
        ),
      );
      held.release();
      await pulling;

      final stored = (await db.chatsDao.getChat('chat-kite'))!;
      check(stored.archived).isTrue();
      check(stored.pinned).isTrue();
      // The rest of the copy is stored.
      check(stored.serverUpdatedAt).equals(200);
    });
  }

  test('a chat deleted here while a sync cycle reads it does not hold the '
      'other chats back', () async {
    seed();
    final held = client.holdChat();

    final pulling = pull.run();
    await held.taken;
    await deleteHere();
    held.release();
    final result = await pulling;

    check(await db.chatsDao.getChat('chat-kite')).isNull();
    check(result.watermarkAdvanced).isTrue();
  });

  test('a chat this device created, read before it was deleted here, does '
      "not take its waiting copy's place", () async {
    // The create reached the server, and the app ended before it stored the
    // chat's new id: the copy still waits to be sent.
    seed();
    const waiting = 'local:kite';
    final copy = server.getChatById('chat-kite')!;
    final rows = ChatBlobMapper.blobToRows(
      chatId: waiting,
      blob: copy['chat'] as Map<String, dynamic>,
      title: 'Kite festival',
      createdAt: 100,
      updatedAt: 100,
    );
    await db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: createChatContentHash(rows),
    );
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    final held = client.holdChat();

    final pulling = pull.run();
    await held.taken;
    await deleteHere();
    held.release();
    await pulling;

    check(await db.chatsDao.getChat('chat-kite')).isNull();
    check(await db.chatsDao.getChat(waiting)).isNotNull();
    check(await db.outboxDao.pendingForChat(waiting)).isNotEmpty();
  });

  test('an archived list read before a chat on it was deleted here does not '
      'bring it back', () async {
    seed(archived: true);
    await pull.run();
    seed(archived: true, updatedAt: 200);
    final held = client.holdArchivedList();

    final pulling = pull.run();
    await held.taken;
    await deleteHere();
    held.release();
    final result = await pulling;

    check(await db.chatsDao.getChat('chat-kite')).isNull();
    // Listed again next time, in case the chat is still there.
    check(result.watermarkAdvanced).isFalse();
  });
}

typedef _Hold = ({Future<void> taken, void Function() release});

/// Holds a read between the server's answer and the pull, and answers for a
/// chat the server does not have as Open WebUI does: 401, not 404
/// (`get_chat_by_id` in `routers/chats.py`), which `ApiService` throws.
final class _HeldClient extends FakeSyncApiClient {
  _HeldClient(super.server);

  (Completer<void>, Completer<void>)? _chat;
  (Completer<void>, Completer<void>)? _archivedList;

  static ((Completer<void>, Completer<void>), _Hold) _hold() {
    final taken = Completer<void>();
    final released = Completer<void>();
    return (
      (taken, released),
      (taken: taken.future, release: released.complete),
    );
  }

  _Hold holdChat() {
    final (gate, hold) = _hold();
    _chat = gate;
    return hold;
  }

  _Hold holdArchivedList() {
    final (gate, hold) = _hold();
    _archivedList = gate;
    return hold;
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    final answer = await super.getChatRaw(id);
    if (answer == null) {
      final request = RequestOptions(path: '/api/v1/chats/$id');
      throw DioException.badResponse(
        statusCode: 401,
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 401),
      );
    }
    final gate = _chat;
    _chat = null;
    gate?.$1.complete();
    await gate?.$2.future;
    return answer;
  }

  @override
  Future<List<Map<String, dynamic>>> getArchivedChatListPage(int page) async {
    final answer = await super.getArchivedChatListPage(page);
    final gate = _archivedList;
    _archivedList = null;
    gate?.$1.complete();
    await gate?.$2.future;
    return answer;
  }
}
