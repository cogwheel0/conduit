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
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'note_not_read.dart';

/// A note's recordings are listed while one of them is on its way to a server
/// that will refuse it.
void main() {
  late AppDatabase db;
  late Directory root;
  late _Server server;
  late _Store store;
  late ProviderContainer container;
  late NoteAttachmentsController controller;
  late StreamController<void> changed;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('conduit-note-on-its-way-');
    db = AppDatabase(NativeDatabase.memory());
    final row = serverToNoteRow(<String, dynamic>{
      'id': 'kiln-log',
      'title': 'Kiln log',
      'data': <String, dynamic>{
        'content': <String, dynamic>{'md': 'Cone 6'},
      },
      'created_at': 1,
      'updated_at': 1,
    });
    await db.into(db.notes).insert(row);
    final stored = await db.notesDao.getNote('kiln-log');
    final note = Note.fromJson(noteRowToServer(stored!));
    server = _Server();
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWith((ref) => server),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'user-ren',
            username: 'ren',
            email: 'ren@example.com',
            role: 'user',
          ),
        ),
        connectivityStatusProvider.overrideWith(_Online.new),
      ],
    );
    store = _Store(root);
    changed = StreamController<void>.broadcast();
    controller = NoteAttachmentsController(
      container: container,
      store: store,
      noteId: 'kiln-log',
      currentNote: () => note,
      resolvedTitle: () => note.title,
      onNoteUpdated: (_) {},
      onChanged: () => changed.add(null),
      onNotice: (_) {},
    )..start();
  });

  tearDown(() async {
    await controller.close();
    await changed.close();
    container.dispose();
    await db.close();
    await root.delete(recursive: true);
  });

  /// Once nothing is being sent and nothing waits to be.
  Future<void> idle() async {
    while (controller.isUploading) {
      await changed.stream.first;
    }
  }

  /// Keeps a recording, and returns once it is on its way to [server].
  Future<String> onItsWay() async {
    final take = File('${root.path}/take.m4a')..writeAsBytesSync([0, 1, 2]);
    final arrived = server.arrived.future;
    await controller.stage(take);
    await arrived;
    return controller.pending.single.id;
  }

  for (final retryFailed in [false, true]) {
    test('one on its way is not sent again for a list read meanwhile, '
        '${retryFailed ? 'failed ones' : 'or not'} asked for', () async {
      await onItsWay();
      await controller.loadPending(retryFailed: retryFailed);
      await controller.loadPending(retryFailed: retryFailed);
      server.answer.complete();
      await idle();
      check(server.sent).equals(1);
      check(controller.pending.single.status)
          .equals(NoteAudioUploadStatus.failed);
    });
  }

  test('nor for one read as its failure is told but not yet written', () async {
    await onItsWay();
    final writing = store.writingFailure = Completer<void>();
    final told = changed.stream.firstWhere(
      (_) => controller.pending.single.status == NoteAudioUploadStatus.failed,
    );
    server.answer.complete();
    await told;

    // It finds the recording as being sent, and is done only once it is not.
    final reading = store.reading = Completer<void>();
    final found = store.found.future;
    final listed = controller.loadPending(retryFailed: false);
    await found;
    writing.complete();
    await idle();
    reading.complete();
    await listed;
    await idle();
    check(server.sent).equals(1);
    check(controller.pending.single.status)
        .equals(NoteAudioUploadStatus.failed);
  });

  test('Try Again while it is on its way counts once', () async {
    final id = await onItsWay();
    final again = controller.retry(ids: [id]);
    await controller.retry(ids: [id]);
    await controller.loadPending(retryFailed: false);
    server.answer.complete();
    await again;
    await idle();
    check(server.sent).equals(2);
  });

  test('one on its way to the server as it was connected before is sent over '
      'the new connection', () async {
    await onItsWay();
    final before = server;
    server = _Server()..answer.complete();
    container.invalidate(apiServiceProvider);
    await controller.loadPending();
    before.answer.complete();
    await idle();
    check(before.sent).equals(1);
    check(server.sent).equals(1);
  });
}

final class _Online extends ConnectivityStatusNotifier {
  @override
  ConnectivityStatus build() => ConnectivityStatus.online;
}

/// Refuses each file as too large, once [answer] is there.
final class _Server extends ApiService with NoteNotRead {
  _Server()
    : super(
        serverConfig: const ServerConfig(
          id: 'studio',
          name: 'Studio',
          url: 'https://studio.invalid',
        ),
        workerManager: WorkerManager(),
      );

  final arrived = Completer<void>();
  final answer = Completer<void>();
  int sent = 0;

  @override
  Future<List<FileInfo>?> searchFilesForSession({
    String? query,
    String? contentType,
    int? limit,
    int? offset,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => const [];

  @override
  Future<String> uploadFile(
    String filePath,
    String fileName, {
    String? contentType,
    Map<String, dynamic>? metadata,
    CancelToken? cancelToken,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    sent++;
    if (!arrived.isCompleted) arrived.complete();
    await answer.future;
    final options = RequestOptions(path: '/api/v1/files/');
    throw DioException.badResponse(
      statusCode: 413,
      requestOptions: options,
      response: Response<void>(requestOptions: options, statusCode: 413),
    );
  }
}

final class _Store extends NoteAudioUploadStore {
  _Store(Directory root)
    : super(
        applicationSupportDirectory: () async => root,
        temporaryDirectory: () async => root,
      );

  /// While set, a failure is written once it completes.
  Completer<void>? writingFailure;

  /// While set, what a list read [found] is handed on once it completes.
  Completer<void>? reading;
  final found = Completer<void>();

  @override
  Future<bool> save(PendingNoteAudioUpload item) async {
    if (item.status == NoteAudioUploadStatus.failed) {
      await writingFailure?.future;
    }
    return super.save(item);
  }

  @override
  Future<List<PendingNoteAudioUpload>> loadForNote({
    required String serverId,
    String accountId = '',
    required String noteId,
    Iterable<PendingNoteAudioUpload> known = const [],
  }) async {
    final items = await super.loadForNote(
      serverId: serverId,
      accountId: accountId,
      noteId: noteId,
      known: known,
    );
    if (reading case final reading?) {
      if (!found.isCompleted) found.complete();
      await reading.future;
    }
    return items;
  }
}
