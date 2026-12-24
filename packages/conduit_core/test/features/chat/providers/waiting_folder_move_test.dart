import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

/// A chat whose move waits to be sent, in the folders the server lists: the
/// one it leaves and the one it goes to.
void main() {
  late AppDatabase db;
  late _Api api;
  late ProviderContainer container;
  late _Reads reads;

  setUp(() async {
    reads = _Reads();
    db = AppDatabase(NativeDatabase.memory().interceptWith(reads));
    api = _Api({
      'old': ['heron', 'theirs-old'],
      'new': ['theirs-new'],
    });
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        apiServiceProvider.overrideWithValue(api),
        foldersProvider.overrideWith(_Folders.new),
        reviewerModeProvider.overrideWithValue(false),
        isAuthenticatedProvider2.overrideWith((ref) => true),
      ],
    );
    await container.read(foldersProvider.future);
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'heron',
            title: 'Herons',
            folderId: const Value('old'),
            createdAt: 1,
            updatedAt: 1,
          ),
        );
  });
  tearDown(() async {
    container.dispose();
    await db.close();
  });

  /// The chats folder [id] shows, once nothing is read any more.
  Future<List<String>> shown(String id) async {
    final listing = folderConversationSummariesProvider(id);
    container.listen(listing, (_, _) {});
    await pumpEventQueue();
    return [for (final chat in await container.read(listing.future)) chat.id];
  }

  Future<void> move() => db.chatsDao.updateEnvelopeWithOutbox(
    'heron',
    folderId: const Value('new'),
    enqueue: true,
  );

  /// Ends the move as its push does, with the chat in [folder] here.
  Future<void> ends({required String folder}) async {
    await db.chatsDao.updateEnvelope('heron', folderId: Value(folder));
    final [op] = await db.select(db.outboxOps).get();
    await db.outboxDao.markDone(op.seq);
  }

  test('it is in the new folder and not in the old one', () async {
    check(await shown('old')).deepEquals(['heron', 'theirs-old']);
    check(await shown('new')).deepEquals(['theirs-new']);

    await move();

    check(await shown('new')).deepEquals(['heron', 'theirs-new']);
    check(await shown('old')).deepEquals(['theirs-old']);
  });

  // As the Mac's background process reads it.
  test('it is listed for a reader that does not listen', () async {
    await move();
    final listed = await container.read(
      folderConversationSummariesProvider('new').future,
    );
    check(listed.map((chat) => chat.id)).contains('heron');
  });

  for (final taken in [true, false]) {
    test('both folders are read again once the server has '
        '${taken ? 'taken' : 'refused'} the move', () async {
      await move();
      check(await shown('new')).contains('heron');
      check(await shown('old')).not((it) => it.contains('heron'));

      if (taken) {
        api.lists['old']!.remove('heron');
        api.lists['new']!.add('heron');
      }
      await ends(folder: taken ? 'new' : 'old');

      check(await shown(taken ? 'new' : 'old')).contains('heron');
      check(await shown(taken ? 'old' : 'new'))
          .not((it) => it.contains('heron'));
    });
  }

  // Nothing tells the user that a move was given up on.
  test('a move given up on no longer counts: the chat is where the server has '
      'it', () async {
    await move();
    check(await shown('new')).contains('heron');
    check(await shown('old')).not((it) => it.contains('heron'));

    final [op] = await db.select(db.outboxOps).get();
    await db.outboxDao.markParked(op.seq, error: 'refused');

    check(await shown('old')).deepEquals(['heron', 'theirs-old']);
    check(await shown('new')).deepEquals(['theirs-new']);
  });

  test('both folders are read again when the chat goes back and the rest of '
      'its change is still to be sent', () async {
    await move();
    check(await shown('new')).contains('heron');
    check(await shown('old')).not((it) => it.contains('heron'));

    await db.chatsDao.updateEnvelope('heron', folderId: const Value('old'));
    final [op] = await db.select(db.outboxOps).get();
    await db.outboxDao.markFailedRetryable(
      op.seq,
      error: 'timed out',
      nextAttemptAt: 1,
    );

    check(await shown('old')).contains('heron');
    check(await shown('new')).not((it) => it.contains('heron'));
  });

  test('a change of the outbox is read once, however many folders were '
      'opened', () async {
    await move();
    await shown('new');
    await shown('old');
    final [op] = await db.select(db.outboxOps).get();
    reads.ofOutbox = 0;

    await db.outboxDao.markDeferred(op.seq, error: 'busy', nextAttemptAt: 1);
    await pumpEventQueue();

    check(reads.ofOutbox).equals(1);
  });

  test('a move the server takes while the new folder is read is not lost '
      'between the two', () async {
    await move();
    final answer = api.hold = Completer<void>();
    final listing = folderConversationSummariesProvider('new');
    container.listen(listing, (_, _) {});
    await pumpEventQueue();
    api.lists['old']!.remove('heron');
    api.lists['new']!.add('heron');
    await ends(folder: 'new');
    api.hold = null;
    answer.complete();

    check(await shown('new')).unorderedEquals(['heron', 'theirs-new']);
  });
}

/// Counts the reads of the outbox.
class _Reads extends QueryInterceptor {
  int ofOutbox = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('outbox_ops')) ofOutbox++;
    return super.runSelect(executor, statement, args);
  }
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [
    Folder(id: 'old', name: 'Marsh', shared: true),
    Folder(id: 'new', name: 'Lake', shared: true),
  ];
}

class _Api extends Fake implements ApiService {
  _Api(this.lists);

  /// The chats the server has in each folder.
  final Map<String, List<String>> lists;

  /// Holds back an answer made before it is let go.
  Completer<void>? hold;

  @override
  Future<List<Map<String, dynamic>>> getSharedFolderChats(
    String folderId, {
    int maxPages = 50,
  }) async {
    final answer = [
      for (final id in lists[folderId]!)
        {'id': id, 'title': id, 'updated_at': 1, 'created_at': 1},
    ];
    await hold?.future;
    return answer;
  }
}
