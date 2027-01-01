@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/paths_port.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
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
import 'package:conduit_services/src/event_bus.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:conduit_services/src/settled.dart';
import 'package:dio/dio.dart'
    show CancelToken, DioException, DioExceptionType, RequestOptions, Response;
import 'package:drift/drift.dart'
    show
        QueryExecutor,
        QueryInterceptor,
        ApplyInterceptor,
        Value,
        driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// The list, settled at once (or once [_listHold] lets it): nothing here
/// reads the server.
final class _NoNotes extends NotesList {
  @override
  Future<List<Note>> build() async {
    await _listHold?.future;
    return const <Note>[];
  }
}

/// Holds the notes list's next read while set.
Completer<void>? _listHold;

final class _Certifying extends OpenWebUiAccountStorageIsolation {
  final ready = Completer<void>();
  final waiting = Completer<void>();

  @override
  void build() {}

  @override
  Future<void> get settled {
    if (!waiting.isCompleted) waiting.complete();
    return ready.future;
  }
}

void main() {
  test(
    'sharing reload only announces a newly resolved or changed flag',
    () async {
      var share = false;
      final container = ProviderContainer(
        overrides: [
          notesListProvider.overrideWith(_NoNotes.new),
          workspaceCapabilitiesProvider.overrideWith(
            (ref) async =>
                share ? WorkspaceCapabilities.all : WorkspaceCapabilities.none,
          ),
        ],
      );
      addTearDown(container.dispose);
      final events = EventBus();
      var changes = 0;
      events.attach('window', (event) {
        if (event.event == ConduitEventSpecs.notesChanged.name) changes++;
      });
      final notes = NotesService(container, events: events);
      addTearDown(notes.close);
      await container.read(notesListProvider.future);
      await container.read(workspaceCapabilitiesProvider.future);
      expect(changes, 2); // Initial list and initial permission.

      Future<void> reload(bool allowed) async {
        share = allowed;
        container.invalidate(workspaceCapabilitiesProvider, asReload: true);
        expect(container.read(workspaceCapabilitiesProvider).isLoading, isTrue);
        await container.read(workspaceCapabilitiesProvider.future);
      }

      await reload(false);
      expect(changes, 2);
      await reload(true);
      expect(changes, 3);
      await reload(true);
      expect(changes, 3);
      await reload(false);
      expect(changes, 4);
    },
  );

  group('an account switch', () {
    late AppDatabase first;
    late AppDatabase second;
    late AppDatabase? active;
    late ProviderContainer container;
    // Holds the account's sharing rights read (`_access`) while set.
    Completer<void>? rights;
    // Told when that read has begun (the read is then waiting on [rights]).
    Completer<void>? rightsAsked;

    setUp(() async {
      // Two accounts, two databases, as the app keeps them.
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      first = AppDatabase(NativeDatabase.memory());
      second = AppDatabase(NativeDatabase.memory());
      active = first;
      rights = null;
      rightsAsked = null;
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
      container = ProviderContainer(
        overrides: [
          openWebUiAccountStorageIsolationProvider.overrideWith(
            _Certifying.new,
          ),
          appDatabaseProvider.overrideWith((ref) => active),
          apiServiceProvider.overrideWithValue(null),
          isOnlineProvider.overrideWithValue(true),
          notesListProvider.overrideWith(_NoNotes.new),
          currentUserProvider2.overrideWithValue(null),
          // Who is in charge, as the account scope reads it; the switches
          // below move the active account's preference.
          ..._signedIn,
          workspaceCapabilitiesProvider.overrideWith((ref) async {
            if (rightsAsked case final asked? when !asked.isCompleted) {
              asked.complete();
            }
            await rights?.future;
            throw StateError('offline');
          }),
        ],
      );
    });

    tearDown(() async {
      container.dispose();
      await first.close();
      await second.close();
      PreferencesStore.debugReset();
    });

    test(
      'a pending delete cannot follow a switch to another account',
      () async {
        final storage = container.read(
          openWebUiAccountStorageIsolationProvider.notifier,
        ) as _Certifying;
        final notes = NotesService(container);
        addTearDown(notes.close);
        final deleting = notes.delete('trail-log');
        await storage.waiting.future;
        await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
        active = second;
        container.invalidate(appDatabaseProvider);
        storage.ready.complete();
        await expectLater(
          deleting,
          throwsA(
            isA<RpcError>().having(
              (error) => error.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          ),
        );
      },
    );

    test('note summaries never split an emoji at the preview limit', () async {
      final notes = NotesService(container);
      addTearDown(notes.close);
      final prefix = 'a' * 198;
      for (final (id, body, expected) in [
        ('fits', '$prefix🌱', '$prefix🌱'),
        ('after', '$prefix🌱b', '$prefix🌱…'),
        ('across', '${prefix}b🌱', '${prefix}b…'),
      ]) {
        await first
            .into(first.notes)
            .insert(
              serverToNoteRow({
                'id': id,
                'title': 'Seedlings',
                'data': {
                  'content': {'md': body},
                },
                'created_at': 1,
                'updated_at': 1,
              }).copyWith(dirtyData: const Value(true)),
            );
        final summary = (await notes.get(id))!.summary;
        expect(summary.preview, expected, reason: id);
      }
    });

    test('keeps a note opened under one account out of the next', () async {
      // An edit of account A's note still waiting for its outbox: opened
      // from this computer's copy.
      await first
          .into(first.notes)
          .insert(
            serverToNoteRow(<String, dynamic>{
              'id': 'trail-log',
              'title': 'Trail log',
              'data': <String, dynamic>{
                'content': <String, dynamic>{'md': 'Ridge at dawn'},
              },
              'created_at': 1,
              'updated_at': 1,
            }).copyWith(dirtyData: const Value(true)),
          );
      final notes = NotesService(container);
      expect((await notes.get('trail-log'))?.summary.title, 'Trail log');

      // Account B becomes active; A's editor saves the note after it.
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
      active = second;
      container.invalidate(appDatabaseProvider);
      await expectLater(
        notes.save(
          const NoteSave(
            id: 'trail-log',
            title: 'Trail log',
            ops: <Map<String, dynamic>>[
              <String, dynamic>{'insert': 'Ridge at dawn, then rain\n'},
            ],
          ),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      expect(await second.select(second.notes).get(), isEmpty);

      // Nor does a recording made for it go to the next account, nor are
      // its recordings listed or taken off there.
      await expectLater(
        notes.addRecording(
          const NoteRecordingAdd(noteId: 'trail-log', path: '/tmp/take.wav'),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      await expectLater(
        notes.recordings('trail-log'),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      await expectLater(
        notes.removeRecording(
          const NoteRecordingRef(noteId: 'trail-log', id: 'take-1'),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      // Nor is a recording still waiting played there.
      await expectLater(
        notes.waitingRecording('trail-log', 'take-1'),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );

      final refused = throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      );
      const typed = <Map<String, dynamic>>[
        <String, dynamic>{'insert': 'Ridge at dawn, then rain\n'},
      ];
      // A rename goes nowhere either.
      await expectLater(
        notes.save(const NoteSave(id: 'trail-log', title: 'Trail log, ridge')),
        refused,
      );
      // Nor does the text into a note of account B's with the same id.
      await second
          .into(second.notes)
          .insert(
            serverToNoteRow(<String, dynamic>{
              'id': 'trail-log',
              'title': 'B log',
              'data': <String, dynamic>{
                'content': <String, dynamic>{'md': 'B text'},
              },
              'created_at': 1,
              'updated_at': 1,
            }),
          );
      await expectLater(
        notes.save(
          const NoteSave(id: 'trail-log', title: 'Trail log', ops: typed),
        ),
        refused,
      );
      // Nor a file, put on it or taken off.
      await expectLater(
        notes.attach(
          const NoteAttach(
            noteId: 'trail-log',
            file: NoteFile(id: 'f1', name: 'ridge.pdf'),
          ),
        ),
        refused,
      );
      await expectLater(
        notes.detach(const NoteDetach(noteId: 'trail-log', fileId: 'f1')),
        refused,
      );
      final kept = await second.notesDao.getNote('trail-log');
      expect(kept?.title, 'B log');
      expect(kept?.data, contains('B text'));
      // Nor, with no database at all, through the core's updater.
      active = null;
      container.invalidate(appDatabaseProvider);
      await expectLater(
        notes.save(
          const NoteSave(id: 'trail-log', title: 'Trail log', ops: typed),
        ),
        refused,
      );
    });

    test('refuses a save or new note meant for another account', () async {
      await first
          .into(first.notes)
          .insert(
            serverToNoteRow(<String, dynamic>{
              'id': 'tide-table',
              'title': 'Tide table',
              'data': <String, dynamic>{
                'content': <String, dynamic>{'md': 'Low at noon'},
              },
              'created_at': 1,
              'updated_at': 1,
            }).copyWith(dirtyData: const Value(true)),
          );
      final notes = NotesService(container);
      expect((await notes.get('tide-table'))?.summary.title, 'Tide table');
      final refused = throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      );
      const typed = <Map<String, dynamic>>[
        <String, dynamic>{'insert': 'Low at one\n'},
      ];
      // The editor's account is B; conduitd is on A.
      await expectLater(
        notes.save(
          const NoteSave(
            id: 'tide-table',
            title: 'Tide table',
            ops: typed,
            accountId: 'server-b',
          ),
        ),
        refused,
      );
      await expectLater(
        notes.save(
          const NoteSave(
            title: 'Tide table, mine',
            ops: typed,
            accountId: 'server-b',
          ),
        ),
        refused,
      );
      final rows = await first.select(first.notes).get();
      expect(rows.map((r) => r.id), <String>['tide-table']);
      expect(rows.single.data, contains('Low at noon'));
    });

    test(
      'refuses a note read under one account once another is active',
      () async {
        await first
            .into(first.notes)
            .insert(
              serverToNoteRow(<String, dynamic>{
                'id': 'ridge-notes',
                'title': 'Ridge notes',
                'data': <String, dynamic>{
                  'content': <String, dynamic>{'md': 'Cairns'},
                },
                'created_at': 1,
                'updated_at': 1,
              }).copyWith(dirtyData: const Value(true)),
            );
        final notes = NotesService(container);
        // The read waits on the account's rights; account B becomes active
        // meanwhile.
        rights = Completer<void>();
        rightsAsked = Completer<void>();
        container.invalidate(workspaceCapabilitiesProvider);
        final reading = notes.get('ridge-notes');
        await rightsAsked!.future;
        await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
        active = second;
        container.invalidate(appDatabaseProvider);
        rights!.complete();
        await expectLater(
          reading,
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          ),
        );

        // Save as My Own Note begun under A: made under no other account.
        await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
        active = first;
        container.invalidate(appDatabaseProvider);
        rights = Completer<void>();
        rightsAsked = Completer<void>();
        container.invalidate(workspaceCapabilitiesProvider);
        final making = notes.save(
          const NoteSave(
            title: 'Ridge notes, mine',
            ops: <Map<String, dynamic>>[
              <String, dynamic>{'insert': 'Cairns\n'},
            ],
          ),
        );
        await rightsAsked!.future;
        await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
        active = second;
        container.invalidate(appDatabaseProvider);
        rights!.complete();
        await expectLater(
          making,
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          ),
        );
        expect(await second.select(second.notes).get(), isEmpty);
      },
    );

    test('a file attached as the account changes answers nobody', () async {
      await first
          .into(first.notes)
          .insert(
            serverToNoteRow(<String, dynamic>{
              'id': 'ridge-notes',
              'title': 'Ridge notes',
              'data': <String, dynamic>{
                'content': <String, dynamic>{'md': 'Cairns'},
              },
              'created_at': 1,
              'updated_at': 1,
            }),
          );
      final notes = NotesService(container);
      final refused = throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      );
      const file = NoteFile(id: 'f1', name: 'ridge.pdf');
      for (final change in [
        () => notes.attach(const NoteAttach(noteId: 'ridge-notes', file: file)),
        () =>
            notes.detach(const NoteDetach(noteId: 'ridge-notes', fileId: 'f1')),
      ]) {
        await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
        active = first;
        container.invalidate(appDatabaseProvider);
        rights = Completer<void>();
        rightsAsked = Completer<void>();
        container.invalidate(workspaceCapabilitiesProvider);
        final changing = change();
        await rightsAsked!.future;
        await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
        active = second;
        container.invalidate(appDatabaseProvider);
        final said = expectLater(changing, refused);
        rights!.complete();
        await said;
      }
    });

    test('no file is attached to or taken off a note that may only be '
        'read', () async {
      await first
          .into(first.notes)
          .insert(
            serverToNoteRow(<String, dynamic>{
              'id': 'ridge-notes',
              'user_id': 'someone-else',
              'title': 'Ridge notes',
              'data': <String, dynamic>{
                'content': <String, dynamic>{'md': 'Cairns'},
                'files': <Object>[
                  <String, dynamic>{'id': 'f0', 'type': 'file'},
                ],
              },
              'write_access': false,
              'created_at': 1,
              'updated_at': 1,
            }),
          );
      final notes = NotesService(container);
      final refused = throwsA(
        isA<RpcError>().having((e) => e.args, 'args', {'reason': 'readOnly'}),
      );
      const file = NoteFile(id: 'f1', name: 'ridge.pdf');
      await expectLater(
        notes.attach(const NoteAttach(noteId: 'ridge-notes', file: file)),
        refused,
      );
      await expectLater(
        notes.detach(const NoteDetach(noteId: 'ridge-notes', fileId: 'f0')),
        refused,
      );
      final row = await first.notesDao.getNote('ridge-notes');
      expect(row?.dirtyData, isFalse);
      expect(await first.outboxDao.activeForChat('ridge-notes'), isEmpty);
    });

    test('a note comes with the last fill of the moment it was read', () async {
      final gate = _ReadGate();
      final gated = AppDatabase(NativeDatabase.memory().interceptWith(gate));
      addTearDown(gated.close);
      active = gated;
      container.invalidate(appDatabaseProvider);
      Map<String, dynamic> says(String md, int at) => {
        'id': 'trail-log',
        'title': 'Trail log',
        'data': {
          'content': {'md': md},
        },
        'created_at': 1,
        'updated_at': at,
      };
      await gated
          .into(gated.notes)
          .insert(
            serverToNoteRow(says('Ridge at dawn', 1))
                .copyWith(dirtyData: const Value(true)),
          );
      final held = gate.hold(of: 'FROM "notes"', answered: true);
      final asked = NotesService(container).get('trail-log');
      await gate.asked;
      // Another device's text comes in, and this one goes into a copy.
      final merged = gated.notesDao.mergeServerNote(
        serverRaw: says('Rain at dusk', 2),
      );
      await pumpEventQueue();
      held.complete();
      await merged;
      final shown = (await asked)!;
      expect((shown.markdown, shown.conflictFills), ('Ridge at dawn', 0));
      expect((await gated.notesDao.conflictCopyOf('trail-log')).fill, 1);
    });

    test('a read that still looks for the conflict copy as the account '
        'changes answers nobody', () async {
      final gate = _ReadGate();
      final gated = AppDatabase(NativeDatabase.memory().interceptWith(gate));
      addTearDown(gated.close);
      active = gated;
      container.invalidate(appDatabaseProvider);
      await gated
          .into(gated.notes)
          .insert(
            serverToNoteRow(<String, dynamic>{
              'id': 'trail-log',
              'title': 'Trail log',
              'data': <String, dynamic>{
                'content': <String, dynamic>{'md': 'Ridge at dawn'},
              },
              'created_at': 1,
              'updated_at': 1,
            }).copyWith(dirtyData: const Value(true)),
          );
      final notes = NotesService(container);
      expect(await notes.get('trail-log'), isNotNull);
      final held = gate.hold(of: RegExp('conflict_fill|note_conflict_copy:'));
      final asked = notes.get('trail-log');
      final refused = expectLater(
        asked,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      await gate.asked;
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
      active = second;
      container.invalidate(appDatabaseProvider);
      held.complete();
      await refused;
    });

    test('writes no save begun under one account into the next one\'s note '
        'of the same id, even once that account has read it', () async {
      Future<void> seed(AppDatabase db, String md) => db
          .into(db.notes)
          .insert(
            serverToNoteRow(<String, dynamic>{
              'id': 'trail-log',
              'title': 'Trail log',
              'data': <String, dynamic>{
                'content': <String, dynamic>{'md': md},
              },
              'created_at': 1,
              'updated_at': 1,
            }).copyWith(dirtyData: const Value(true)),
          );
      await seed(first, 'Ridge at dawn');
      await seed(second, 'B text');
      final notes = NotesService(container);
      expect((await notes.get('trail-log'))?.summary.title, 'Trail log');

      // A's editor saves (naming no account); the save waits for the list.
      _listHold = Completer<void>();
      addTearDown(() => _listHold = null);
      container.invalidate(notesListProvider);
      final saving = notes.save(
        const NoteSave(
          id: 'trail-log',
          title: 'Trail log',
          ops: <Map<String, dynamic>>[
            <String, dynamic>{'insert': 'Ridge at dawn, then rain\n'},
          ],
        ),
      );
      final refused = expectLater(
        saving,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      final held = _listHold!;

      // B becomes active and reads its own note of the same id.
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
      active = second;
      container.invalidate(appDatabaseProvider);
      expect((await notes.get('trail-log'))?.summary.title, 'Trail log');

      held.complete();
      await refused;
      final kept = await second.notesDao.getNote('trail-log');
      expect(kept?.data, contains('B text'));
      expect(kept?.data, isNot(contains('then rain')));
    });

    test('a recordings request still reading its note when shutdown begins '
        'gets no recorder', () async {
      final gate = _ReadGate();
      final gated = AppDatabase(NativeDatabase.memory().interceptWith(gate));
      addTearDown(gated.close);
      active = gated;
      container.invalidate(appDatabaseProvider);
      final dir = await Directory.systemTemp.createTemp('conduit-notes-rec-');
      addTearDown(() => dir.delete(recursive: true));
      final notes = NotesService(container, paths: TestPaths(dir));
      addTearDown(notes.close);
      final release = gate.hold();
      final listing = notes.recordings('kiln-log');
      await gate.asked;
      // Shutdown takes its snapshot of the recorders while the note is read.
      await notes.close();
      release.complete();
      await expectLater(
        listing,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.daemonUnavailable,
          ),
        ),
      );
    });

    test(
      'lists no recording for a request begun under the last account',
      () async {
        // The daemon restarted under an open editor: it never handed this
        // note out. Its recordings are asked for under A; the note read is
        // slow, and B becomes active meanwhile.
        final gate = _ReadGate();
        final gated = AppDatabase(NativeDatabase.memory().interceptWith(gate));
        addTearDown(gated.close);
        active = gated;
        container.invalidate(appDatabaseProvider);
        final dir = await Directory.systemTemp.createTemp('conduit-notes-rec-');
        addTearDown(() => dir.delete(recursive: true));
        final notes = NotesService(container, paths: TestPaths(dir));
        addTearDown(notes.close);
        final release = gate.hold();
        final listing = notes.recordings('kiln-log');
        await gate.asked;
        await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
        active = second;
        container.invalidate(appDatabaseProvider);
        release.complete();
        await expectLater(
          listing,
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.sessionExpired,
            ),
          ),
        );
      },
    );
  });

  test('a recovered note hears of its own recordings', () async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
    final api = _OfflineApi();
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        notesListProvider.overrideWith(_NoNotes.new),
        apiServiceProvider.overrideWith((ref) => api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(_ren),
        ..._signedIn,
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
            'id': 'glaze-tests',
            'title': 'Glaze tests',
            'data': <String, dynamic>{
              'content': <String, dynamic>{'md': 'Celadon, thin'},
            },
            'created_at': 1,
            'updated_at': 1,
          }).copyWith(dirtyData: const Value(true)),
        );
    final dir = await Directory.systemTemp.createTemp('conduit-notes-rec-');
    addTearDown(() => dir.delete(recursive: true));
    final events = EventBus();
    final changed = <String?>[];
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEventSpecs.notesChanged.name) {
        changed.add(envelope.payload['noteId'] as String?);
      }
    });
    final notes = NotesService(
      container,
      events: events,
      paths: TestPaths(dir),
    );
    addTearDown(notes.close);
    expect((await notes.get('glaze-tests'))?.summary.title, 'Glaze tests');
    // The editor's recordings are asked for: the note's recorder is made.
    await notes.removeRecording(
      const NoteRecordingRef(noteId: 'glaze-tests', id: 'take-0'),
    );

    // The note is deleted behind the editor; its next save keeps the text
    // as a new note, and the recorder moves to it.
    await (db.update(db.notes)..where((n) => n.id.equals('glaze-tests'))).write(
      const NotesCompanion(deleted: Value(true)),
    );
    final recovered = await notes.save(
      const NoteSave(
        id: 'glaze-tests',
        title: 'Glaze tests',
        ops: <Map<String, dynamic>>[
          <String, dynamic>{'insert': 'Celadon, thin; shino next\n'},
        ],
      ),
    );
    expect(recovered.recoveredFrom, 'glaze-tests');
    final id = recovered.summary.id;
    expect(id, isNot('glaze-tests'));

    // A recording made in the recovered note: its window is told.
    final take = File('${dir.path}/take.m4a')..writeAsBytesSync(<int>[0, 1, 2]);
    changed.clear();
    final listed = await notes.addRecording(
      NoteRecordingAdd(noteId: id, path: take.path),
    );
    expect(listed.recordings, hasLength(1));
    expect(changed, contains(id));

    // Shut down twice (another caller closing too): the second returns only
    // once the recorders the first waits for have stopped writing.
    var firstDone = false;
    final first = notes.close().then((_) => firstDone = true);
    await notes.close();
    expect(firstDone, isTrue, reason: 'the second close did not wait');
    await first;
  });
  test('a save is answered with the copy as of its write', () async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final gate = _ReadGate();
    final db = AppDatabase(NativeDatabase.memory().interceptWith(gate));
    addTearDown(db.close);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
    final api = _OfflineApi();
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        openWebUiAccountStorageIsolationProvider.overrideWith(
          () => _Certifying()..ready.complete(),
        ),
        appDatabaseProvider.overrideWith((ref) => db),
        notesListProvider.overrideWith(_NoNotes.new),
        apiServiceProvider.overrideWith((ref) => api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(_ren),
        isOnlineProvider.overrideWith((ref) => false),
        ..._signedIn,
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => throw StateError('offline'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final notes = NotesService(container);
    addTearDown(notes.close);
    Map<String, dynamic> says(String md, int at) => {
      'id': 'trail-log',
      'user_id': _ren.id,
      'title': 'Trail log',
      'data': {
        'content': {'md': md},
      },
      'created_at': 1,
      'updated_at': at,
    };
    await db.into(db.notes).insert(serverToNoteRow(says('Ridge at dawn', 1)));
    // The held notes are read as the service begins; what is held is the save.
    await container.read(heldNotesProvider.future);
    final held = gate.hold(of: 'outbox_ops');
    final saving = notes.save(
      const NoteSave(
        id: 'trail-log',
        title: 'Trail log',
        markdown: 'Ridge at noon',
      ),
    );
    await gate.asked;
    // Another device's text comes right after, and the one saved goes into a
    // copy.
    final merged = db.notesDao.mergeServerNote(
      serverRaw: says('Rain at dusk', 2),
    );
    await pumpEventQueue();
    held.complete();
    final saved = await saving;
    await merged;
    expect(
      (saved.markdown, saved.conflictCopyId, saved.conflictFills),
      ('Ridge at noon', null, 0),
    );
    expect((await db.notesDao.conflictCopyOf('trail-log')).fill, 1);
  });

  // Open WebUI's word, and a proxy's while the server behind it is stopped.
  for (final (own, online) in [(true, true), (false, true), (true, false)]) {
    test('a note not known here is ${own && online ? 'gone' : 'not read'} on '
        '${online ? 'a 404 of ${own ? 'the server' : 'a proxy'}' : 'no '
                  'connection'}', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
      final api = _NotFoundApi(own: own);
      addTearDown(api.dispose);
      final container = ProviderContainer(
        retry: daemonProviderRetry,
        overrides: [
          openWebUiAccountStorageIsolationProvider.overrideWith(
            () => _Certifying()..ready.complete(),
          ),
          appDatabaseProvider.overrideWith((ref) => db),
          notesListProvider.overrideWith(_NoNotes.new),
          apiServiceProvider.overrideWith((ref) => api),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWithValue(_ren),
          isOnlineProvider.overrideWith((ref) => online),
          ..._signedIn,
          workspaceCapabilitiesProvider.overrideWith(
            (ref) async => throw StateError('offline'),
          ),
        ],
      );
      addTearDown(container.dispose);
      final notes = NotesService(container);
      addTearDown(notes.close);
      if (own && online) {
        expect(await notes.get('unknown-here'), isNull);
      } else {
        await expectLater(
          notes.get('unknown-here'),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.offline,
            ),
          ),
        );
      }
    });
  }

  test('offline saves wait for storage and keep markdown, a rename too, and '
      'one of an open note keeps what a sync put under it', () async {
    // Save as Note: an answer's words as the server stores them. As Quill
    // ops, each line end would have been a paragraph of its own.
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
    final api = _OfflineApi();
    addTearDown(api.dispose);
    final storage = _Certifying();
    final container = ProviderContainer(
      overrides: [
        openWebUiAccountStorageIsolationProvider.overrideWith(() => storage),
        appDatabaseProvider.overrideWith(
          (ref) => storage.ready.isCompleted ? db : null,
        ),
        notesListProvider.overrideWith(_NoNotes.new),
        apiServiceProvider.overrideWith((ref) => api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(_ren),
        isOnlineProvider.overrideWith((ref) => false),
        ..._signedIn,
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => throw StateError('offline'),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    final notes = NotesService(container);
    addTearDown(notes.close);
    const words =
        'A packet of basil seed costs about \$5 [1].\n\n'
        'Keep the receipt in case it fails to grow.\n\n---\n\n- [ ] Sow it';

    final saving = notes.save(
      const NoteSave(title: '2026-12-01', markdown: words),
    );
    await Future.any<void>([storage.waiting.future, saving.then((_) {})]);
    storage.ready.complete();
    container.invalidate(appDatabaseProvider);
    await saving;

    final row = await db.select(db.notes).getSingle();
    final content = (noteRowToServer(row)['data'] as Map)['content'] as Map;
    expect(content['md'], words);

    final shown = (await notes.get(row.id))!;
    await notes.save(
      NoteSave(
        id: row.id,
        title: 'Seeds',
        // As the editor gives them back: a rule is text to it.
        ops: [
          for (final op in shown.ops)
            if (op['insert'] case {'divider': _}) {'insert': '---\n'} else op,
        ],
        baseOps: shown.ops,
      ),
    );
    final renamed = await db.select(db.notes).getSingle();
    expect(renamed.title, 'Seeds');
    expect(renamed.data, row.data);

    // Open in the editor, which says with each save what it shows: what it
    // was given to show, or has saved since.
    var title = 'Seeds';
    var ops = (await notes.get(row.id))!.ops;
    late NoteDetail saved;
    Future<void> save({
      String? line,
      String? rename,
      List<Map<String, Object?>> above = const [],
    }) async {
      final next = line == null
          ? ops
          : [
              ...above,
              {'insert': '$line\n'},
            ];
      saved = await notes.save(
        NoteSave(
          id: row.id,
          title: rename ?? title,
          ops: next,
          baseOps: ops,
          baseTitle: title,
        ),
      );
      title = rename ?? title;
      ops = next;
    }

    Future<void> syncPuts(String title, String md) =>
        db.notesDao.updateNoteWithOutbox(
          row.id,
          title: Value(title),
          data: Value(
            jsonEncode({
              'content': {'json': null, 'html': '', 'md': md},
            }),
          ),
          localUpdatedAtNs: row.updatedAt,
          enqueue: false,
        );
    Future<List<String>> stored() async => [
      for (final note in await db.select(db.notes).get())
        '${note.title}: ${((noteRowToServer(note)['data'] as Map)['content'] as Map)['md']}'
            .trim(),
    ];
    expect((await notes.get(row.id))!.conflictCopyId, isNull);
    await save(line: 'Basil first', rename: 'Garden');
    expect(await stored(), ['Garden: Basil first']);

    // What was not edited stays as it was stored, save after save.
    const table = '| Herb | Row |\n|---|---|\n| Dill | 3 |\n\n- a\n  - b\n\n';
    await syncPuts('Garden', '${table}Sown');
    ops = (await notes.get(row.id))!.ops;
    expect(ops.last, {'insert': 'Sown\n'});
    final above = ops.sublist(0, ops.length - 1);
    for (final line in ['Sown today', 'Sown today, late']) {
      await save(line: line, above: above);
      expect(await stored(), ['Garden: $table$line']);
    }

    await syncPuts('Seeds', 'Chives, *then* dill');
    // Neither a rename in between nor a read whose answer isn't shown makes
    // the editor show what is there.
    await save();
    await notes.get(row.id);
    await save(line: 'Basil first, then mint');
    await save(line: 'Basil first, then mint and sage');
    expect(await stored(), [
      'Seeds: Basil first, then mint and sage',
      'Seeds (conflict copy): Chives, *then* dill',
    ]);
    final copy = (await db.select(db.notes).get()).singleWhere(
      (note) => note.id != row.id,
    );
    expect((await notes.get(row.id))!.conflictCopyId, copy.id);
    final titled = await notes.save(NoteSave(id: row.id, title: 'Seeds'));
    expect(titled.conflictCopyId, copy.id);
    expect((titled.conflictCopyFill, titled.conflictFills), (1, 1));
    final attached = await notes.attach(
      NoteAttach(
        noteId: row.id,
        file: const NoteFile(id: 'f1', name: 'seeds.pdf'),
      ),
    );
    expect(attached.conflictCopyId, copy.id);
    expect(saved.conflictCopyId, copy.id);
    expect((await notes.get(copy.id))!.conflictCopyId, isNull);

    // Another one that a rename met, and the editor shows since.
    await syncPuts('Seeds', 'Cress');
    await save(rename: 'Herbs');
    ops = (await notes.get(row.id))!.ops;
    await save(line: 'Radish');
    expect(await stored(), [
      'Herbs: Radish',
      'Seeds (conflict copy): Chives, *then* dill',
    ]);
    await notes.delete(copy.id);
    expect((await notes.get(row.id))!.conflictCopyId, isNull);

    await syncPuts('Garden', '${table}Sown');
    title = 'Garden';
    ops = (await notes.get(row.id))!.ops;
    // The form is kept also once a sync put other texts under the editor,
    // which it was not shown.
    for (final md in ['Leeks', 'Leeks, two rows']) {
      await syncPuts('Garden', md);
      await notes.get(row.id);
    }
    await save(line: 'Sown today, later', above: above);
    expect(await stored(), [
      'Garden: ${table}Sown today, later',
      'Garden (conflict copy): Leeks, two rows',
    ]);
    // Deleted elsewhere, with this still to be sent: the editor goes on in the
    // copy that is left, whether it asks or saves first.
    for (final asks in [true, false]) {
      final gone = saved.summary.id;
      await db.notesDao.letGoneNoteGo(gone);
      if (asks) {
        final left = (await notes.get(gone))!;
        expect(left.recoveredFrom, gone);
        expect(left.markdown, '${table}Sown today, later');
      }
      final before = (await stored()).length;
      final next = [
        ...above,
        {'insert': asks ? 'Sown today, late\n' : 'Sown\n'},
      ];
      saved = await notes.save(
        NoteSave(
          id: gone,
          title: title,
          ops: next,
          baseOps: ops,
          baseTitle: title,
        ),
      );
      ops = next;
      expect(saved.recoveredFrom, gone);
      expect(await stored(), hasLength(before));
    }
    expect(saved.markdown, '${table}Sown');
    // And in a note of its own: Save as My Own Note names the one it was, and
    // one deleted meanwhile has nowhere else to go. A new title alone brings
    // that one not back.
    await notes.delete(saved.summary.id);
    final count = (await stored()).length;
    await expectLater(
      notes.save(
        NoteSave(
          id: saved.summary.id,
          title: 'Garden, late',
          ops: ops,
          baseOps: ops,
          baseTitle: 'Garden',
        ),
      ),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.notFound)
            .having((e) => e.args['reason'], 'reason', 'note'),
      ),
    );
    expect(await stored(), hasLength(count));
    for (final id in [null, saved.summary.id]) {
      final own = await notes.save(
        NoteSave(
          id: id,
          title: 'Garden',
          ops: [
            ...above,
            {'insert': 'Sown at last\n'},
          ],
          baseOps: ops,
          draftOf: id == null ? saved.summary.id : null,
        ),
      );
      expect(own.markdown.trim(), '${table}Sown at last');
    }
    // Another note that reads the same lends its form to none.
    final other = await notes.save(
      NoteSave(
        title: 'Garden',
        ops: ops,
        baseOps: ops,
        draftOf: 'another-note',
      ),
    );
    expect(other.markdown, isNot(contains(table)));
  });

  test('a recording kept while another account took charge is not this '
      'request\'s to list', () async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
    final api = _OfflineApi();
    addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        notesListProvider.overrideWith(_NoNotes.new),
        apiServiceProvider.overrideWith((ref) => api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(_ren),
        ..._signedIn,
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
              'content': <String, dynamic>{'md': 'Cone 6, slow cool'},
            },
            'created_at': 1,
            'updated_at': 1,
          }).copyWith(dirtyData: const Value(true)),
        );
    final dir = await Directory.systemTemp.createTemp('conduit-notes-rec-');
    addTearDown(() => dir.delete(recursive: true));
    final paths = _HeldPaths(TestPaths(dir));
    final notes = NotesService(container, paths: paths);
    addTearDown(notes.close);
    expect((await notes.get('kiln-log'))?.summary.title, 'Kiln log');
    // The note's recorder is made under A, and settles.
    await notes.removeRecording(
      const NoteRecordingRef(noteId: 'kiln-log', id: 'take-0'),
    );
    await pumpEventQueue();

    // A recording is kept; while it is written, B becomes active.
    final take = File('${dir.path}/take.m4a')..writeAsBytesSync([1, 2, 3]);
    final release = paths.hold();
    final adding = notes.addRecording(
      NoteRecordingAdd(noteId: 'kiln-log', path: take.path),
    );
    await paths.asked;
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
    release.complete();
    expect((await adding).recordings, isEmpty);

    // It is kept for A, which finds it in the note again.
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
    expect((await notes.recordings('kiln-log')).recordings, hasLength(1));
  });
}

/// A daemon's directories whose next application-support lookup waits once
/// [hold] is called: [asked] completes as it arrives.
final class _HeldPaths implements PathsPort {
  _HeldPaths(this._inner);

  final PathsPort _inner;
  Completer<void>? _release;
  final Completer<void> _asked = Completer<void>();

  Future<void> get asked => _asked.future;

  Completer<void> hold() => _release = Completer<void>();

  @override
  Future<Directory> applicationSupport() async {
    final release = _release;
    if (release != null) {
      _release = null;
      _asked.complete();
      await release.future;
    }
    return _inner.applicationSupport();
  }

  @override
  Future<Directory> cache() => _inner.cache();

  @override
  Future<Directory> logs() => _inner.logs();

  @override
  Future<Directory> staging() => _inner.staging();
}

const _ren = User(
  id: 'user-ren',
  username: 'ren',
  email: 'ren@example.com',
  name: 'Ren',
  role: 'user',
);

final class _NotFoundApi extends _OfflineApi {
  _NotFoundApi({required this.own});

  final bool own;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    final options = RequestOptions(path: '/api/v1/notes/$id');
    throw DioException(
      requestOptions: options,
      type: DioExceptionType.badResponse,
      response: Response<Object>(
        requestOptions: options,
        statusCode: 404,
        data: own
            ? {'detail': "We could not find what you're looking for :/"}
            : '404 page not found',
      ),
      // As the client's error handler marks every 404.
      error: const ApiError.notFound(),
    );
  }
}

/// A signed-in account whose server cannot be reached: every recording
/// stays waiting.
class _OfflineApi extends ApiService {
  _OfflineApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'Studio server',
          url: 'https://studio.invalid',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<List<FileInfo>> getUserFilesForSession({
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => throw StateError('offline');

  @override
  Future<String> uploadFile(
    String filePath,
    String fileName, {
    String? contentType,
    Map<String, dynamic>? metadata,
    CancelToken? cancelToken,
    ApiAuthSnapshot? authSnapshot,
  }) async => throw StateError('offline');
}

/// Holds the next read of a database once [hold] is called: [asked]
/// completes when that read arrives, and it goes on once the returned
/// completer completes.
final class _ReadGate extends QueryInterceptor {
  Completer<void>? _release;
  final Completer<void> _asked = Completer<void>();
  Pattern _of = '';

  Future<void> get asked => _asked.future;

  var _answered = false;

  /// Holds the next read, or the next that [of] is found in: before it is made,
  /// or its answer once it is [answered].
  Completer<void> hold({Pattern of = '', bool answered = false}) {
    _of = of;
    _answered = answered;
    return _release = Completer<void>();
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final release = _release;
    if (release != null && '$statement $args'.contains(_of)) {
      _release = null;
      final answer = _answered
          ? await executor.runSelect(statement, args)
          : null;
      _asked.complete();
      await release.future;
      if (answer != null) return answer;
    }
    return executor.runSelect(statement, args);
  }
}

/// The account in charge and its session, for services the account scope
/// checks, without the core's storage behind them.
final _session = Object();
final _signedIn = <Override>[
  primaryAccountProvider.overrideWith(
    (ref) => const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'server-a'),
  ),
  openWebUiAuthSessionEpochProvider.overrideWith((ref) => _session),
];
