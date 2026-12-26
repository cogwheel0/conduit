import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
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
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Holds each upload until told how it ends.
class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-1',
          name: 'Marsh',
          url: 'https://marsh.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final entered = Completer<void>();
  final uploaded = Completer<String>()..future.ignore();

  @override
  Future<String> uploadFile(
    String filePath,
    String fileName, {
    String? contentType,
    Map<String, dynamic>? metadata,
    CancelToken? cancelToken,
    ApiAuthSnapshot? authSnapshot,
  }) {
    if (!entered.isCompleted) entered.complete();
    return uploaded.future;
  }
}

class _Offline extends ConnectivityStatusNotifier {
  @override
  ConnectivityStatus build() => ConnectivityStatus.offline;
}

class _NoSync extends SyncEngine {
  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainOutbox() async {}
}

/// A store on a disk that may have no room left for a server's file id.
class _Store extends NoteAudioUploadStore {
  _Store({
    required super.applicationSupportDirectory,
    required super.temporaryDirectory,
  });

  bool full = false;

  @override
  Future<bool> save(PendingNoteAudioUpload item) {
    if (full && item.serverFileId != null) {
      throw const FileSystemException('No space left on device');
    }
    return super.save(item);
  }
}

/// The user agrees to remove a recording, and an attempt to upload it has
/// begun while they were asked.
void main() {
  late _Api api;
  late AppDatabase db;
  late ProviderContainer container;
  late _Store store;
  late Note note;
  late List<NoteAudioNotice> notices;

  NoteAttachmentsController editor() {
    final controller = NoteAttachmentsController(
      container: container,
      store: store,
      noteId: 'herons',
      currentNote: () => note,
      resolvedTitle: () => note.title,
      onNoteUpdated: (updated) => note = updated,
      onChanged: () {},
      onNotice: notices.add,
    );
    addTearDown(() {
      if (!api.uploaded.isCompleted) api.uploaded.completeError('over');
      return controller.close();
    });
    return controller;
  }

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('recording_removal_');
    addTearDown(() => root.delete(recursive: true));
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db
        .into(db.notes)
        .insert(
          serverToNoteRow({
            'id': 'herons',
            'user_id': 'user-1',
            'title': 'Herons',
            'data': {
              'content': {'json': null, 'html': '', 'md': 'One'},
            },
            'created_at': 1,
            'updated_at': 1,
          }),
        );
    api = _Api();
    addTearDown(api.dispose);
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'user-1',
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        connectivityStatusProvider.overrideWith(_Offline.new),
        syncEngineProvider.overrideWith(_NoSync.new),
      ],
    );
    addTearDown(container.dispose);
    store = _Store(
      applicationSupportDirectory: () async => root,
      temporaryDirectory: () async => root,
    );
    await store.stage(
      source: await File('${root.path}/reeds.m4a')
          .writeAsBytes(List.filled(4096, 7)),
      serverId: 'server-1',
      accountId: noteAudioAccountId('user-1')!,
      noteId: 'herons',
      fileName: 'reeds.m4a',
    );
    note = Note.fromJson(
      noteRowToServer((await db.notesDao.getNote('herons'))!),
    );
    notices = [];
  });

  Future<List<PendingNoteAudioUpload>> stored() => store.loadForNote(
    serverId: 'server-1',
    accountId: noteAudioAccountId('user-1')!,
    noteId: 'herons',
  );

  for (final (where, inAnother) in [
    ('here', false),
    ('in another editor', true),
  ]) {
    test('it is removed once the attempt $where has failed', () async {
      final open = editor();
      await open.loadPending();
      final trying = inAnother ? editor() : open;
      if (inAnother) await trying.loadPending();
      final attempt = trying.retry();
      await api.entered.future;

      var ended = false;
      final removal = open
          .removePending(open.pending.single.id)
          .whenComplete(() => ended = true);
      await pumpEventQueue();
      check(ended).isFalse();
      check(open.pending).length.equals(1);

      api.uploaded.completeError(StateError('offline'));
      await removal;
      await attempt;
      check(open.pending).isEmpty();
      check(await stored()).isEmpty();
      check(notices).deepEquals([NoteAudioNotice.removed]);
    });
  }

  test('it stays with the note when the attempt has attached it, and that is '
      'said', () async {
    final open = editor();
    await open.loadPending();
    final attempt = open.retry();
    await api.entered.future;
    final removal = open.removePending(open.pending.single.id);
    api.uploaded.complete('file-1');
    await removal;
    await attempt;
    check(open.pending).isEmpty();
    check(note.data.files!.single['id']).equals('file-1');
    check(notices).deepEquals([NoteAudioNotice.recordingSaved]);
  });

  /// Removed here, while an attempt in another editor ends as [end] has it.
  /// This editor's own list knows nothing of that.
  Future<NoteAttachmentsController> removedAs(
    Future<void> Function() end,
  ) async {
    final open = editor();
    await open.loadPending();
    final other = editor();
    await other.loadPending();
    final attempt = other.retry();
    await api.entered.future;
    final removal = open.removePending(open.pending.single.id);
    await end();
    api.uploaded.complete('file-1');
    await removal;
    await attempt;
    return open;
  }

  test('it stays with the note when an attempt in another editor has attached '
      'it, and that is said', () async {
    final open = await removedAs(() async {});
    check(open.pending).isEmpty();
    check(note.data.files!.single['id']).equals('file-1');
    check(notices).deepEquals([NoteAudioNotice.recordingSaved]);
  });

  test('it stays when an attempt in another editor left its file on the '
      'server unattached, and that is said', () async {
    final open = await removedAs(() async {
      await db.delete(db.notes).go();
    });
    check((await stored()).single.serverFileId).equals('file-1');
    check(open.pending.single.serverFileId).equals('file-1');
    check(notices).deepEquals([NoteAudioNotice.uploadFailed]);
  });

  test('it stays with the note when another editor had attached it before, and '
      'that is said', () async {
    final open = editor();
    await open.loadPending();
    final other = editor();
    await other.loadPending();
    api.uploaded.complete('file-1');
    await other.retry();
    check(open.pending).length.equals(1);

    await open.removePending(open.pending.single.id);
    check(open.pending).isEmpty();
    check(note.data.files!.single['id']).equals('file-1');
    check(notices).deepEquals([NoteAudioNotice.recordingSaved]);
  });

  test('it stays when its file is on the server, though that could not be '
      'written down', () async {
    final open = editor();
    await open.loadPending();
    final attempt = open.retry();
    await api.entered.future;
    final removal = open.removePending(open.pending.single.id);
    store.full = true;
    api.uploaded.complete('file-1');
    await removal;
    await attempt;
    check(open.pending.single.serverFileId).equals('file-1');
    check(await stored()).length.equals(1);
    check(notices).deepEquals([NoteAudioNotice.uploadFailed]);
  });

  test('it stays when this editor knows of its file on the server and the '
      'stored record cannot be read', () async {
    final open = editor();
    await open.loadPending();
    final attempt = open.retry();
    await api.entered.future;
    await db.delete(db.notes).go();
    api.uploaded.complete('file-1');
    await attempt;
    final item = open.pending.single;
    check(item.serverFileId).equals('file-1');
    final manifest = File('${File(item.localPath).parent.path}/manifest.json');
    check(await manifest.exists()).isTrue();
    await manifest.writeAsString('{');

    await open.removePending(item.id);
    check(open.pending.single.serverFileId).equals('file-1');
    check(await stored()).length.equals(1);
    check(notices).deepEquals([NoteAudioNotice.uploadFailed]);
  });
}
