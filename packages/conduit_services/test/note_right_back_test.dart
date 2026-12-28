@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/notes_dao.dart'
    show kNoteEditRefused;
import 'package:conduit_core/database/daos/outbox_dao.dart' show OutboxStatus;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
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
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ren = User(
  id: 'ren',
  username: 'Ren',
  email: 'ren@example.test',
  role: 'user',
);

final class _NoNotes extends NotesList {
  @override
  Future<List<Note>> build() async => const [];
}

/// Rae's note, shared with Ren.
Map<String, dynamic> _there({required bool write}) => {
  'id': 'rope-list',
  'user_id': 'rae',
  'title': 'Rope list',
  'data': {
    'content': {'md': 'Two ropes'},
  },
  'write_access': write,
  'created_at': 1,
  'updated_at': 1,
};

final class _Api extends ApiService {
  _Api(WorkerManager workers)
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'Studio server',
          url: 'https://studio.invalid',
        ),
        workerManager: workers,
      );

  bool write = true;
  int reads = 0;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    reads++;
    return _there(write: write);
  }
}

final class _Engine extends SyncEngine {
  int drains = 0;

  @override
  Future<void> drainOutbox() async => drains++;

  @override
  Future<void> drainNow() async {}
}

void main() {
  /// Runs [body] on a note with words refused as the right to edit had gone.
  Future<void> refused(
    Future<void> Function(NotesService, AppDatabase, _Api, _Engine) body,
  ) async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final db = AppDatabase(NativeDatabase.memory());
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
    final workers = WorkerManager();
    final (api, engine) = (_Api(workers), _Engine());
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        notesListProvider.overrideWith(_NoNotes.new),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(_ren),
        isOnlineProvider.overrideWith((ref) => true),
        syncEngineProvider.overrideWith(() => engine),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => throw StateError('offline'),
        ),
      ],
    );
    final notes = NotesService(container);
    await db.into(db.notes).insert(serverToNoteRow(_there(write: true)));
    await notes.save(
      const NoteSave(
        id: 'rope-list',
        title: 'Rope list',
        markdown: 'Three ropes',
      ),
    );
    final op = (await db.outboxDao.activeForChat('rope-list')).single;
    await db.outboxDao.markParked(op.seq, error: '… $kNoteEditRefused');
    await db.notesDao.storeNoteAccessProjection(
      'rope-list',
      writeAccess: false,
    );
    engine.drains = 0;
    await body(notes, db, api, engine);
    await notes.close();
    container.dispose();
    workers.dispose();
    await db.close();
    PreferencesStore.debugReset();
  }

  Future<void> goesOut(NotesService notes, AppDatabase db) async {
    final after = (await notes.get('rope-list'))!;
    check(after.markdown).equals('Three ropes');
    check(after.summary.canEdit).isTrue();
    final queued = (await db.select(db.outboxOps).get()).single;
    check(queued.status).equals(OutboxStatus.pending);
  }

  test('a note with refused words asks for the right again as it is opened, '
      'and sends them once it is back', () async {
    await refused((notes, db, api, engine) async {
      final opened = (await notes.get('rope-list'))!;
      check(opened.markdown).equals('Three ropes');
      check(opened.summary.canEdit).isFalse();
      await pumpEventQueue(times: 200);
      check(engine.drains).equals(1);
      await goesOut(notes, db);
    });
  });

  test('left open, it asks each minute until the right is back', () {
    fakeAsync((async) {
      var done = false;
      unawaited(
        refused((notes, db, api, engine) async {
          api.write = false;
          await notes.get('rope-list');
          await Future<void>.delayed(const Duration(minutes: 3));
          check(api.reads).isGreaterOrEqual(3);
          check(engine.drains).equals(0);

          api.write = true;
          await Future<void>.delayed(const Duration(minutes: 1));
          check(engine.drains).equals(1);
          final reads = api.reads;
          await Future<void>.delayed(const Duration(minutes: 5));
          check(api.reads).equals(reads);
          await goesOut(notes, db);
        }).then((_) => done = true),
      );
      async.elapse(const Duration(minutes: 15));
      check(done).isTrue();
    });
  });
}
