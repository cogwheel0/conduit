import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart' show noteLocksProvider;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _NoNotes extends ApiService {
  _NoNotes(this.answers, {this.body})
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://chat.example.test',
        ),
        workerManager: WorkerManager(),
      );

  /// The status of each answer, null for a connection that dropped; the last
  /// one stands for all after it.
  final List<int?> answers;
  final Object? body;
  int asked = 0;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    final status = answers[asked < answers.length ? asked : answers.length - 1];
    asked++;
    final request = RequestOptions(path: '/api/v1/notes/$id');
    throw DioException(
      requestOptions: request,
      type: status == null
          ? DioExceptionType.unknown
          : DioExceptionType.badResponse,
      response: status == null
          ? null
          : Response<Object?>(
              requestOptions: request,
              statusCode: status,
              data: body,
            ),
    );
  }
}

/// Has the note, and gives it once [go] is done.
class _HeldNote extends _NoNotes {
  _HeldNote() : super(const []);

  final read = Completer<void>();
  final go = Completer<void>();

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    read.complete();
    await go.future;
    return {
      'id': id,
      'user_id': 'ada',
      'title': 'Tide times',
      'data': {
        'content': {'md': 'High at six.'},
      },
      'created_at': 1718000000000000000,
      'updated_at': 1718000000000000000,
    };
  }
}

class _Engine extends SyncEngine {
  final lookedForGone = <String?>[];

  @override
  Future<void> letGoneNotesGo({String? found}) async =>
      lookedForGone.add(found);

  @override
  Future<void> sendRestingNotes() async {}
}

void main() {
  test('a listed note that Open WebUI says is gone is looked for in the '
      'list, and on no other answer', () async {
    for (final (status, body, looked) in [
      (404, const {'detail': 'Not found'}, true),
      (404, '404 page not found', false),
      (500, const {'detail': 'Failed'}, false),
    ]) {
      final db = AppDatabase(NativeDatabase.memory());
      final engine = _Engine();
      final api = _NoNotes([status], body: body);
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          apiServiceProvider.overrideWithValue(api),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'ada',
              username: 'ada',
              email: 'ada@example.test',
              role: 'user',
            ),
          ),
          isOnlineProvider.overrideWithValue(true),
          syncEngineProvider.overrideWith(() => engine),
        ],
      );
      await db
          .into(db.notes)
          .insert(
            NotesCompanion.insert(
              id: 'gone-note',
              title: 'Tide times',
              createdAt: 1,
              updatedAt: 1,
              rawExtra: const Value('{"user_id":"ada"}'),
            ),
          );
      await container
          .read(noteByIdProvider('gone-note').future)
          .then((_) {}, onError: (_) {});
      check(
        because: '$status $body',
        engine.lookedForGone,
      ).deepEquals([if (looked) 'gone-note']);
      container.dispose();
      api.dispose();
      await db.close();
    }
  });

  test('a note deleted here while it is opened is not shown once '
      'more', () async {
    const ada = User(
      id: 'ada',
      username: 'ada',
      email: 'ada@example.test',
      role: 'user',
    );
    for (final (user, sent) in [(ada, false), (ada, true), (null, true)]) {
      final db = AppDatabase(NativeDatabase.memory());
      final api = _HeldNote();
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          apiServiceProvider.overrideWithValue(api),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWithValue(user),
          isOnlineProvider.overrideWithValue(true),
          syncEngineProvider.overrideWith(_Engine.new),
        ],
      );
      await db
          .into(db.notes)
          .insert(
            NotesCompanion.insert(
              id: 'tides',
              title: 'Tide times',
              createdAt: 1,
              updatedAt: 1,
              rawExtra: const Value('{"user_id":"ada"}'),
            ),
          );
      final opened = container.read(noteByIdProvider('tides').future);
      await api.read.future;
      await db.notesDao.tombstoneWithOutbox('tides');
      if (sent) {
        db.notesDao.noteDeletedHere('tides');
        await db.notesDao.purgeReconciledNote('tides');
      }
      api.go.complete();
      check(because: '${user?.id}, sent: $sent', await opened).isNull();
      container.dispose();
      api.dispose();
      await db.close();
    }
  });

  test('what the server says of a note is stored once a send of the note is '
      'over', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final api = _HeldNote();
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'ada',
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        isOnlineProvider.overrideWithValue(true),
        syncEngineProvider.overrideWith(_Engine.new),
      ],
    );
    addTearDown(container.dispose);
    await db
        .into(db.notes)
        .insert(
          NotesCompanion.insert(
            id: 'tides',
            title: 'As it was',
            createdAt: 1,
            updatedAt: 1,
            serverUpdatedAt: const Value(1),
            rawExtra: const Value('{"user_id":"ada"}'),
          ),
        );
    final opened = container.read(noteByIdProvider('tides').future);
    await api.read.future;
    final sent = Completer<void>();
    final sending = container
        .read(noteLocksProvider)
        .runExclusive('tides', () => sent.future);
    api.go.complete();
    await pumpEventQueue();
    check((await db.notesDao.getNote('tides'))!.title).equals('As it was');

    sent.complete();
    await sending;
    check((await opened)?.title).equals('Tide times');
    check((await db.notesDao.getNote('tides'))!.title).equals('Tide times');
  });

  test('a note made here is the stored one, and no server is asked for its '
      'id', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final api = _NoNotes([404], body: const {'detail': 'Not found'});
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'ada',
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        isOnlineProvider.overrideWithValue(true),
        syncEngineProvider.overrideWith(_Engine.new),
      ],
    );
    addTearDown(container.dispose);
    await db
        .into(db.notes)
        .insert(
          NotesCompanion.insert(
            id: 'local:pier',
            title: 'Pier plan',
            createdAt: 1,
            updatedAt: 1,
            rawExtra: const Value('{"user_id":"ada"}'),
          ),
        );
    final note = await container.read(noteByIdProvider('local:pier').future);
    check(note?.title).equals('Pier plan');
    check(api.asked).equals(0);
  });

  /// Opens a note the server gives [answers] for: what is told, how often it
  /// was asked for and after how long, and that nothing is asked after that.
  ({int? status, int asked, Duration after}) opened(List<int?> answers) {
    late ({int? status, int asked, Duration after}) result;
    fakeAsync((async) {
      final api = _NoNotes(answers);
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => null),
          apiServiceProvider.overrideWithValue(api),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'ada',
              username: 'ada',
              email: 'ada@example.test',
              role: 'user',
            ),
          ),
          isOnlineProvider.overrideWithValue(true),
        ],
      );
      final provider = noteByIdProvider('gone-note');
      final subscription = container.listen(provider, (_, _) {});
      (Object, Duration)? told;
      unawaited(
        container
            .read(provider.future)
            .then<void>(
              (_) {},
              onError: (Object error) => told = (error, async.elapsed),
            ),
      );

      async.elapse(const Duration(minutes: 2));
      final (error, after) = told!;
      check(container.read(provider).isLoading).isFalse();
      result = (
        status: (error as DioException).response?.statusCode,
        asked: api.asked,
        after: after,
      );
      subscription.close();
      container.dispose();
      api.dispose();
    });
    return result;
  }

  test('an answer is told at once, and nothing is asked again', () {
    for (final status in [404, 403, 500, 502]) {
      check(opened([status]))
          .equals((status: status, asked: 1, after: Duration.zero));
    }
  });

  test('a dropped connection is tried again, twice at most', () {
    check(
      opened([null, 404]),
    ).equals((status: 404, asked: 2, after: const Duration(milliseconds: 200)));
    check(opened([null])).equals((
      status: null,
      asked: 3,
      after: const Duration(milliseconds: 600),
    ));
  });
}
