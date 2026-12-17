// Open WebUI unpins a chat it moves into a folder up to 0.14.0 and keeps the
// pin from 0.14.1, so a pin pushed with a move is reconciled against the pin
// the server holds after it.
import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/chat_update_edits.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

void main() {
  late FakeOpenWebUiServer server;
  late AppDatabase db;
  late IdRemapper remapper;
  late PushSync push;
  late PullSync pull;

  setUp(() {
    server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
    final client = FakeSyncApiClient(server);
    final locks = ConversationLocks();
    db = AppDatabase(NativeDatabase.memory());
    remapper = IdRemapper(db);
    push = PushSync(
      client: client,
      db: db,
      chatLocks: locks,
      folderLocks: FolderLocks(),
      clock: _Clock(),
      remapper: remapper,
    );
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
  });

  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  final movePinEdit = ChatUpdateEdits.decode(
    '{"v":2,"folderEdit":true,"pinEdit":true}',
  );

  for (final moveUnpins in [true, false]) {
    for (final pinned in [true, false]) {
      final move = moveUnpins ? 'the move unpins' : 'the move keeps the pin';
      test('a chat moved into a folder ends ${pinned ? '' : 'un'}pinned, as '
          'here ($move)', () async {
        server
          ..moveUnpins = moveUnpins
          ..seedFolder('folder-1')
          ..seedChat(
            id: 'chat-1',
            blob: {
              'title': 'Seed potatoes',
              'history': {'messages': {}, 'currentId': null},
            },
            createdAt: 1,
            updatedAt: 2,
            pinned: true,
          );
        await pull.run();
        await db.chatsDao.updateEnvelopeWithOutbox(
          'chat-1',
          folderId: const Value('folder-1'),
          pinned: Value(pinned),
          enqueue: false,
        );

        await push.pushUpdateChat('chat-1', edits: movePinEdit);

        final stored = server.getChatById('chat-1')!;
        check(stored['folder_id']).equals('folder-1');
        check(stored['pinned']).equals(pinned);
        check((await db.chatsDao.getChat('chat-1'))!.dirty).isFalse();
      });
    }
  }
}
