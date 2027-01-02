import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Open WebUI dates a chat in whole seconds. An answer can begin and end in one, with a
/// pull between: a later pull finds a copy as old as the one here, and what it says more.
void main() {
  const asked = 1766000000;
  Map<String, dynamic> chat({required bool? done, String words = ''}) => {
    'title': 'Tides',
    'history': {
      'currentId': 'a',
      'messages': {
        'q': {
          'id': 'q',
          'parentId': null,
          'childrenIds': ['a'],
          'role': 'user',
          'content': 'When is high tide?',
          'timestamp': asked,
        },
        'a': {
          'id': 'a',
          'parentId': 'q',
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': words,
          'model': 'alpha',
          if (done == null) 'isStreaming': true else 'done': done,
          'timestamp': asked,
        },
      },
    },
  };

  late FakeOpenWebUiServer server;
  late FakeSyncApiClient client;
  late AppDatabase db;
  late PullSync pull;
  var elapsed = 0;

  setUp(() {
    elapsed = 0;
    server = FakeOpenWebUiServer();
    client = FakeSyncApiClient(server);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    pull = PullSync(
      client: client,
      db: db,
      locks: ConversationLocks(),
      fetchMemo: PullFetchMemo(elapsedMs: () => elapsed),
    );
  });

  void stores(Map<String, dynamic> blob) =>
      server.seedChat(id: 'c', blob: blob, createdAt: asked, updatedAt: asked);
  Future<String> words() async =>
      (await db.messagesDao.getMessage('c', 'a'))!.content;

  for (final (whose, written) in [('elsewhere', false), ('here', null)]) {
    test(
      'an answer asked for $whose that ended in the second it began in is taken, and '
      'the chat read no more often for it',
      () async {
        stores(chat(done: written));
        await pull.run();
        check(await words()).isEmpty();

        stores(chat(done: true, words: 'At six.'));
        elapsed += kPullOverlapSeconds * 1000;
        await pull.run();
        check(await words()).equals('At six.');

        elapsed += kPullOverlapSeconds * 1000;
        await pull.run();
        check(client.chatFetchStarts).length.equals(2);
      },
    );
  }

  test('a copy read before the end takes nothing away', () async {
    stores(chat(done: true, words: 'At six.'));
    await pull.run();
    stores(chat(done: false));
    await pull.run();
    check(await words()).equals('At six.');
  });
}
