import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_folder_moves.dart';
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/chat_adapter.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/pin_archive_sync.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/push_sync.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

enum _Step { move, archive, bringBack }

/// The folder and the archive a chat ends with.
typedef _Place = (String? folder, bool archived);

/// Moving a chat into a folder and archiving it undo each other on the server.
/// Done one after the other before the server is told, they are one update, and
/// it ends as if each had been made there, but for what it refused.
void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late IdRemapper remapper;
  late ConversationLocks locks;
  late PullSync pull;
  late OutboxDrainer drainer;
  late List<ChatRefusal> told;

  setUp(() {
    server = FakeOpenWebUiServer()
      ..seedFolder('reeds')
      ..seedFolder('marsh');
    client = _Client(server);
    db = AppDatabase(NativeDatabase.memory());
    remapper = IdRemapper(db);
    locks = ConversationLocks();
    told = [];
    pull = PullSync(client: client, db: db, locks: locks, remapper: remapper);
    drainer = OutboxDrainer(
      db: db,
      clock: _Clock(),
      backoff: Backoff(jitter: () => 0.5),
      isOnline: () => true,
      completion: _NoAnswers(),
      adapters: [
        ChatAdapter(
          pull: pull,
          push: PushSync(
            client: client,
            db: db,
            chatLocks: locks,
            folderLocks: FolderLocks(),
            clock: _Clock(),
            remapper: remapper,
          ),
          refused: RefusedChatChanges(
            db: db,
            locks: locks,
            pull: pull,
            session: () => client,
            tell: (refusal, _, _) => told.add(refusal),
          ),
        ),
      ],
    );
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  Map<String, dynamic> history(int messages) => {
    'history': {
      'currentId': 'm$messages',
      'messages': {
        for (var i = 1; i <= messages; i++)
          'm$i': {
            'id': 'm$i',
            'parentId': i == 1 ? null : 'm${i - 1}',
            'childrenIds': [if (i < messages) 'm${i + 1}'],
            'role': 'user',
            'content': 'Seen at $i',
            'timestamp': i,
          },
      },
    },
  };

  Future<void> store({required bool archived}) async {
    server.seedChat(
      id: 'heron',
      blob: {'title': 'Herons', ...history(1)},
      createdAt: 1,
      updatedAt: 2,
      folderId: archived ? null : 'reeds',
      archived: archived,
    );
    await pull.pullChat('heron');
  }

  Future<void> take(_Step step) => step == _Step.move
      ? db.chatsDao.moveWithOutbox('heron', 'marsh')
      : db.chatsDao.updateEnvelopeWithOutbox(
          'heron',
          archived: Value(step == _Step.archive),
          enqueue: true,
        );

  Future<_Place> here() async {
    final chat = (await db.chatsDao.getChat('heron'))!;
    return (chat.folderId, chat.archived);
  }

  _Place there() {
    final chat = server.getChatById('heron')!;
    return (chat['folder_id'] as String?, chat['archived'] as bool);
  }

  const move = _Step.move, archive = _Step.archive, back = _Step.bringBack;
  for (final (wasArchived, steps, ends, moveRefused, archiveRefused)
      in <(bool, List<_Step>, _Place, _Place, _Place)>[
        (false, [move], ('marsh', false), ('reeds', false), ('marsh', false)),
        (true, [move], ('marsh', false), (null, true), ('marsh', false)),
        (false, [archive], (null, true), (null, true), ('reeds', false)),
        (true, [back], (null, false), (null, false), (null, true)),
        (false, [move, archive], (null, true), (null, true), ('marsh', false)),
        (true, [move, archive], (null, true), (null, true), ('marsh', false)),
        // The move is the later choice: refused, it doesn't archive the chat.
        (
          false,
          [archive, move],
          ('marsh', false),
          ('reeds', false),
          ('marsh', false),
        ),
        (true, [back, move], ('marsh', false), (null, false), ('marsh', false)),
        (
          false,
          [archive, back],
          ('reeds', false),
          ('reeds', false),
          ('reeds', false),
        ),
        (true, [back, archive], (null, true), (null, true), (null, true)),
        (
          false,
          [archive, move, archive],
          (null, true),
          (null, true),
          ('marsh', false),
        ),
        (
          true,
          [move, archive, back],
          ('marsh', false),
          (null, false),
          ('marsh', false),
        ),
      ]) {
    final what = [for (final step in steps) step.name].join(', then ');
    final from = wasArchived ? 'an archived chat' : 'a chat in a folder';
    for (final (refused, end, refuse) in [
      ('', ends, () {}),
      (', the move refused', moveRefused, () => client.refusesMoves = true),
      (', the folder gone', moveRefused, () => client.folderGone = true),
      (
        ', the archive refused',
        archiveRefused,
        () => client.refusesArchives = true,
      ),
    ]) {
      test('$from: $what$refused', () async {
        await store(archived: wasArchived);
        refuse();
        for (final step in steps) {
          await take(step);
        }
        final shown = await here();
        // A pull meanwhile, of what another device wrote, puts nothing back.
        server
          ..tick(200)
          ..updateChat('heron', history(2));
        await pull.pullChat('heron');
        check(await db.messagesDao.getForChat('heron')).length.equals(2);
        final lists = client.archivedListPageRequests;
        await syncServerPinsAndArchives(
          client: client,
          db: db,
          locks: locks,
          accountId: FakeOpenWebUiServer.userId,
          generation: locks.generation,
        );
        check(await here()).equals(shown);
        check(client.archivedListPageRequests).equals(lists);

        await drainer.drain();

        check(there()).equals(end);
        check(await here()).equals(end);
        check(await db.select(db.outboxOps).get()).isEmpty();
        if (refused.isEmpty) check(told).isEmpty();
      });
    }
  }
}

class _Client extends FakeSyncApiClient {
  _Client(super.server);

  bool refusesMoves = false;
  bool folderGone = false;
  bool refusesArchives = false;

  static const _refusal = SyncTerminalException(
    statusCode: 400,
    message: 'refused',
  );

  @override
  Future<Map<String, dynamic>?> moveChatToFolder(String id, String? folderId) {
    if (refusesMoves) throw _refusal;
    if (folderGone) return Future.value();
    return super.moveChatToFolder(id, folderId);
  }

  @override
  Future<Map<String, dynamic>?> toggleArchive(String id) =>
      refusesArchives ? throw _refusal : super.toggleArchive(id);
}

class _Clock implements SyncClock {
  @override
  int nowEpochSeconds() => 7000;
}

class _NoAnswers implements RequestCompletionRunner {
  @override
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  }) => throw StateError('Nothing is asked here');
}
