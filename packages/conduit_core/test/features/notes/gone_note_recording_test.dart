import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/notes_dao.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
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
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:dio/dio.dart'
    show Headers, HttpClientAdapter, RequestOptions, ResponseBody;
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

final class _SignedIn extends Notifier<User?> {
  @override
  User? build() => _user;

  void use(User? user) => state = user;
}

final _signedIn = NotifierProvider<_SignedIn, User?>(_SignedIn.new);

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

  group('a note with nothing unsent, deleted elsewhere,', () {
    late Directory root;
    late AppDatabase db;
    late ApiService api;
    late ProviderContainer container;
    late _Store store;
    late FakeSyncApiClient client;
    late _Away server;

    setUp(() async {
      client = FakeSyncApiClient(FakeOpenWebUiServer())
        ..nullNoteIds.add('herons');
      root = await Directory.systemTemp.createTemp('gone_note_recording_');
      addTearDown(() => root.delete(recursive: true));
      db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      api = ApiService(
        serverConfig: const ServerConfig(
          id: 'server-1',
          name: 'Marsh',
          url: 'https://marsh.example.test',
        ),
        workerManager: WorkerManager(),
        authToken: 'token',
      );
      api.dio.httpClientAdapter = server = _Away();
      addTearDown(api.dispose);
      container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          apiServiceProvider.overrideWithValue(api),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWith((ref) => ref.watch(_signedIn)),
          connectivityStatusProvider.overrideWith(_Offline.new),
          noteAudioUploadStoreProvider.overrideWith((ref) => store),
          syncApiClientProvider.overrideWithValue(client),
          isOnlineProvider.overrideWithValue(true),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
        ],
      );
      addTearDown(container.dispose);
      store = _Store(root);
      await db.notesDao.mergeServerNote(serverRaw: _herons);
    });

    /// Ends with the first upload of each editor.
    final firstUpload = Expando<Future<void>>();

    NoteAttachmentsController editor(
      Note note, {
      void Function(NoteAudioNotice notice)? told,
    }) {
      var uploading = false;
      final ended = Completer<void>();
      late final NoteAttachmentsController controller;
      controller = NoteAttachmentsController(
        container: container,
        store: store,
        noteId: note.id,
        currentNote: () => note,
        resolvedTitle: () => note.title,
        onNoteUpdated: (_) {},
        onChanged: () {
          if (uploading && !controller.isUploading && !ended.isCompleted) {
            ended.complete();
          }
          uploading = controller.isUploading;
        },
        onNotice: told ?? (_) {},
      );
      // Waits for what it still writes, under a folder that goes next.
      addTearDown(controller.close);
      firstUpload[controller] = ended.future;
      return controller;
    }

    Future<File> recorded() =>
        File('${root.path}/reeds.m4a').writeAsBytes(List.filled(4096, 7));

    /// An editor of [note] with a recording that waits. The attempt to upload
    /// it at once has failed: until then it can't be deleted.
    Future<NoteAttachmentsController> recordedIn(Note note) async {
      final open = editor(note);
      await open.stage(await recorded());
      await firstUpload[open]!;
      return open;
    }

    // What is left of a move that was cut off, unreadable.
    File cutOff() => File(
      '${root.path}/note_audio_uploads/${_hash('server-1')}/'
      '${_hash('user:user-1')}/.rebind-one.json',
    );

    Future<void> checkForDeleted() async {
      await container.read(syncEngineProvider.notifier).reconcileNow();
      check(await db.notesDao.getNote('herons')).isNull();
    }

    Future<void> foundInTheCopy({int recordings = 1}) async {
      final row = (await db.select(db.notes).get()).single;
      check(row.isConflictCopy).isTrue();
      check(row.data).contains('One');
      final copy = editor(Note.fromJson(noteRowToServer(row)));
      await copy.loadPending();
      check(copy.pending).length.equals(recordings);
    }

    test('goes whole when no recording waits for it', () async {
      // A move was cut off before it was written down.
      await File('${cutOff().path}.tmp').create(recursive: true);
      await store.stage(
        source: await recorded(),
        serverId: 'server-1',
        accountId: noteAudioAccountId(_user.id)!,
        noteId: 'another',
        fileName: 'reeds.m4a',
      );
      await checkForDeleted();
      check(await db.select(db.notes).get()).isEmpty();
    });

    test('leaves a copy with the recording that waits for it', () async {
      await recordedIn(Note.fromJson(_herons));
      await checkForDeleted();
      await foundInTheCopy();
    });

    test('leaves a copy that shows its recording also when it is sent to the '
        'server while it is opened', () async {
      await recordedIn(Note.fromJson(_herons));
      await checkForDeleted();
      store.loading = () async {
        store.loading = null;
        await container.read(syncEngineProvider.notifier).drainNow();
        // The check that left the copy sends it, too: that drain may be the
        // one under way.
        Future<bool> isSent() async =>
            !(await db.select(db.notes).get()).single.id.startsWith('local:');
        for (var i = 0; i < 100 && !await isSent(); i++) {
          await pumpEventQueue();
        }
        check(await isSent()).isTrue();
      };
      await foundInTheCopy();
      check(store.loading).isNull();
    });

    test('leaves a copy whose recording an editor still open on it can '
        'neither delete nor take along', () async {
      final note = Note.fromJson(_herons);
      final open = await recordedIn(note);
      final id = open.pending.single.id;
      final other = editor(note);
      await other.loadPending();
      check(other.pending.map((item) => item.id)).deepEquals([id]);
      await checkForDeleted();

      await open.removePending(id);
      check(open.pending).isEmpty();
      await foundInTheCopy();

      await other.rebindTo(note, note.copyWith(id: 'local:draft'));
      check(other.pending).isEmpty();
      await foundInTheCopy();
    });

    for (final (what, unknown) in [
      ('the recordings cannot be read', () async => store.fails = true),
      (
        'the move of a recording to another note is still to be ended',
        () => cutOff()
            .create(recursive: true)
            .then((it) => it.writeAsString('{')),
      ),
      (
        'the account is not known',
        () async => container.read(_signedIn.notifier).use(null),
      ),
    ]) {
      test('stays while $what, and goes with the next sync that can '
          'tell', () async {
        final engine = container.read(syncEngineProvider.notifier);
        await unknown();
        await engine.reconcileNow();
        final row = (await db.select(db.notes).get()).single;
        check(row.id).equals('herons');
        check(row.isConflictCopy).isFalse();
        check(await db.select(db.outboxOps).get()).isEmpty();
        // Else the next sync would leave it for a day.
        check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);

        store.fails = false;
        if (await cutOff().exists()) await cutOff().delete();
        container.read(_signedIn.notifier).use(_user);
        await checkForDeleted();
        check(await db.select(db.notes).get()).isEmpty();
        check(await db.syncMetaDao.getNotesLastFullReconcileAt())
            .isGreaterThan(0);
      });
    }

    // The check has asked, and leaves the copy next.
    for (final (what, change)
        in <
          (
            String,
            Future<void> Function(NoteAttachmentsController open, Note note),
          )
        >[
          (
            'deletes it',
            (open, _) => open.removePending(open.pending.single.id),
          ),
          (
            'takes it along',
            (open, note) =>
                open.rebindTo(note, note.copyWith(id: 'local:draft')),
          ),
        ]) {
      test('leaves a copy with its recording though an editor still open on it '
          '$what at that moment', () async {
        final note = Note.fromJson(_herons);
        final open = await recordedIn(note);
        Future<void>? changed;
        store.asked = () async {
          store.asked = null;
          changed = change(open, note);
          await pumpEventQueue();
        };
        await checkForDeleted();
        await changed!;
        check(open.pending).isEmpty();
        await foundInTheCopy();
      });
    }

    test('leaves a copy of its copy for a recording whose manifest cannot be '
        'read for a while', () async {
      await recordedIn(Note.fromJson(_herons));
      await checkForDeleted();
      final first = (await db.select(db.notes).get()).single;
      final remapper = IdRemapper(db);
      addTearDown(remapper.dispose);
      await remapper.remapNote(
        localId: first.id,
        serverId: 'copy-1',
        serverCreatedAt: 3,
        serverUpdatedAt: 3,
      );
      await (db.update(db.notes)..where((t) => t.id.equals('copy-1'))).write(
        const NotesCompanion(dirtyTitle: Value(false), dirtyData: Value(false)),
      );
      await db.outboxDao.purgeFor(['copy-1', first.id], OutboxKind.noteCreate);
      client.nullNoteIds.add('copy-1');
      final manifest = await root
          .list(recursive: true)
          .where((it) => it is File && it.path.endsWith('/manifest.json'))
          .cast<File>()
          .single;
      final written = await manifest.readAsString();
      await manifest.writeAsString('{');

      await container.read(syncEngineProvider.notifier).reconcileNow();
      check(await db.notesDao.getNote('copy-1')).isNull();
      await manifest.writeAsString(written);
      await foundInTheCopy();
    });

    group('and a recording finished after that', () {
      final note = Note.fromJson(_herons);
      late List<NoteAudioNotice> told;
      setUp(() => told = []);

      Future<NoteAttachmentsController> finishedIn(Note note) async {
        final open = editor(note, told: told.add);
        await open.stage(await recorded());
        await firstUpload[open]!;
        return open;
      }

      /// A delete here, with its answer from the server unless [asked] alone.
      Future<void> deletedHere({bool confirmed = true}) async {
        await db.notesDao.tombstoneWithOutbox('herons');
        if (confirmed) await db.notesDao.purgeReconciledNote('herons');
      }

      test('stays in a copy of it, which the editor says, as does the '
          'next', () async {
        await checkForDeleted();
        check(await db.select(db.notes).get()).isEmpty();
        final open = await finishedIn(note);
        check(told).deepEquals([NoteAudioNotice.recordingSaved]);
        check(open.pending).isEmpty();
        await foundInTheCopy();
        await finishedIn(note);
        await foundInTheCopy(recordings: 2);
      });

      test('stays in a copy of it when it ends as the note goes', () async {
        Future<Object?>? finished;
        store.asked = () async {
          store.asked = null;
          finished = finishedIn(note);
          await pumpEventQueue();
        };
        await checkForDeleted();
        await finished!;
        await foundInTheCopy();
      });

      for (final uploaded in [true, false]) {
        test('is told as saved when the note goes while it is uploaded, '
            '${uploaded ? 'which succeeds' : 'which fails'}', () async {
          server.uploading = () async {
            await checkForDeleted();
            return uploaded;
          };
          final open = await finishedIn(note);
          check(told).deepEquals([NoteAudioNotice.recordingSaved]);
          check(open.pending).isEmpty();
          await foundInTheCopy();
        });
      }

      test('is told as saved, not as deleted, when the user deletes it while '
          'it is uploaded and the note goes', () async {
        final open = editor(note, told: told.add);
        Future<void>? removed;
        server.uploading = () async {
          removed = open.removePending(open.pending.single.id);
          await checkForDeleted();
          return true;
        };
        await open.stage(await recorded());
        await firstUpload[open]!;
        await removed!;
        check(told).deepEquals([NoteAudioNotice.recordingSaved]);
        check(open.pending).isEmpty();
        await foundInTheCopy();
      });

      for (final uploaded in [true, false]) {
        test('is told as saved, once, to the user who deletes it in another '
            'editor meanwhile, when the upload '
            '${uploaded ? 'succeeds' : 'fails'}', () async {
          final toldThere = <NoteAudioNotice>[];
          final there = editor(note, told: toldThere.add);
          Future<void>? removed;
          server.uploading = () async {
            await there.loadPending();
            removed = there.removePending(there.pending.single.id);
            await checkForDeleted();
            return uploaded;
          };
          await finishedIn(note);
          await removed!;
          check(toldThere).deepEquals([NoteAudioNotice.recordingSaved]);
          check(there.pending).isEmpty();
          check(told).deepEquals([NoteAudioNotice.recordingSaved]);
          await foundInTheCopy();
        });
      }

      test('brings back no note that was deleted here', () async {
        for (final confirmed in [false, true]) {
          await deletedHere(confirmed: confirmed);
          final open = await finishedIn(note);
          check(open.pending).length.equals(1);
          check(told.removeLast()).equals(NoteAudioNotice.uploadFailed);
          check((await db.select(db.notes).get()).where((row) => !row.deleted))
              .isEmpty();
          await db.notesDao.purgeReconciledNote('herons');
          await db.notesDao.mergeServerNote(serverRaw: _herons);
        }
      });

      test(
        'is the note\'s own when a pull has brought that back, and gone with '
        'it when it is deleted here then',
        () async {
          await checkForDeleted();
          await db.notesDao.mergeServerNote(serverRaw: _herons);
          await finishedIn(note);
          var row = (await db.select(db.notes).get()).single;
          check(row.id).equals('herons');
          check(row.isConflictCopy).isFalse();

          await deletedHere();
          await finishedIn(note);
          check(await db.select(db.notes).get()).isEmpty();
        },
      );

      test('stays hidden, as before, once twenty more notes went', () async {
        final kept = NotesDao.goneElsewhereKept;
        for (var i = 0; i <= kept; i++) {
          await db.notesDao.mergeServerNote(
            serverRaw: {..._herons, 'id': 'note-$i'},
          );
          await db.notesDao.letGoneNoteGo('note-$i');
        }
        final oldest = await finishedIn(note.copyWith(id: 'note-0'));
        check(oldest.pending).length.equals(1);
        check(told).deepEquals([NoteAudioNotice.uploadFailed]);
        check((await db.select(db.notes).get()).map((row) => row.id))
            .deepEquals(['herons']);

        await finishedIn(note.copyWith(id: 'note-1'));
        check(told.last).equals(NoteAudioNotice.recordingSaved);
        check(await db.select(db.notes).get()).length.equals(2);
      });
    });

    test('leaves a copy for an account whose id has a space at its '
        'end', () async {
      container.read(_signedIn.notifier).use(_user.copyWith(id: 'user-1 '));
      await recordedIn(Note.fromJson(_herons));
      await checkForDeleted();
      await foundInTheCopy();
    });
  });
}

final _herons = <String, dynamic>{
  'id': 'herons',
  'user_id': _user.id,
  'title': 'Herons',
  'data': {
    'content': {'json': null, 'html': '', 'md': 'One'},
  },
  'created_at': 1,
  'updated_at': 1,
};

/// The name the store gives the folder of a server, an account or a note.
String _hash(String id) => sha256.convert(utf8.encode(id)).toString();

/// The store, with a hold where the check has asked.
class _Store extends NoteAudioUploadStore {
  _Store(Directory root)
    : super(
        applicationSupportDirectory: () async => root,
        temporaryDirectory: () async => root,
      );

  bool fails = false;
  Future<void> Function()? asked;

  /// Runs once an editor has begun to look for its recordings.
  Future<void> Function()? loading;

  @override
  Future<List<PendingNoteAudioUpload>> loadForAccount({
    required String serverId,
    String accountId = '',
  }) async {
    await loading?.call();
    return super.loadForAccount(serverId: serverId, accountId: accountId);
  }

  @override
  Future<bool> anyFiledUnder(
    Iterable<String> noteIds, {
    required String serverId,
    required String accountId,
  }) async {
    if (fails) throw const FileSystemException('unreadable');
    final waits = await super.anyFiledUnder(
      noteIds,
      serverId: serverId,
      accountId: accountId,
    );
    await asked?.call();
    return waits;
  }
}

/// A server that cannot be reached, but for an upload that [uploading] lets
/// through.
final class _Away implements HttpClientAdapter {
  Future<bool> Function()? uploading;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final uploading = this.uploading;
    if (uploading != null &&
        options.method == 'POST' &&
        options.path.startsWith('/api/v1/files')) {
      this.uploading = null;
      await requestStream?.drain<void>();
      if (await uploading()) {
        return ResponseBody.fromString(
          jsonEncode({'id': 'file-1'}),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
      }
    }
    throw const SocketException('No route to host');
  }

  @override
  void close({bool force = false}) {}
}
