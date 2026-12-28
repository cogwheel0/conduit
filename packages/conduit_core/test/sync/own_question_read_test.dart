import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// A chat whose newest words are a question written on this device has
/// nothing to read here, whenever it reaches the server.
void main() {
  const localId = 'local:kites';
  const askedAt = 7000;

  late int serverNow;
  late FakeOpenWebUiServer server;
  late AppDatabase db;
  late PushSync push;
  late PullSync pull;

  setUp(() {
    serverNow = askedAt;
    server = FakeOpenWebUiServer(nowEpochSeconds: () => serverNow);
    db = AppDatabase(NativeDatabase.memory());
    final client = FakeSyncApiClient(server);
    final locks = ConversationLocks();
    final remapper = IdRemapper(db);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: _Clock(),
      remapper: remapper,
    );
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    addTearDown(db.close);
    addTearDown(remapper.dispose);
  });

  Map<String, dynamic> message(
    String id, {
    String? parent,
    List<String> children = const [],
    required String role,
    required String content,
  }) => {
    'id': id,
    'parentId': parent,
    'childrenIds': children,
    'role': role,
    'content': content,
    'timestamp': askedAt,
  };

  /// A first message stored here, its [answer] with it when there is one.
  Future<void> ask({String? answer}) async {
    final rows = ChatBlobMapper.blobToRows(
      chatId: localId,
      title: 'Kites',
      createdAt: askedAt,
      updatedAt: askedAt,
      blob: {
        'title': 'Kites',
        'history': {
          'currentId': answer == null ? 'q1' : 'a1',
          'messages': {
            'q1': message(
              'q1',
              children: [if (answer != null) 'a1'],
              role: 'user',
              content: 'Which wind do kites like?',
            ),
            if (answer != null)
              'a1': message(
                'a1',
                parent: 'q1',
                role: 'assistant',
                content: answer,
              ),
          },
        },
      },
    );
    await db.chatsDao.insertLocalChatWithCreateOp(
      chat: rows.chat,
      messages: rows.messages,
      blobRows: rows,
      contentHash: createChatContentHash(rows),
    );
  }

  Future<bool> unread(String id) async {
    final row = (await db.chatsDao.getChat(id))!;
    DateTime at(int seconds) =>
        DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    return isConversationUnread(
      Conversation(
        id: id,
        title: row.title,
        createdAt: at(row.createdAt),
        updatedAt: at(row.updatedAt),
        lastReadAt: row.lastReadAt == null ? null : at(row.lastReadAt!),
      ),
    );
  }

  for (final left in [true, false]) {
    test('a question that reaches the server late stays read, the chat '
        '${left ? 'left' : 'never left'} before', () async {
      await ask();
      if (left) await db.chatsDao.setLastReadAt(localId, askedAt + 5);
      check(await unread(localId)).isFalse();

      serverNow = askedAt + 300;
      final id = (await push.pushCreateChat(localId))!;
      check(because: 'created', await unread(id)).isFalse();

      // A save of this device's own dates the server's copy once more.
      await db.chatsDao.updateEnvelopeWithOutbox(
        id,
        title: const Value('Kites and wind'),
        enqueue: true,
      );
      serverNow = askedAt + 600;
      await push.pushUpdateChat(id);
      await pull.pullChat(id);
      check(because: 'saved', await unread(id)).isFalse();

      // An answer from elsewhere is news.
      serverNow = askedAt + 900;
      final blob = server.getChatById(id)!['chat'] as Map<String, dynamic>;
      final history = blob['history'] as Map;
      final messages = history['messages'] as Map;
      (messages['q1'] as Map)['childrenIds'] = ['a1'];
      messages['a1'] = message(
        'a1',
        parent: 'q1',
        role: 'assistant',
        content: 'A steady one.',
      );
      history['currentId'] = 'a1';
      server.updateChat(id, blob);
      await pull.pullChat(id);
      check(because: 'answered', await unread(id)).isTrue();
    });
  }

  test(
    'one marked unread here stays unread once it reaches the server',
    () async {
      await ask();
      final before = await db.chatsDao.markUnread(localId);
      await db.chatsDao.finishUnread(localId, previous: before, refused: false);
      serverNow = askedAt + 300;
      final id = (await push.pushCreateChat(localId))!;
      check(await unread(id)).isTrue();
    },
  );

  test('a chat stored with an answer never shown here is unread', () async {
    await ask(answer: 'A steady one.');
    serverNow = askedAt + 300;
    final id = (await push.pushCreateChat(localId))!;
    check(await unread(id)).isTrue();
  });

  test('a question added to a read chat keeps it read; an answer added to it '
      'does not', () async {
    server.seedChat(
      id: 'srv-kites',
      blob: {
        'title': 'Kites',
        'history': {
          'currentId': 'q0',
          'messages': {
            'q0': message('q0', role: 'user', content: 'Red or blue?'),
          },
        },
      },
      createdAt: 100,
      updatedAt: 6000,
    );
    await pull.pullChat('srv-kites');
    await db.chatsDao.setLastReadAt('srv-kites', 6000);

    Future<void> add(String id, String parent, String role, int at) =>
        db.chatsDao.appendMessagesWithUpdateOp(
          chatId: 'srv-kites',
          messages: [
            MessageRowData(
              id: id,
              chatId: 'srv-kites',
              parentId: parent,
              role: role,
              content: 'Words of $id',
              createdAt: at,
              orderIndex: 0,
              payload: message(
                id,
                parent: parent,
                role: role,
                content: 'Words of $id',
              ),
            ),
          ],
          currentMessageId: id,
          updatedAt: at,
          enqueueCompletion: false,
        );

    await add('q1', 'q0', 'user', askedAt);
    check(await unread('srv-kites')).isFalse();
    await add('a1', 'q1', 'assistant', askedAt + 60);
    check(await unread('srv-kites')).isTrue();
  });
}

final class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 0;
}
