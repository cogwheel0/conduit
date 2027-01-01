@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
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
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

const _a = 'server-a';
const _b = 'server-b';
const _note = 'kiln-log';

final class _NoNotes extends NotesList {
  @override
  Future<List<Note>> build() async => const [];
}

final class _Settled extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}

  @override
  Future<void> get settled async {}
}

/// Who has each account, moved by the test.
final class _Holder extends ActiveAccountHolder {
  int person = 0;

  @override
  int build() => 0;

  @override
  int of(String? account) => person;
}

/// One note, shared between two accounts, each with its own copy here.
void main() {
  late Map<String, AppDatabase> databases;
  late ProviderContainer container;
  late NotesService notes;
  late Directory dir;
  late _Holder holder;

  setUp(() async {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    databases = {
      for (final account in [_a, _b])
        account: AppDatabase(NativeDatabase.memory()),
    };
    String active() =>
        PreferencesStore.getString(PreferenceKeys.activeServerId)!;
    await PreferencesStore.put(PreferenceKeys.activeServerId, _a);
    for (final MapEntry(key: account, value: db) in databases.entries) {
      await db
          .into(db.notes)
          .insert(
            serverToNoteRow({
              'id': _note,
              'title': 'Kiln log',
              'data': {
                'content': {'md': 'Cone 6 of $account'},
                'files': [
                  {'id': 'chart', 'name': 'chart.pdf'},
                ],
              },
              'created_at': 1,
              'updated_at': 1,
            }).copyWith(dirtyData: const Value(true)),
          );
    }
    final workers = WorkerManager();
    holder = _Holder();
    container = ProviderContainer(
      overrides: [
        openWebUiAccountStorageIsolationProvider.overrideWith(_Settled.new),
        activeAccountHolderProvider.overrideWith(() => holder),
        appDatabaseProvider.overrideWith((ref) => databases[active()]),
        notesListProvider.overrideWith(_NoNotes.new),
        apiServiceProvider.overrideWith(
          (ref) => ApiService(
            serverConfig: ServerConfig(
              id: active(),
              name: 'Studio',
              url: 'https://studio.invalid',
            ),
            workerManager: workers,
          ),
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWith(
          (ref) => User(
            id: 'user-of-${active()}',
            username: 'ren',
            email: 'ren@example.com',
            role: 'user',
          ),
        ),
        isOnlineProvider.overrideWithValue(false),
        primaryAccountProvider.overrideWith(
          (ref) => PrimaryAccountRef(PrimaryAccountKind.openWebUi, active()),
        ),
        // Another one with each account, as the app signs out in between.
        openWebUiAuthSessionEpochProvider.overrideWith((ref) {
          ref.watch(currentUserProvider2.select((user) => user?.id));
          return Object();
        }),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => throw StateError('offline'),
        ),
      ],
    );
    dir = await Directory.systemTemp.createTemp('conduit-notes-rec-');
    notes = NotesService(container, paths: TestPaths(dir));
    addTearDown(() async {
      await notes.close();
      container.dispose();
      for (final db in databases.values) {
        await db.close();
      }
      await dir.delete(recursive: true);
      PreferencesStore.debugReset();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned;
    });
  });

  Future<void> to(String account) async {
    await PreferencesStore.put(PreferenceKeys.activeServerId, account);
    container
      ..invalidate(appDatabaseProvider)
      ..invalidate(apiServiceProvider)
      ..invalidate(currentUserProvider2)
      ..invalidate(primaryAccountProvider);
    await pumpEventQueue();
  }

  File audio() => File('${dir.path}/take.m4a');
  File take() => audio()..writeAsBytesSync([1, 2, 3]);

  Future<Map<String, Object?>> stored(String account) async {
    final row = await databases[account]!.notesDao.getNote(_note);
    return {'title': row!.title, 'data': row.data};
  }

  const typed = [
    {'insert': 'Cone 7\n'},
  ];

  /// Every request about the note that a pane of [account] makes; what each
  /// needs is there.
  Map<String, Future<Object?> Function(String? account)> requests() => {
    'addRecording': (account) => notes.addRecording(
      NoteRecordingAdd(noteId: _note, path: take().path, accountId: account),
    ),
    'recordings': (account) => notes.recordings(_note, from: account),
    'retryRecording': (account) => notes.retryRecording(
      NoteRecordingRef(noteId: _note, id: 'none', accountId: account),
    ),
    'removeRecording': (account) => notes.removeRecording(
      NoteRecordingRef(noteId: _note, id: 'none', accountId: account),
    ),
    'attach': (account) => notes.attach(
      NoteAttach(
        noteId: _note,
        file: const NoteFile(id: 'glaze', name: 'glaze.pdf'),
        accountId: account,
      ),
    ),
    'detach': (account) => notes.detach(
      NoteDetach(noteId: _note, fileId: 'chart', accountId: account),
    ),
    'save': (account) => notes.save(
      NoteSave(id: _note, title: 'Kiln', ops: typed, accountId: account),
    ),
    'save as its own note': (account) => notes.save(
      NoteSave(title: 'Mine', ops: typed, draftOf: _note, accountId: account),
    ),
  };

  Future<String?> refusal(Future<Object?> request) async {
    try {
      await request;
      return null;
    } on RpcError catch (e) {
      return e.args['reason'] ?? e.code;
    }
  }

  test('a request that names its account is taken once that one is back, though '
      'another opened the same note since', () async {
    for (final MapEntry(key: name, value: ask) in requests().entries) {
      await to(_a);
      await notes.get(_note);
      await to(_b);
      await notes.get(_note);
      await to(_a);
      check(await refusal(ask(null)), because: name).equals('account');
      check(await refusal(ask(_a)), because: name).isNull();
    }
    // Kept for its own account, and for no other.
    check((await notes.recordings(_note, from: _a)).recordings).length.equals(1);
    await to(_b);
    check((await notes.recordings(_note, from: _b)).recordings).isEmpty();
  });

  test('a request that names another account than the one in charge touches '
      'nothing, whoever opened the note last', () async {
    for (final seen in [false, true]) {
      await to(_b);
      if (seen) await notes.get(_note);
      final before = await stored(_b);
      final all = {
        ...requests(),
        'discardDraft': (String? account) =>
            notes.discardDraft(_note, from: account),
        'delete': (String? account) => notes.delete(_note, from: account),
        'get': (String? account) => notes.get(_note, from: account),
      };
      for (final MapEntry(key: name, value: ask) in all.entries) {
        check(await refusal(ask(_a)), because: '$name, $seen').equals('account');
      }
      check(await stored(_b)).deepEquals(before);
      check(audio().existsSync()).isTrue();
      check((await notes.recordings(_note)).recordings).isEmpty();
    }
  });

  test('a recording that waits plays for its account, whoever opened the note '
      'last', () async {
    await notes.get(_note);
    final kept = await notes.addRecording(
      NoteRecordingAdd(noteId: _note, path: take().path, accountId: _a),
    );
    final id = kept.recordings.single.id;
    await to(_b);
    await notes.get(_note);
    check(
      await refusal(notes.waitingRecording(_note, id, from: _a)),
    ).equals('account');
    await to(_a);
    check(await refusal(notes.waitingRecording(_note, id))).equals('account');
    final played = await notes.waitingRecording(_note, id, from: _a);
    check(played.bytes).deepEquals([1, 2, 3]);
  });

  test('somebody else signed in to the account takes none of it', () async {
    await notes.get(_note);
    holder.person = 1;
    for (final MapEntry(key: name, value: ask) in requests().entries) {
      check(await refusal(ask(_a)), because: name).equals('account');
    }
  });
}
