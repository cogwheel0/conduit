import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/models/unlisted_chat.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show isReadOnlySharedConversation;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'package:conduit_core/testing.dart';

/// A chat Open WebUI's server keeps for itself (`meta.internal`), such as a
/// sub-agent's own: its lists never hold it, and Conduit opens it from the
/// delegating chat's report read-only, without ever storing it. Every chat
/// is invented.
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

  test('is read, unlisted and read-only, and nothing of it is stored', () async {
    server.seedChat(
      id: 'chat-sub-1',
      blob: {
        'title': 'Tide pool facts',
        'models': ['tide-model'],
        'history': {
          'currentId': 'sub-a1',
          'messages': {
            'sub-q1': {
              'id': 'sub-q1',
              'parentId': null,
              'childrenIds': ['sub-a1'],
              'role': 'user',
              'content': 'List three facts about tide pools',
              'timestamp': 1001,
            },
            'sub-a1': {
              'id': 'sub-a1',
              'parentId': 'sub-q1',
              'childrenIds': <String>[],
              'role': 'assistant',
              'content': 'Anemones close when the water leaves.',
              'model': 'tide-model',
              'timestamp': 1002,
            },
          },
        },
      },
      createdAt: 100,
      updatedAt: 150,
      meta: {
        'internal': true,
        'type': 'subagent',
        'parent_chat_id': 'chat-lead',
        'delegation_id': 'deleg_1',
      },
    );

    final chat = await pull.pullChat('chat-sub-1', storeIf: (_) => true);

    check(chat!.title).equals('Tide pool facts');
    check(chat.messages.map((m) => m.content)).deepEquals([
      'List three facts about tide pools',
      'Anemones close when the water leaves.',
    ]);
    check(isUnlistedChat(chat)).isTrue();
    check(unlistedChatParentId(chat)).equals('chat-lead');
    // Its owner is the person; it is read-only all the same.
    check(chat.userId).equals(FakeOpenWebUiServer.userId);
    check(isReadOnlySharedConversation(chat, FakeOpenWebUiServer.userId))
        .isTrue();
    // Not stored: the chat list, search, unread counts and the next launch
    // all read the database, and the sync queue gains nothing.
    check(await db.select(db.chats).get()).isEmpty();
    check(await db.select(db.messages).get()).isEmpty();
    check(await db.select(db.outboxOps).get()).isEmpty();
  });
}
