import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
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

  void seed({bool archived = false, int updatedAt = 100}) => server.seedChat(
    id: 'chat-kite',
    blob: {
      'title': 'Kite festival',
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

  for (final (how, fetch) in <(String, Future<void> Function())>[
    ('a pull of the chat', () => pull.pullChat('chat-kite')),
    ('a sync cycle', () => pull.run()),
  ]) {
    test('$how that read a chat before it was deleted here does not bring '
        'it back', () async {
      seed();
      await pull.run();
      final held = client.holdChat();

      final pulling = fetch();
      await held.taken;
      await deleteHere();
      held.release();
      await pulling;

      check(await db.chatsDao.getChat('chat-kite')).isNull();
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

/// Holds a read between the server's answer and the pull.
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
