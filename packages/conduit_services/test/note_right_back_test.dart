@TestOn('vm')
library;

import 'dart:async';
import 'dart:io' show SocketException;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/request_completion_runner_provider.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ren = User(
  id: FakeOpenWebUiServer.userId,
  username: 'Ren',
  email: 'ren@example.test',
  role: 'user',
);

final class _NoNotes extends NotesList {
  @override
  Future<List<Note>> build() async => const [];
}

/// Holds each read of a note while [hold] is set.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  Completer<void>? hold;
  int asked = 0;

  /// Whether the server can't be reached.
  bool away = false;

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    asked++;
    await hold?.future;
    if (away) throw const SocketException('not reached');
    return super.getNoteRaw(id);
  }
}

final class _NoChats implements RequestCompletionRunner {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _user = NotifierProvider<_SignedIn, User>(_SignedIn.new);

final class _SignedIn extends Notifier<User> {
  @override
  User build() => _ren;

  void to(User user) => state = user;
}

typedef _Refused = ({
  NotesService notes,
  FakeOpenWebUiServer server,
  _Client client,
  SyncEngine engine,
  ProviderContainer container,
});

const _minute = Duration(minutes: 1);

void main() {
  late AppDatabase db;

  setUp(() {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(() {
      PreferencesStore.debugReset();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned;
    });
  });

  /// Rae's note [id], shared with Ren.
  void share(FakeOpenWebUiServer server, String id, {required bool write}) =>
      server.seedNote(
        id: id,
        title: id,
        data: {
          'content': {'md': 'Two ropes'},
        },
        createdAt: 1,
        updatedAt: 1,
        extra: {'user_id': 'rae', 'write_access': write},
      );

  String there(FakeOpenWebUiServer server, String id) =>
      ((server.getNoteById(id)!['data'] as Map)['content'] as Map)['md']
          as String;

  /// On fake time, with words in both notes refused as the right had gone.
  void onRefused(String name, Future<void> Function(_Refused) body) =>
      test(name, () {
        fakeAsync((async) {
          Object? failed;
          var done = false;
          unawaited(() async {
            db = AppDatabase(NativeDatabase.memory());
            final server = FakeOpenWebUiServer();
            final client = _Client(server);
            final container = ProviderContainer(
              retry: (_, _) => null,
              overrides: [
                ...openWebUiStorageOpenOverrides(database: db),
                notesListProvider.overrideWith(_NoNotes.new),
                apiServiceProvider.overrideWithValue(null),
                syncApiClientProvider.overrideWithValue(client),
                requestCompletionRunnerProvider.overrideWithValue(_NoChats()),
                socketServiceProvider.overrideWithValue(null),
                legacyConversationCachePurgerProvider.overrideWith(
                  (ref) => () async {},
                ),
                isAuthenticatedProvider2.overrideWithValue(true),
                reviewerModeProvider.overrideWithValue(false),
                currentUserProvider2.overrideWith((ref) => ref.watch(_user)),
                isOnlineProvider.overrideWithValue(true),
                workspaceCapabilitiesProvider.overrideWith(
                  (ref) async => throw StateError('offline'),
                ),
              ],
            );
            final notes = NotesService(container);
            try {
              await PreferencesStore.put(
                PreferenceKeys.activeServerId,
                'server-a',
              );
              container.listen(syncEngineProvider, (_, _) {});
              final engine = container.read(syncEngineProvider.notifier);
              for (final id in ['ropes', 'lamps']) {
                share(server, id, write: true);
                await db
                    .into(db.notes)
                    .insert(serverToNoteRow(server.getNoteById(id)!));
                share(server, id, write: false);
                await notes.save(
                  NoteSave(id: id, title: id, markdown: 'Three $id'),
                );
              }
              await Future<void>.delayed(const Duration(seconds: 1));
              check(await db.notesDao.heldNotes(_ren.id).get()).length
                  .equals(2);
              await body((
                notes: notes,
                server: server,
                client: client,
                engine: engine,
                container: container,
              ));
            } catch (error, stack) {
              failed = '$error\n$stack';
            } finally {
              await notes.close();
              container.dispose();
              await db.close();
              done = true;
            }
          }());
          async.elapse(const Duration(hours: 1));
          if (failed != null) fail('$failed');
          check(done).isTrue();
        });
      });

  onRefused('words refused in a note go out as it is opened once the right is '
      'back', (it) async {
    share(it.server, 'ropes', write: true);
    final opened = (await it.notes.get('ropes'))!;
    check(opened.markdown).equals('Three ropes');
    check(opened.summary.canEdit).isFalse();
    await Future<void>.delayed(const Duration(seconds: 1));
    check(there(it.server, 'ropes')).equals('Three ropes');
    check((await it.notes.get('ropes'))!.summary.canEdit).isTrue();
  });

  onRefused('with nothing opened since, they go within a minute, each once '
      'its right is back, and after reads that failed', (it) async {
    it.client.away = true;
    await Future<void>.delayed(_minute * 3);
    it.client.away = false;
    share(it.server, 'ropes', write: true);
    await Future<void>.delayed(_minute);
    check(there(it.server, 'ropes')).equals('Three ropes');
    check(there(it.server, 'lamps')).equals('Two ropes');

    share(it.server, 'lamps', write: true);
    await Future<void>.delayed(_minute);
    check(there(it.server, 'lamps')).equals('Three lamps');

    final reads = it.client.noteFetchStarts.length;
    await Future<void>.delayed(_minute * 5);
    check(it.client.noteFetchStarts.length).equals(reads);
  });

  onRefused('they go out as it is opened also when nobody knows whether it may '
      'be edited', (it) async {
    await db.notesDao.forgetWriteAccess('ropes');
    share(it.server, 'ropes', write: true);
    await it.notes.get('ropes');
    await Future<void>.delayed(const Duration(seconds: 1));
    check(there(it.server, 'ropes')).equals('Three ropes');
  });

  onRefused('another account asks for its own notes, though the one before is '
      'still asking', (it) async {
    await db.notesDao.storeNoteAccessProjection('lamps', readerId: 'bo');
    final hold = it.client.hold = Completer();
    final reads = it.client.asked;
    final first = it.engine.askForHeldNotes();
    await Future<void>.delayed(const Duration(seconds: 1));
    check(it.client.asked - reads).equals(1);

    it.container
        .read(_user.notifier)
        .to(
          const User(
            id: 'bo',
            username: 'Bo',
            email: 'bo@example.test',
            role: 'user',
          ),
        );
    final second = it.engine.askForHeldNotes();
    check(identical(it.engine.askForHeldNotes(), second)).isTrue();
    await Future<void>.delayed(const Duration(seconds: 1));
    check(it.client.asked - reads).equals(2);
    hold.complete();
    await (first, second).wait;
  });

  onRefused('a closed service asks for nothing more', (it) async {
    await it.notes.close();
    final asked = it.client.asked;
    for (final write in [true, false]) {
      for (final id in ['ropes', 'lamps']) {
        await db.notesDao.storeNoteAccessProjection(id, writeAccess: write);
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    check(await db.notesDao.heldNotes(_ren.id).get()).length.equals(2);
    await Future<void>.delayed(_minute * 3);
    check(it.client.asked).equals(asked);
  });

  onRefused('opening notes while the right is asked for asks no more', (
    it,
  ) async {
    it.client.hold = Completer();
    final reads = it.client.asked;
    for (final id in ['ropes', 'lamps', 'ropes', 'lamps']) {
      await it.notes.get(id);
    }
    it.client.hold!.complete();
    await Future<void>.delayed(const Duration(seconds: 1));
    check(it.client.asked - reads).equals(2);
  });

  onRefused('a sync does not wait for the reads that ask for the right', (
    it,
  ) async {
    await db.syncMetaDao.setNotesPullWatermark(1 << 60);
    it.client.hold = Completer();
    await it.engine
        .requestPull(reason: 'test')
        .timeout(const Duration(seconds: 30));
    it.client.hold!.complete();
  });
}
