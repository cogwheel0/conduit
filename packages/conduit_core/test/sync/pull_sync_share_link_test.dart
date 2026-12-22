import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  late FakeOpenWebUiServer server;
  late AppDatabase db;
  late ConversationLocks locks;
  late _LinkClient client;
  late PullSync pull;

  setUp(() {
    server = FakeOpenWebUiServer();
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    locks = ConversationLocks();
    client = _LinkClient(server);
    pull = PullSync(client: client, db: db, locks: locks);
  });

  void seed() => server.seedChat(
    id: 'chat-kite',
    blob: {
      'title': 'Kite festival',
      'models': ['kite-model'],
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
    createdAt: 100,
    updatedAt: 100,
  );

  // As sharing and deleting a link do, once the server has answered.
  Future<void> changeHere(String? link) => locks.runExclusive('chat-kite', () {
    client.link = link;
    return db.chatsDao.updateEnvelope('chat-kite', shareId: Value(link));
  });
  Future<String?> stored() async =>
      (await db.chatsDao.getChat('chat-kite'))!.shareId;

  // What the merge does with the time is chats_dao_share_link_test's.
  for (final (how, fetch) in <(String, Future<void> Function())>[
    ('a pull of the chat', () => pull.pullChat('chat-kite')),
    ('a sync cycle', () => pull.run()),
  ]) {
    test('$how says when it read the chat: a link made here since '
        'stays', () async {
      seed();
      final held = client.hold();

      final pulling = fetch();
      await held.taken;
      await changeHere('share-kite');
      held.release();
      await pulling;

      check(await stored()).equals('share-kite');
    });
  }
}

/// Serves each chat with [link] as its share link.
final class _LinkClient extends FakeSyncApiClient {
  _LinkClient(super.server);

  String? link;
  Completer<void>? _taken;
  Completer<void>? _released;

  /// Holds the next chat between the server's answer and the pull.
  ({Future<void> taken, void Function() release}) hold() {
    final taken = _taken = Completer<void>();
    final released = _released = Completer<void>();
    return (taken: taken.future, release: released.complete);
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    final chat = await super.getChatRaw(id);
    final answer = chat == null ? null : {...chat, 'share_id': link};
    final released = _released;
    _released = null;
    _taken?.complete();
    _taken = null;
    await released?.future;
    return answer;
  }
}
