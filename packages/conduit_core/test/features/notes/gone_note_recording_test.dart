import 'dart:async';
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
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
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

    setUp(() async {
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
      );
      addTearDown(api.dispose);
      container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          apiServiceProvider.overrideWithValue(api),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWith((ref) => ref.watch(_signedIn)),
          connectivityStatusProvider.overrideWith(_Offline.new),
          noteAudioUploadStoreProvider.overrideWith((ref) => store),
          syncApiClientProvider.overrideWithValue(
            FakeSyncApiClient(FakeOpenWebUiServer())..nullNoteIds.add('herons'),
          ),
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

    NoteAttachmentsController editor(Note note) {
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
      return controller;
    }

    Future<File> recorded() =>
        File('${root.path}/reeds.m4a').writeAsBytes(List.filled(4096, 7));

    Future<void> checkForDeleted() async {
      await container.read(syncEngineProvider.notifier).reconcileNow();
      check(await db.notesDao.getNote('herons')).isNull();
    }

    Future<void> foundInTheCopy() async {
      final row = (await db.select(db.notes).get()).single;
      check(row.isConflictCopy).isTrue();
      check(row.data).contains('One');
      final copy = editor(Note.fromJson(noteRowToServer(row)));
      await copy.loadPending();
      check(copy.pending).length.equals(1);
    }

    test('goes whole when no recording waits for it', () async {
      await store.stage(
        source: await recorded(),
        serverId: 'server-1',
        accountId: noteAudioAccountId(_user.id),
        noteId: 'another',
        fileName: 'reeds.m4a',
      );
      await checkForDeleted();
      check(await db.select(db.notes).get()).isEmpty();
    });

    test('leaves a copy with the recording that waits for it', () async {
      await editor(Note.fromJson(_herons)).stage(await recorded());
      await checkForDeleted();
      await foundInTheCopy();
    });

    test('leaves a copy whose recording an editor still open on it can '
        'neither delete nor take along', () async {
      final note = Note.fromJson(_herons);
      final open = editor(note);
      await open.stage(await recorded());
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
      ('the recordings cannot be read', () => store.fails = true),
      (
        'the account is not known',
        () => container.read(_signedIn.notifier).use(null),
      ),
    ]) {
      test('stays while $what, and goes with the next sync that can '
          'tell', () async {
        final engine = container.read(syncEngineProvider.notifier);
        unknown();
        await engine.reconcileNow();
        final row = (await db.select(db.notes).get()).single;
        check(row.id).equals('herons');
        check(row.isConflictCopy).isFalse();
        check(await db.select(db.outboxOps).get()).isEmpty();
        // Else the next sync would leave it for a day.
        check(await db.syncMetaDao.getNotesLastFullReconcileAt()).equals(0);

        store.fails = false;
        container.read(_signedIn.notifier).use(_user);
        await checkForDeleted();
        check(await db.select(db.notes).get()).isEmpty();
        check(await db.syncMetaDao.getNotesLastFullReconcileAt())
            .isGreaterThan(0);
      });
    }

    test(
      'leaves a copy with a recording stored after the check asked',
      () async {
        final open = editor(Note.fromJson(_herons));
        // Asked with nothing there yet: the recording is stored before the note
        // goes, and the editor's look at the note has to wait for that.
        Future<bool>? staged;
        store.asked = () async {
          store.asked = null;
          final file = await recorded();
          final stored = Completer<void>();
          store.stored = stored.complete;
          staged = open.stage(file);
          await stored.future;
        };
        await checkForDeleted();
        check(await staged!).isTrue();
        await foundInTheCopy();
      },
    );

    test(
      'leaves a copy with a recording made in it once it was gone',
      () async {
        final open = editor(Note.fromJson(_herons));
        await open.loadPending();
        await checkForDeleted();
        check(await db.select(db.notes).get()).isEmpty();
        check(await open.stage(await recorded())).isTrue();
        await foundInTheCopy();
      },
    );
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

/// The store, with a hold where the check has asked and where a recording is
/// stored.
class _Store extends NoteAudioUploadStore {
  _Store(Directory root)
    : super(
        applicationSupportDirectory: () async => root,
        temporaryDirectory: () async => root,
      );

  bool fails = false;
  Future<void> Function()? asked;
  void Function()? stored;

  @override
  Future<bool> anyWaitsFor({
    required AppDatabase db,
    required String serverId,
    required String accountId,
    required String noteId,
  }) async {
    if (fails) throw const FileSystemException('unreadable');
    final waits = await super.anyWaitsFor(
      db: db,
      serverId: serverId,
      accountId: accountId,
      noteId: noteId,
    );
    await asked?.call();
    return waits;
  }

  @override
  Future<PendingNoteAudioUpload> stage({
    required File source,
    required String serverId,
    String accountId = '',
    required String noteId,
    required String fileName,
    String? pageId,
  }) async {
    final item = await super.stage(
      source: source,
      serverId: serverId,
      accountId: accountId,
      noteId: noteId,
      fileName: fileName,
      pageId: pageId,
    );
    stored?.call();
    return item;
  }
}
