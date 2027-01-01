import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/services/note_attachments_controller.dart';
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart';
import 'package:conduit_core/features/notes/services/note_before_attach.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _then = 1713786305000000000;
const _since = 1713786399000000000;

class _NoDrain extends SyncEngine {
  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainOutbox() async {}
}

class _Online extends ConnectivityStatusNotifier {
  @override
  ConnectivityStatus build() => ConnectivityStatus.online;
}

Map<String, dynamic> _note(String md, int updatedAt) => {
  'id': 'note-1',
  'user_id': 'user-1',
  'title': 'Kiln log',
  'data': {
    'content': {'md': md, 'html': ''},
    'files': <Object?>[],
  },
  'meta': <String, dynamic>{},
  'is_pinned': false,
  'created_at': _then,
  'updated_at': updatedAt,
};

/// Takes recordings, and has the note as [there]; null can't be read.
class _Server extends ApiService {
  _Server()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-1',
          name: 'Studio',
          url: 'https://studio.invalid',
        ),
        workerManager: WorkerManager(),
      );

  Map<String, dynamic>? there;
  var reads = 0;

  /// Holds the answer while set; [asked] completes when a read waits for it.
  Completer<void>? held;
  final asked = Completer<void>();

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    reads++;
    final answer = there;
    if (held case final held?) {
      asked.complete();
      await held.future;
    }
    return answer ??
        (throw DioException.connectionError(
          requestOptions: RequestOptions(path: '/api/v1/notes/$id'),
          reason: 'away',
        ));
  }

  @override
  Future<String> uploadFile(
    String filePath,
    String fileName, {
    String? contentType,
    Map<String, dynamic>? metadata,
    CancelToken? cancelToken,
    ApiAuthSnapshot? authSnapshot,
  }) async => 'take-1';

  @override
  Future<List<FileInfo>?> searchFilesForSession({
    String? query,
    String? contentType,
    int? limit,
    int? offset,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => const [];
}

/// A recording goes into the note as its server has it: the copy here can be from
/// before somebody else wrote in it, and would meet that as another edit.
void main() {
  late AppDatabase db;
  late Directory root;
  late _Server server;
  late ProviderContainer container;
  late NoteAttachmentsController controller;
  late Completer<NoteAudioNotice> told;
  var unsaved = false;

  Future<Note> here() async =>
      Note.fromJson(noteRowToServer((await db.notesDao.getNote('note-1'))!));

  setUp(() async {
    unsaved = false;
    root = await Directory.systemTemp.createTemp('conduit-note-take-');
    db = AppDatabase(NativeDatabase.memory());
    await db.into(db.notes).insert(serverToNoteRow(_note('Cone 6', _then)));
    server = _Server();
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(server),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'user-1',
            username: 'ren',
            email: 'ren@example.com',
            role: 'user',
          ),
        ),
        connectivityStatusProvider.overrideWith(_Online.new),
        syncEngineProvider.overrideWith(_NoDrain.new),
      ],
    );
    var open = await here();
    told = Completer();
    controller = NoteAttachmentsController(
      container: container,
      store: NoteAudioUploadStore(
        applicationSupportDirectory: () async =>
            Directory('${root.path}/support').create(recursive: true),
        temporaryDirectory: () async => Directory('${root.path}/cache'),
      ),
      noteId: 'note-1',
      currentNote: () => open,
      resolvedTitle: () => open.title,
      onNoteUpdated: (note) => open = note,
      onChanged: () {},
      hasOwnWords: () => unsaved,
      onNotice: told.complete,
    )..start();
  });

  tearDown(() async {
    if (server.held case final held? when !held.isCompleted) held.complete();
    await controller.close();
    container.dispose();
    await db.close();
    await root.delete(recursive: true);
  });

  /// Records, and waits until that is in the note.
  Future<void> records() async {
    final take = File('${root.path}/take.m4a')..writeAsBytesSync([1, 2, 3]);
    check(await controller.stage(take)).isTrue();
    check(await told.future).equals(NoteAudioNotice.recordingSaved);
  }

  Future<(String, List<Object?>)> stored() async {
    final data = decodeNoteData((await db.notesDao.getNote('note-1'))!.data);
    return (
      notePageMarkdown(data, kNoteMainPageId),
      [for (final file in data['files'] as List) (file as Map)['id']],
    );
  }

  test('a recording joins what was written there since, and meets no other '
      'edit', () async {
    final there = server.there = _note('Cone 6\n\nSlow cool', _since);
    await records();
    final (md, files) = await stored();
    check(md).equals('Cone 6\n\nSlow cool');
    check(files).deepEquals(['take-1']);

    // As the sender looks at the server's note before it sends.
    await db.notesDao.mergeServerNote(serverRaw: there, readerId: 'user-1');
    check(await db.select(db.notes).get()).length.equals(1);
    check((await stored()).$2).deepEquals(['take-1']);
    check((await db.notesDao.getNote('note-1'))!.dirtyData).isTrue();
  });

  test('it joins the copy here where the server\'s cannot be read', () async {
    await records();
    final (md, files) = await stored();
    check(md).equals('Cone 6');
    check(files).deepEquals(['take-1']);
  });

  test(
    'words that are still to be sent stay, and are left to the sender',
    () async {
      await (db.update(db.notes)..where((note) => note.id.equals('note-1')))
          .write(const NotesCompanion(dirtyData: Value(true)));
      server.there = _note('Cone 6\n\nSlow cool', _since);
      await records();
      check((await stored()).$1).equals('Cone 6');
      check(server.reads).equals(0);
      check(await db.select(db.notes).get()).length.equals(1);
    },
  );

  for (final (what, change) in [
    ('a recording', (NoteAttachmentsController _) => records()),
    (
      'a file taken off',
      (NoteAttachmentsController controller) =>
          controller.removeAttachedFile('glaze'),
    ),
  ]) {
    test('$what leaves the title that somebody else gave the note', () async {
      final now = _note('Cone 6', _since)..['title'] = 'Kiln log, March';
      (now['data'] as Map)['files'] = [
        {'id': 'glaze', 'type': 'file'},
      ];
      server.there = now;
      await change(controller);
      final row = (await db.notesDao.getNote('note-1'))!;
      check(row.title).equals('Kiln log, March');
      check(row.dirtyTitle).isFalse();
      check(row.dirtyData).isTrue();
    });
  }

  for (final ownWords in [false, true]) {
    test(
      'a file taken off ${ownWords ? 'an editor with words of its own reads '
                'nothing anew' : 'joins what was written there since, too'}',
      () async {
        final now = _note('Cone 6\n\nSlow cool', _since);
        (now['data'] as Map)['files'] = [
          {'id': 'glaze', 'type': 'file'},
        ];
        server.there = now;
        unsaved = ownWords;
        check(await controller.removeAttachedFile('glaze')).isNotNull();
        final (md, files) = await stored();
        check(md).equals(ownWords ? 'Cone 6' : 'Cone 6\n\nSlow cool');
        check(files).isEmpty();
        check(server.reads).equals(ownWords ? 0 : 1);
      },
    );
  }

  for (final sent in [false, true]) {
    test('words saved while the server is asked wait for nothing, and stay'
        '${sent ? ' once they are sent' : ''}', () async {
      server
        ..there = _note('Cone 6\n\nSlow cool', _since)
        ..held = Completer();
      final recorded = records();
      await server.asked.future;

      // As the editor saves, and the sender notes what the server took.
      await container
          .read(noteLocksProvider)
          .runExclusive(
            'note-1',
            () => db.notesDao.updateNoteWithOutbox(
              'note-1',
              data: Value(
                jsonEncode({
                  'content': {'md': 'Cone 6, oxidation', 'html': ''},
                  'files': <Object?>[],
                }),
              ),
              localUpdatedAtNs: _since,
              enqueue: true,
            ),
          );
      check((await stored()).$1).equals('Cone 6, oxidation');
      if (sent) {
        await (db.update(
          db.notes,
        )..where((note) => note.id.equals('note-1'))).write(
          const NotesCompanion(
            dirtyData: Value(false),
            serverUpdatedAt: Value(_since + 1),
          ),
        );
      }

      server.held!.complete();
      await recorded;
      final (md, files) = await stored();
      check(md).equals('Cone 6, oxidation');
      check(files).deepEquals(['take-1']);
      check(await db.select(db.notes).get()).length.equals(1);
    });
  }

  test('a server that says nothing is waited for a few seconds', () {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    fakeAsync((time) {
      server.held = Completer();
      final silent = AppDatabase(NativeDatabase.memory());
      var attached = false;
      unawaited(
        silent
            .into(silent.notes)
            .insert(serverToNoteRow(_note('Cone 6', _then)))
            .then(
              (_) => attachToServersNote(
                silent,
                NoteLocks(),
                server,
                'note-1',
                accountId: 'user-1',
                stillWanted: () => true,
                attach: () async => attached = true,
              ),
            ),
      );
      time.elapse(kNoteReadBeforeAttach - const Duration(milliseconds: 1));
      check(server.asked.isCompleted).isTrue();
      check(attached).isFalse();
      time.elapse(const Duration(milliseconds: 1));
      check(attached).isTrue();
      unawaited(silent.close());
      time.flushMicrotasks();
    });
  });
}
