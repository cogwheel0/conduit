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
  late PullSync pull;

  setUp(() {
    server = FakeOpenWebUiServer();
    db = AppDatabase(NativeDatabase.memory());
    pull = PullSync(
      client: FakeSyncApiClient(server),
      db: db,
      locks: ConversationLocks(),
    );
  });

  tearDown(() => db.close());

  // What an answer lands from: only what a read stored.
  for (final (name, synced, serverAt, answer, taken) in [
    ('stored', true, 30, 'Grey.', true),
    ('older than what is stored', true, 10, 'Grey.', false),
    ('older, of a chat never read in full', false, 10, 'Grey.', false),
    ('without the message', true, 30, null, false),
  ]) {
    test('a copy $name ${taken ? 'gave' : 'did not give'} the message its '
        'words', () async {
      server.seedChat(
        id: 'chat-heron',
        blob: {
          'title': 'Herons',
          'history': {
            'currentId': answer == null ? 'q1' : 'a1',
            'messages': {
              'q1': {'id': 'q1', 'role': 'user', 'content': 'Herons?'},
              if (answer != null)
                'a1': {
                  'id': 'a1',
                  'parentId': 'q1',
                  'role': 'assistant',
                  'content': answer,
                },
            },
          },
        },
        createdAt: 1,
        updatedAt: serverAt,
      );
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'chat-heron',
              title: 'Herons',
              createdAt: 1,
              updatedAt: 20,
              serverUpdatedAt: const Value(20),
              bodySynced: Value(synced),
              dirty: Value(!synced),
            ),
          );

      final chat = await pull.pullChat('chat-heron');
      check(tookMessage(chat!, 'a1')).equals(taken);
    });
  }
}
