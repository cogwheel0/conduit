import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/chat_merger.dart';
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

  void seed({required int updatedAt}) => server.seedChat(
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
    updatedAt: updatedAt,
  );

  // As sharing and deleting a link do, once the server has answered.
  Future<void> changeHere(String? link) => locks.runExclusive('chat-kite', () {
    client.link = link;
    return db.chatsDao.updateEnvelope('chat-kite', shareId: Value(link));
  });
  Future<String?> stored() async =>
      (await db.chatsDao.getChat('chat-kite'))!.shareId;

  /// Stores a copy read at [readAt], dated [at], with [link] in it.
  Future<ChatMergeWriteResult> store(
    String? link, {
    int? readAt,
    int at = 200,
  }) => locks.runExclusive(
    'chat-kite',
    () => db.chatsDao.mergeServerChat(
      server: ChatRows(
        chat: ChatRowData(
          id: 'chat-kite',
          title: 'Kite festival',
          createdAt: 100,
          updatedAt: at,
        ),
        blobHadTitle: true,
        blobHadHistory: false,
      ),
      readAt: readAt,
      shareId: link,
    ),
  );

  final pulls = <String, Future<void> Function()>{
    'a pull of the chat': () => pull.pullChat('chat-kite'),
    'a sync cycle': () => pull.run(),
  };
  for (final (label, before, after) in [
    ('made', null, 'share-kite'),
    ('deleted', 'share-kite', null),
  ]) {
    for (final MapEntry(key: how, value: fetch) in pulls.entries) {
      for (final known in [true, false]) {
        test('a link $label here while $how reads the chat, '
            '${known ? 'stored' : 'not stored'} before, stays', () async {
          client.link = before;
          seed(updatedAt: 100);
          if (known) {
            await pull.pullChat('chat-kite');
            check(await stored()).equals(before);
            seed(updatedAt: 200);
          }
          final held = client.hold();

          final pulling = fetch();
          await held.taken;
          await changeHere(after);
          held.release();
          await pulling;

          check(await stored()).equals(after);
          check((await db.chatsDao.getChat('chat-kite'))!.serverUpdatedAt)
              .equals(known ? 200 : 100);
        });
      }
    }

    test('a link $label elsewhere since one was changed here is taken by the '
        'next pull', () async {
      client.link = after;
      seed(updatedAt: 100);
      await pull.pullChat('chat-kite');
      await changeHere(before);

      client.link = after;
      await pull.pullChat('chat-kite');

      check(await stored()).equals(after);
    });
  }
  for (final (label, written, elsewhere) in [
    ('made here and deleted elsewhere', 'share-kite', null),
    ('deleted here and made elsewhere', null, 'share-elsewhere'),
  ]) {
    test('a link $label since stays as the newer of two overlapping pulls '
        'read it', () async {
      seed(updatedAt: 100);
      await pull.pullChat('chat-kite');
      client.link = 'share-first';
      final older = client.hold();
      final olderPull = pull.pullChat('chat-kite');
      await older.taken;
      await changeHere(written);

      client.link = elsewhere;
      await pull.pullChat('chat-kite');
      check(await stored()).equals(elsewhere);
      older.release();
      await olderPull;

      check(await stored()).equals(elsewhere);
    });
  }

  test('a stale copy the merge refuses does not make its link the latest '
      'known', () async {
    seed(updatedAt: 100);
    await pull.pullChat('chat-kite');
    await changeHere('share-kite');
    seed(updatedAt: 200);
    client.link = 'share-elsewhere';
    await pull.pullChat('chat-kite');
    final held = client.hold();
    final pulling = pull.pullChat('chat-kite');
    await held.taken;

    final refused = await store(
      'share-kite',
      readAt: db.chatsDao.beginServerRead(),
      at: 100,
    );
    check(refused.staleRead).isTrue();
    held.release();
    await pulling;

    check(await stored()).equals('share-elsewhere');
  });

  test('a chat whose link was never changed here takes the last copy '
      'stored', () async {
    seed(updatedAt: 100);
    await pull.pullChat('chat-kite');
    client.link = 'share-first';
    final older = client.hold();
    final olderPull = pull.pullChat('chat-kite');
    await older.taken;
    client.link = 'share-second';
    await pull.pullChat('chat-kite');
    older.release();
    await olderPull;

    check(await stored()).equals('share-first');
  });

  group('a copy stored without saying when it was read', () {
    test('does not replace a link changed here', () async {
      seed(updatedAt: 100);
      await pull.pullChat('chat-kite');
      await changeHere('share-kite');

      await store(null);

      check(await stored()).equals('share-kite');
    });

    test('is taken once every link of the account was deleted', () async {
      seed(updatedAt: 100);
      await pull.pullChat('chat-kite');
      await changeHere('share-kite');
      await db.chatsDao.clearServerWideShareLinks('account-kite');

      await store(null);

      check(await stored()).isNull();
    });
  });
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
