@TestOn('vm')
library;

import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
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
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _NoDrain extends SyncEngine {
  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainOutbox() async {}
}

class _NoNotes extends NotesList {
  @override
  Future<List<Note>> build() async => const [];
}

class _Ready extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}

  @override
  Future<void> get settled async {}
}

class _Server extends ApiService {
  _Server()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'Studio',
          url: 'https://studio.invalid',
        ),
        workerManager: WorkerManager(),
      );

  late Map<String, dynamic> there;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async => there;
}

const _kept = {'id': 'f0', 'type': 'file', 'name': 'glaze.pdf'};

Map<String, dynamic> _note(String md, int updatedAt) => {
  'id': 'note-1',
  'user_id': 'user-1',
  'title': 'Kiln log',
  'data': {
    'content': {'md': md, 'html': ''},
    'files': [_kept],
  },
  'is_pinned': false,
  'created_at': 1713786305000000000,
  'updated_at': updatedAt,
};

void main() {
  for (final (what, change, files) in [
    (
      'a file put on a note by hand',
      (NotesService notes) => notes.attach(
        const NoteAttach(
          noteId: 'note-1',
          file: NoteFile(id: 'f1', name: 'cones.pdf'),
        ),
      ),
      ['f0', 'f1'],
    ),
    (
      'a file taken off it',
      (NotesService notes) =>
          notes.detach(const NoteDetach(noteId: 'note-1', fileId: 'f0')),
      <String>[],
    ),
  ]) {
    test('$what joins what was written there since, and meets no other '
        'edit', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
      await db
          .into(db.notes)
          .insert(serverToNoteRow(_note('Cone 6', 1713786305000000000)));
      final session = Object();
      final server = _Server()
        ..there = (_note('Cone 6\n\nSlow cool', 1713786399000000000)
          ..['title'] = 'Kiln log, March');
      final container = ProviderContainer(
        overrides: [
          openWebUiAccountStorageIsolationProvider.overrideWith(_Ready.new),
          appDatabaseProvider.overrideWith((ref) => db),
          apiServiceProvider.overrideWithValue(server),
          isOnlineProvider.overrideWithValue(true),
          notesListProvider.overrideWith(_NoNotes.new),
          syncEngineProvider.overrideWith(_NoDrain.new),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'user-1',
              username: 'ren',
              email: 'ren@example.com',
              role: 'user',
            ),
          ),
          primaryAccountProvider.overrideWith(
            (ref) => const PrimaryAccountRef(
              PrimaryAccountKind.openWebUi,
              'server-a',
            ),
          ),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
        ],
      );
      addTearDown(container.dispose);
      final notes = NotesService(container);
      addTearDown(notes.close);

      final shown = await change(notes);
      expect(shown.markdown, 'Cone 6\n\nSlow cool');
      expect(shown.files.map((file) => file.id), files);
      expect(shown.summary.title, 'Kiln log, March');

      // As the sender looks at the server's note before it sends.
      await db.notesDao.mergeServerNote(
        serverRaw: server.there,
        readerId: 'user-1',
      );
      final row = (await db.select(db.notes).get()).single;
      expect(row.dirtyData, isTrue);
      expect((row.title, row.dirtyTitle), ('Kiln log, March', false));
    });
  }
}
