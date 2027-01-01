@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:conduit_services/src/settled.dart';
import 'package:dio/dio.dart'
    show DioException, DioExceptionType, RequestOptions, Response;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ada = User(
  id: 'ada',
  username: 'ada',
  email: 'ada@example.test',
  role: 'user',
);

final class _NoNotes extends NotesList {
  @override
  Future<List<Note>> build() async => const <Note>[];
}

final class _Certified extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}

  @override
  Future<void> get settled async {}
}

final class _Engine extends SyncEngine {
  @override
  Future<void> letGoneNotesGo({String? found}) async {}

  @override
  Future<void> drainNow() async {}

  @override
  Future<void> sendRestingNotes() async {}
}

/// Answers a note once it is told to.
final class _HeldApi extends ApiService {
  _HeldApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'Harbour',
          url: 'https://chat.example.test',
        ),
        workerManager: WorkerManager(),
      );

  int asked = 0;
  final answered = Completer<void>();
  Map<String, dynamic>? there;
  int? refusal;

  void answer(Map<String, dynamic> note) {
    there = note;
    answered.complete();
  }

  void refuse(int status) {
    refusal = status;
    answered.complete();
  }

  @override
  Future<Map<String, dynamic>> getNoteById(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    asked++;
    await answered.future;
    if (refusal case final status?) throw _refused(status);
    return there!;
  }
}

DioException _refused(int status) {
  final request = RequestOptions(path: '/api/v1/notes/tides');
  return DioException(
    requestOptions: request,
    type: DioExceptionType.badResponse,
    response: Response<Object?>(
      requestOptions: request,
      statusCode: status,
      data: const {'detail': 'Not found'},
    ),
  );
}

void main() {
  Map<String, dynamic> note(String text, {int at = 1, bool write = true}) => {
    'id': 'tides',
    'user_id': 'bea',
    'title': 'Tides',
    'data': {
      'content': {'md': text},
    },
    'write_access': write,
    'created_at': 1718000000000000000,
    'updated_at': 1718000000000000000 + at,
  };

  late AppDatabase db;
  late _HeldApi api;
  late NotesService notes;
  late List<String?> told;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
    api = _HeldApi();
    addTearDown(api.dispose);
    final container = ProviderContainer(
      retry: daemonProviderRetry,
      overrides: [
        openWebUiAccountStorageIsolationProvider.overrideWith(_Certified.new),
        appDatabaseProvider.overrideWith((ref) => db),
        notesListProvider.overrideWith(_NoNotes.new),
        apiServiceProvider.overrideWith((ref) => api),
        syncEngineProvider.overrideWith(_Engine.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(_ada),
        isOnlineProvider.overrideWith((ref) => true),
        primaryAccountProvider.overrideWithValue(
          const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'server-a'),
        ),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => throw StateError('offline'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    told = [];
    notes = NotesService(container, events: events);
    addTearDown(notes.close);
    events.attach('window', (envelope) {
      if (envelope.event != ConduitEvents.notesChanged) return;
      final id = NotesChanged.fromJson(envelope.payload).noteId;
      if (id != null) told.add(id);
    });
    await db.notesDao.mergeServerNote(
      serverRaw: note('High at six.'),
      readerId: 'ada',
    );
  });

  test('a stored note is shown before its server has answered, and nothing is '
      'told when that has the same', () async {
    final shown = (await notes.get('tides'))!;
    expect((shown.markdown, shown.summary.canEdit), ('High at six.', true));
    api.answer(note('High at six.'));
    await pumpEventQueue();
    expect(api.asked, 1);
    expect(told, isEmpty);
  });

  for (final (what, answer, text, canEdit) in [
    ('other words', note('High at nine.', at: 2), 'High at nine.', true),
    ('no right to edit any more', note('High at six.', write: false),
        'High at six.', false),
  ]) {
    test('$what at the server is told, and shown next', () async {
      await notes.get('tides');
      api.answer(answer);
      await pumpEventQueue();
      expect(told, ['tides']);
      final shown = (await notes.get('tides'))!;
      expect((shown.markdown, shown.summary.canEdit), (text, canEdit));
      await pumpEventQueue();
      expect(told, ['tides'], reason: 'told of what it shows');
    });
  }

  test('a stored note is shown to the account that the request names, and to '
      'no other', () async {
    await expectLater(
      notes.get('tides', from: 'server-b'),
      throwsA(
        isA<RpcError>().having((e) => e.args['reason'], 'reason', 'account'),
      ),
    );
    await pumpEventQueue();
    expect(api.asked, 0);
    expect(told, isEmpty);
    expect(
      (await notes.get('tides', from: 'server-a'))!.markdown,
      'High at six.',
    );
  });

  test('the newest is the server\'s, though one is stored', () async {
    final newest = notes.get('tides', newest: true);
    await pumpEventQueue();
    api.answer(note('High at nine.', at: 2));
    expect((await newest)!.markdown, 'High at nine.');
  });

  for (final status in [404, 403]) {
    test('a note the server answers $status for is told, and not shown from '
        'here again', () async {
      await notes.get('tides');
      api.refuse(status);
      await pumpEventQueue();
      expect(told, ['tides']);
      final again = notes.get('tides');
      if (status == 404) {
        expect(await again, isNull);
      } else {
        await expectLater(
          again,
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.unauthorized,
            ),
          ),
        );
      }
      await pumpEventQueue();
      expect(told, ['tides']);
    });
  }
}
