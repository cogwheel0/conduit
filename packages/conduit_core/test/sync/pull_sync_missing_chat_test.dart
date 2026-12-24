import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// A chat the server lists and then answers 404 for. Open WebUI itself answers
/// 401 for a chat it does not have; a 404 can be a proxy's, for a moment.
void main() {
  late AppDatabase db;
  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late PullSync pull;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
    pull = PullSync(
      client: client,
      db: db,
      locks: ConversationLocks(),
      fetchMemo: PullFetchMemo(),
    );
    for (final (id, updatedAt) in [('herons', 100), ('egrets', 200)]) {
      server.seedChat(
        id: id,
        blob: {'title': id},
        createdAt: 100,
        updatedAt: updatedAt,
      );
    }
    client.nullChatIds.add('herons');
  });

  Future<Set<String>> stored() async => {
    for (final row in await db.select(db.chats).get()) row.id,
  };

  Future<int> date() => db.syncMetaDao.getPullWatermark();

  test('is read again by the next sync, though a newer one was stored', () async {
    check(await pull.run()).has((r) => r.success, 'success').isTrue();
    check(await stored()).deepEquals({'egrets'});

    client.nullChatIds.clear();
    await pull.run();
    check(await stored()).deepEquals({'herons', 'egrets'});
    check(await date()).equals(200);
  });

  for (final (name, change) in <(String, void Function(FakeOpenWebUiServer))>[
    ('stays missing', (_) {}),
    ('is off the list then', (server) => server.deleteChat('herons')),
  ]) {
    test('holds the date of the sync once when it $name', () async {
      await pull.run();
      check(await date()).isLessThan(100);
      change(server);

      await pull.run();
      check(await date()).equals(200);
      check(await stored()).deepEquals({'egrets'});
    });
  }

  test('that was read in between holds the date again when it is missing '
      'anew', () async {
    await pull.run();
    client.nullChatIds.clear();
    await pull.run();
    check(await date()).equals(200);

    // Something new without a new date, such as a share link, and a newer chat.
    await db.syncMetaDao.setPullWatermark(50);
    client.nullChatIds.add('herons');
    await pull.run();
    check(await date()).equals(50);
  });

  test('and whose text from another device is awaited still gets it when the '
      'chat is there again, and is given up when it is not', () async {
    client.nullChatIds.clear();
    await pull.run();
    // A push from here met a message of another device's, which a pull is to
    // bring; the date of the sync is past it.
    server.seedChat(
      id: 'herons',
      blob: {
        'title': 'herons',
        'history': {
          'currentId': 'm1',
          'messages': {
            'm1': {
              'id': 'm1',
              'role': 'user',
              'parentId': null,
              'childrenIds': <String>[],
              'content': 'Two by the weir',
            },
          },
        },
      },
      createdAt: 100,
      updatedAt: 250,
    );
    await (db.update(db.chats)..where((c) => c.id.equals('herons'))).write(
      const ChatsCompanion(
        serverUpdatedAt: Value(250),
        heldUnread: Value(true),
        heldTextAt: Value(250),
      ),
    );
    await db.syncMetaDao.setPullWatermark(1000);
    Future<List<String>> texts() async => [
      for (final message in await db.messagesDao.getForChat('herons'))
        message.content,
    ];

    client.nullChatIds.add('herons');
    await pull.run();
    check(await texts()).isEmpty();
    client.nullChatIds.clear();
    await pull.run();
    check(await texts()).deepEquals(['Two by the weir']);

    // Gone for good, it is asked for twice.
    await db.chatsDao.holdUnreadUntilPulled('herons', 300);
    client.nullChatIds.add('herons');
    final asked = client.chatFetchStarts.length;
    for (var i = 0; i < 4; i++) {
      await pull.run();
    }
    check(client.chatFetchStarts.length - asked).equals(2);
    check(await date()).equals(1000);
  });

  test('and that is only asked for because its text is awaited does not hold '
      'the date', () async {
    client.nullChatIds.clear();
    await pull.run();
    await (db.update(db.chats)..where((c) => c.id.equals('herons'))).write(
      const ChatsCompanion(heldUnread: Value(true), heldTextAt: Value(1)),
    );
    client.nullChatIds.add('herons');
    server
      ..deleteChat('herons')
      ..seedChat(
        id: 'storks',
        blob: {'title': 'storks'},
        createdAt: 100,
        updatedAt: 300,
      );

    client.chatFetchStarts.clear();
    await pull.run();
    check(client.chatFetchStarts).contains('herons');
    check(await date()).equals(300);
  });
}
