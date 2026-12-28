@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show
        ConnectivityStatus,
        ConnectivityStatusNotifier,
        connectivityStatusProvider,
        isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:dio/dio.dart'
    show CancelToken, DioException, Headers, RequestOptions, Response;
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// A recording made in a note that the server refuses.
void main() {
  test('a refused recording is not sent again and again while its note is '
      'open', () async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
    var api = _RefusingApi();
    addTearDown(() => api.dispose());
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        notesListProvider.overrideWith(_NoNotes.new),
        apiServiceProvider.overrideWith((ref) => api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(_ren),
        ..._signedIn,
        connectivityStatusProvider.overrideWith(_Connectivity.new),
        isOnlineProvider.overrideWithValue(true),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => throw StateError('offline'),
        ),
      ],
    );
    addTearDown(container.dispose);
    await db
        .into(db.notes)
        .insert(
          serverToNoteRow(<String, dynamic>{
            'id': 'kiln-log',
            'title': 'Kiln log',
            'data': <String, dynamic>{
              'content': <String, dynamic>{'md': 'Cone 6'},
            },
            'created_at': 1,
            'updated_at': 1,
          }).copyWith(dirtyData: const Value(true)),
        );
    final dir = await Directory.systemTemp.createTemp('conduit-notes-rec-');
    addTearDown(() => dir.delete(recursive: true));
    final events = EventBus();
    final changes = StreamController<void>.broadcast();
    addTearDown(changes.close);
    events.attach('window', (_) => changes.add(null));
    final notes = NotesService(
      container,
      events: events,
      paths: TestPaths(dir),
    );
    addTearDown(notes.close);

    /// What the note's window shows after [act], once the recording failed (or
    /// was sent too often): it lists the recordings again at each change.
    Future<NoteRecordingDto> shownAfter(Future<void> Function() act) async {
      final shown = Completer<NoteRecordingDto>();
      final listed = Completer<void>();
      api.answer = listed.future;
      final window = changes.stream.listen((_) async {
        final now = (await notes.recordings('kiln-log')).recordings.single;
        // Refused only once the window has read the list meanwhile.
        if (api.sent > 0 && !listed.isCompleted) listed.complete();
        if (shown.isCompleted) return;
        if (api.sent > 5 || now.state == NoteRecordingState.failed) {
          shown.complete(now);
        }
      });
      await act();
      final last = await shown.future;
      await window.cancel();
      return last;
    }

    final take = File('${dir.path}/take.m4a')..writeAsBytesSync([0, 1, 2]);
    await notes.recordings('kiln-log');
    final refused = await shownAfter(
      () => notes.addRecording(
        NoteRecordingAdd(noteId: 'kiln-log', path: take.path),
      ),
    );
    expect(api.sent, 1);
    expect(refused.state, NoteRecordingState.failed);
    expect(refused.needsHttps, isFalse);

    // Retry sends it once more.
    final id = (await notes.recordings('kiln-log')).recordings.single.id;
    await shownAfter(
      () => notes.retryRecording(NoteRecordingRef(noteId: 'kiln-log', id: id)),
    );
    expect(api.sent, 2);

    // So does the first listing over another connection to the server, or
    // coming online after it. This one sends files on to https.
    api.dispose();
    api = _RefusingApi(httpsOnly: true);
    container.invalidate(apiServiceProvider);
    final connectivity = container.read(connectivityStatusProvider.notifier);
    connectivity.state = ConnectivityStatus.offline;
    await notes.recordings('kiln-log');
    expect(api.sent, 0);
    final sentOn = await shownAfter(() async {
      connectivity.state = ConnectivityStatus.online;
      await notes.recordings('kiln-log');
    });
    expect(api.sent, 1);
    expect(sentOn.needsHttps, isTrue);
  });
}

final class _NoNotes extends NotesList {
  @override
  Future<List<Note>> build() async => const [];
}

final class _Connectivity extends ConnectivityStatusNotifier {
  @override
  ConnectivityStatus build() => ConnectivityStatus.online;
}

/// A server that finds each file too large or, [httpsOnly], sends it on to its
/// https address.
final class _RefusingApi extends ApiService {
  _RefusingApi({this.httpsOnly = false})
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'Studio server',
          url: 'https://studio.invalid',
        ),
        workerManager: WorkerManager(),
      );

  final bool httpsOnly;

  /// How often a file was sent.
  int sent = 0;

  /// The refusal comes once this is there.
  Future<void>? answer;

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
    await answer;
    final options = RequestOptions(path: 'http://studio.example/api/v1/files/');
    final status = httpsOnly ? 301 : 413;
    throw DioException.badResponse(
      statusCode: status,
      requestOptions: options,
      response: Response<void>(
        requestOptions: options,
        statusCode: status,
        headers: Headers.fromMap({
          if (httpsOnly) 'location': ['https://studio.example/api/v1/files/'],
        }),
      ),
    );
  }
}

const _ren = User(
  id: 'user-ren',
  username: 'ren',
  email: 'ren@example.com',
  name: 'Ren',
  role: 'user',
);

/// The account in charge and its session, for services the account scope
/// checks, without the core's storage behind them.
final _session = Object();
final _signedIn = <Override>[
  primaryAccountProvider.overrideWith(
    (ref) => const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'server-a'),
  ),
  openWebUiAuthSessionEpochProvider.overrideWith((ref) => _session),
];
