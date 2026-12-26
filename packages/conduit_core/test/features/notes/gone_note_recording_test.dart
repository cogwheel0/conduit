import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/services/note_attachments_controller.dart';
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _user = User(
  id: 'user-1',
  username: 'ada',
  email: 'ada@example.test',
  role: 'user',
);

class _Offline extends ConnectivityStatusNotifier {
  @override
  ConnectivityStatus build() => ConnectivityStatus.offline;
}

/// A recording waits for a note that is deleted elsewhere, while the text
/// written in it stays as a conflict copy.
void main() {
  test('a recording that waits for a note deleted elsewhere is found in the '
      'copy that is left of it, and in the copy of that copy', () async {
    final root = await Directory.systemTemp.createTemp('gone_note_recording_');
    addTearDown(() => root.delete(recursive: true));
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final workers = WorkerManager();
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server-1',
        name: 'Marsh',
        url: 'https://marsh.example.test',
      ),
      workerManager: workers,
    );
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(_user),
        connectivityStatusProvider.overrideWith(_Offline.new),
      ],
    );
    addTearDown(container.dispose);
    final store = NoteAudioUploadStore(
      applicationSupportDirectory: () async => root,
      temporaryDirectory: () async => root,
    );

    Map<String, Object?> says(String md) => {
      'content': {'json': null, 'html': '', 'md': md},
    };
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    // Made here, and on the server since.
    await db
        .into(db.notes)
        .insert(
          serverToNoteRow({
            'id': 'local:herons',
            'user_id': _user.id,
            'title': 'Herons',
            'data': says('One'),
            'created_at': 1,
            'updated_at': 1,
          }),
        );
    await remapper.remapNote(
      localId: 'local:herons',
      serverId: 'herons',
      serverCreatedAt: 1,
      serverUpdatedAt: 1,
    );
    // One was made before it had the server's id.
    final waiting = <String>[];
    for (final noteId in ['local:herons', 'herons']) {
      final source = File('${root.path}/${waiting.length}.m4a');
      await source.writeAsBytes(List.filled(4096, 7));
      final item = await store.stage(
        source: source,
        serverId: 'server-1',
        accountId: 'user:${_user.id}',
        noteId: noteId,
        fileName: 'reeds.m4a',
      );
      waiting.add(item.id);
    }
    Future<void> writtenInAndGone(String id, String md) async {
      await db.notesDao.updateNoteWithOutbox(
        id,
        data: Value(jsonEncode(says(md))),
        localUpdatedAtNs: 2,
        enqueue: true,
      );
      await db.notesDao.letGoneNoteGo(id);
    }

    await writtenInAndGone('herons', 'Two');

    Future<List<String>> found() async {
      final row = (await db.select(db.notes).get()).single;
      final note = Note.fromJson(noteRowToServer(row));
      final controller = NoteAttachmentsController(
        container: container,
        store: store,
        noteId: note.id,
        currentNote: () => note,
        resolvedTitle: () => note.title,
        onNoteUpdated: (_) {},
        onChanged: () {},
        onNotice: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadPending();
      return [for (final item in controller.pending) item.id];
    }

    // The copy is sent, and goes the same way.
    for (final sent in ['copy-1', 'copy-2']) {
      check(await found()).unorderedEquals(waiting);
      final copy = (await db.select(db.notes).get()).single;
      await remapper.remapNote(
        localId: copy.id,
        serverId: sent,
        serverCreatedAt: 3,
        serverUpdatedAt: 3,
      );
      check(await found()).unorderedEquals(waiting);
      await writtenInAndGone(sent, 'After $sent');
    }
    check(await found()).unorderedEquals(waiting);
  });
}
