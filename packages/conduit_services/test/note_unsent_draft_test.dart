@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/features/notes/utils/note_quill_delta.dart';
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart' show noteLocksProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/notes_service.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ren = User(
  id: 'ren',
  username: 'Ren',
  email: 'ren@example.test',
  role: 'user',
);

final class _NoNotes extends NotesList {
  @override
  Future<List<Note>> build() async => const [];
}

/// Rae's note, which Ren may only read by now.
Map<String, dynamic> _there({bool write = false}) => {
  'id': 'rope-list',
  'user_id': 'rae',
  'title': 'Rope list',
  'data': {
    'content': {'md': 'Two ropes'},
  },
  'write_access': write,
  'created_at': 1,
  'updated_at': 1,
};

final class _Api extends ApiService {
  _Api(WorkerManager workers)
    : super(
        serverConfig: const ServerConfig(
          id: 'server-a',
          name: 'Studio server',
          url: 'https://studio.invalid',
        ),
        workerManager: workers,
      );

  @override
  Future<Map<String, dynamic>> createNote({
    required String title,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
    Map<String, dynamic>? accessControl,
  }) async {
    await onCreate?.call();
    return {
      ..._there(write: true),
      'id': 'own',
      'user_id': _ren.id,
      'data': data,
    };
  }

  /// What a read of the note is answered with; null while nothing answers.
  int? status = 200;

  /// The note's text there, where it is another than [_there]'s.
  Map<String, dynamic>? data;

  /// Whether the server lets Ren edit the note.
  bool write = false;

  void Function()? onRead;
  Future<void> Function()? onCreate;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    onRead?.call();
    if (status == 200) return {..._there(write: write), 'data': ?data};
    final options = RequestOptions(path: '/api/v1/notes/$id');
    throw DioException(
      requestOptions: options,
      response: switch (status) {
        final code? => Response(requestOptions: options, statusCode: code),
        null => null,
      },
    );
  }
}

String noteDataMarkdown(NoteRow row) =>
    notePageMarkdown(decodeNoteData(row.data), kNoteMainPageId);

void main() {
  late AppDatabase db;
  late _Api api;
  late ProviderContainer container;
  late NotesService notes;
  late bool online;

  setUp(() async {
    online = true;
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-a');
    final workers = WorkerManager();
    addTearDown(workers.dispose);
    api = _Api(workers);
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        notesListProvider.overrideWith(_NoNotes.new),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(_ren),
        isOnlineProvider.overrideWith((ref) => online),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => throw StateError('offline'),
        ),
      ],
    );
    addTearDown(container.dispose);
    notes = NotesService(container);
    addTearDown(notes.close);

    // Written here while Ren could edit it; the right went before it was sent.
    await db.into(db.notes).insert(serverToNoteRow(_there(write: true)));
    final opened = (await notes.get('rope-list'))!;
    check(opened.unsentDraft).isFalse();
    await db.notesDao.storeNoteAccessProjection('rope-list', writeAccess: true);
    await notes.save(
      const NoteSave(
        id: 'rope-list',
        title: 'Rope list',
        markdown: 'Three ropes',
      ),
    );
    await db.notesDao.storeNoteAccessProjection(
      'rope-list',
      writeAccess: false,
    );
  });

  /// The shared note has been read again, which nobody waits for: it had the
  /// note's lock before this.
  Future<void> readAgain() => container
      .read(noteLocksProvider)
      .runExclusive('rope-list', () async {});

  test('words stored before the right to edit went are told of, and only as '
      'long as it is gone', () async {
    final held = (await notes.get('rope-list'))!;
    check(held.unsentDraft).isTrue();
    check(held.markdown).equals('Three ropes');
    check(held.summary.canEdit).isFalse();

    api.write = true;
    await db.notesDao.storeNoteAccessProjection('rope-list', writeAccess: true);
    check((await notes.get('rope-list'))!.unsentDraft).isFalse();
  });

  test(
    'kept as a note of the account\'s own, they are let go of in the other',
    () async {
      final own = await notes.save(
        const NoteSave(
          title: 'Rope list',
          markdown: 'Three ropes',
          draftOf: 'rope-list',
        ),
      );
      check(own.markdown).equals('Three ropes');
      check(own.summary.canEdit).isTrue();
      // It stays with the notes here, before the server is asked, or without it.
      final row = await db.notesDao.getNote('rope-list');
      check(row).isNotNull();
      check(row!.dirtyData || row.dirtyTitle).isFalse();
      check(await db.outboxDao.activeForChat('rope-list')).isEmpty();
      final there = (await notes.get('rope-list'))!;
      check(there.unsentDraft).isFalse();
      check(there.markdown).equals('Two ropes');
      check(await db.outboxDao.activeForChat('rope-list')).isEmpty();
    },
  );

  test('kept as one\'s own, the other note stays readable without a connection, '
      'and goes once it may not be read', () async {
    const own = NoteSave(
      title: 'Rope list',
      markdown: 'Three ropes',
      draftOf: 'rope-list',
    );
    api.status = null;
    await notes.save(own);
    await readAgain();
    final row = (await db.notesDao.getNote('rope-list'))!;
    check(row.dirtyData || row.dirtyTitle).isFalse();
    check(await db.outboxDao.activeForChat('rope-list')).isEmpty();
    // The next sync takes the server's.
    await db.notesDao.mergeServerNote(serverRaw: _there(), readerId: 'ren');
    check(noteDataMarkdown((await db.notesDao.getNote('rope-list'))!))
        .equals('Two ropes');

    await (db.update(db.notes)..where((note) => note.id.equals('rope-list')))
        .write(
          NotesCompanion(
            data: Value(jsonEncode({'content': {'md': 'Three ropes'}})),
            dirtyData: const Value(true),
          ),
        );
    api.status = 403;
    await notes.save(own);
    await readAgain();
    check(await db.notesDao.getNote('rope-list')).isNull();
  });

  test('given up, they make way for the server\'s text, or for none where the '
      'account may no longer read it', () async {
    for (final (status, text) in [(200, 'Two ropes'), (403, null)]) {
      api.status = status;
      if (status == 403) {
        await db.notesDao.purgeReconciledNote('rope-list');
        await db
            .into(db.notes)
            .insert(
              serverToNoteRow(_there()).copyWith(dirtyData: const Value(true)),
            );
      }
      final after = await notes.discardDraft('rope-list');
      check(after?.markdown).equals(text);
      check(await db.outboxDao.activeForChat('rope-list')).isEmpty();
    }
  });

  test('given up as the server is back and the app doesn\'t know yet, they '
      'make way for its text', () async {
    online = false;
    container.invalidate(isOnlineProvider);
    final after = (await notes.discardDraft('rope-list'))!;
    check(after.markdown).equals('Two ropes');
    check(after.unsentDraft).isFalse();
    check((await db.notesDao.getNote('rope-list'))!.dirtyData).isFalse();
  });

  for (final kept in [true, false]) {
    test('they don\'t go to the shared note when the right comes back as they '
        'are ${kept ? 'kept as a note of one\'s own' : 'given up'}', () async {
      Future<void>? back;
      void rightIsBack() => back ??= db.notesDao.mergeServerNote(
        serverRaw: _there(write: true),
        readerId: 'ren',
      );

      api
        ..onRead = kept ? null : rightIsBack
        ..onCreate = kept ? () async => rightIsBack() : null;
      if (kept) {
        await notes.save(
          const NoteSave(
            title: 'Rope list',
            markdown: 'Three ropes',
            draftOf: 'rope-list',
          ),
        );
      } else {
        await notes.discardDraft('rope-list');
      }
      check(back).isNotNull();
      await back;
      await readAgain();
      final row = await db.notesDao.getNote('rope-list');
      check(row?.dirtyData ?? false).isFalse();
      check(row?.data ?? '').not((it) => it.contains('Three ropes'));
      check(await db.outboxDao.activeForChat('rope-list')).isEmpty();
    });
  }

  test('given up, they go, too, when the right is back before their turn, but '
      'not what another window stored since', () async {
    for (final later in [null, 'Five ropes']) {
      final syncing = Completer<void>();
      unawaited(
        container
            .read(noteLocksProvider)
            .runExclusive('rope-list', () => syncing.future),
      );
      final givingUp = notes.discardDraft('rope-list');
      await pumpEventQueue();
      api.write = true;
      await db.notesDao.mergeServerNote(
        serverRaw: _there(write: true),
        readerId: 'ren',
      );
      final held = (await db.notesDao.getNote('rope-list'))!;
      check(held.dirtyData).isTrue();
      if (later != null) {
        await db.notesDao.keepUnsentOnly(
          held,
          title: false,
          text: true,
          data: {
            'content': {'md': later},
          },
        );
      }
      syncing.complete();
      await givingUp;
      final row = (await db.notesDao.getNote('rope-list'))!;
      check(noteDataMarkdown(row)).equals(later ?? 'Two ropes');
      check(row.dirtyData).equals(later != null);
      if (later == null) {
        check(await db.outboxDao.activeForChat('rope-list')).isEmpty();
        // As it was: written, then refused.
        await notes.save(
          const NoteSave(
            id: 'rope-list',
            title: 'Rope list',
            markdown: 'Three ropes',
          ),
        );
        await db.notesDao.storeNoteAccessProjection(
          'rope-list',
          writeAccess: false,
        );
        api.write = false;
      }
    }
  });

  test('given up on one page, they stay on the other, with what to do with '
      'them there', () async {
    Map<String, dynamic> page(String id, String md) => {
      'id': id,
      'title': id,
      'content': {'md': md},
      'revision': 1,
    };
    for (final readable in [true, false]) {
      await db.notesDao.purgeReconciledNote('rope-list');
      api
        ..status = readable ? 200 : 403
        ..data = {
          'content': {'md': 'Two ropes\n\nOne hook'},
          'pages': [page('main', 'Two ropes'), page('p2', 'One hook')],
        };
      final pages = [
        // The server gives the main page the note's title.
        {...page('main', 'Three ropes'), 'title': 'Rope list'},
        page('p2', 'Three hooks'),
      ];
      await db
          .into(db.notes)
          .insert(
            serverToNoteRow({
              ..._there(),
              'data': {
                'content': {'md': noteCombinedMarkdown(pages)},
                'pages': pages,
                kNoteDirtyPagesKey: ['main', 'p2'],
              },
            }).copyWith(
              title: const Value('My rope list'),
              dirtyData: const Value(true),
              dirtyTitle: const Value(true),
            ),
          );
      final after = await notes.discardDraft('rope-list', pageId: 'p2');
      final row = (await db.select(db.notes).get()).single;
      final data = decodeNoteData(row.data);
      check(notePageMarkdown(data, 'main')).equals('Three ropes');
      check(noteDirtyPageIds(data)).deepEquals(['main']);
      check(row.dirtyData).isTrue();
      check(row.dirtyTitle).isFalse();
      check(row.title).equals('Rope list');
      if (!readable) {
        // What the server has there isn't known: nothing is shown for it, and
        // nothing of it is written over, though the right comes back.
        check(row.data).not((it) => it.contains('Three hooks'));
        check(after!.pageId).equals('p2');
        check(after.markdown).isEmpty();
        await db.notesDao.storeNoteAccessProjection(
          'rope-list',
          writeAccess: true,
        );
        api.write = true;
        await check(
          notes.save(
            const NoteSave(
              id: 'rope-list',
              title: 'Rope list',
              markdown: 'Ten hooks',
              pageId: 'p2',
            ),
          ),
        ).throws<RpcError>();
        final kept = decodeNoteData((await db.notesDao.getNote('rope-list'))!.data);
        check(noteDirtyPageIds(kept)).deepEquals(['main']);
        // Read again, it is the server's, and the other page's words stay.
        api
          ..status = 200
          ..data = {
            'content': {'md': 'Two ropes\n\nOne hook'},
            'pages': [page('main', 'Two ropes'), page('p2', 'One hook')],
          };
        await db.notesDao.mergeServerNote(serverRaw: await api.getNoteById('rope-list'));
        check((await notes.get('rope-list', pageId: 'p2'))!.markdown)
            .equals('One hook');
        check((await notes.get('rope-list', pageId: 'main'))!.markdown)
            .equals('Three ropes');
        api.write = false;
        continue;
      }
      check(after!.markdown).equals('One hook');
      check(after.unsentDraft).isFalse();
      final other = (await notes.get('rope-list', pageId: 'main'))!;
      check(other.markdown).equals('Three ropes');
      check(other.unsentDraft).isTrue();
      // Then on that one, too.
      await notes.discardDraft('rope-list', pageId: 'main');
      check((await notes.get('rope-list', pageId: 'main'))!.markdown)
          .equals('Two ropes');
      check((await db.notesDao.getNote('rope-list'))!.dirtyData).isFalse();
    }
  });

  test('they are not kept in another account that came meanwhile', () async {
    final syncing = Completer<void>();
    unawaited(
      container
          .read(noteLocksProvider)
          .runExclusive('rope-list', () => syncing.future),
    );
    final saving = check(
      notes.save(
        const NoteSave(
          title: 'Rope list',
          markdown: 'Three ropes',
          draftOf: 'rope-list',
        ),
      ),
    ).throws<RpcError>();
    await pumpEventQueue();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    syncing.complete();
    await saving;
    final row = await db.select(db.notes).getSingle();
    check(row.id).equals('rope-list');
    check(noteDataMarkdown(row)).equals('Three ropes');
    check(row.dirtyData).isTrue();
  });

  test('a page that was kept is marked no more, also where another title '
      'stays', () async {
    Map<String, dynamic> page(String id, String md) => {
      'id': id,
      'title': id,
      'content': {'md': md},
      'revision': 1,
    };
    await db.notesDao.purgeReconciledNote('rope-list');
    final pages = [page('main', 'Two ropes'), page('p2', 'Three hooks')];
    await db
        .into(db.notes)
        .insert(
          serverToNoteRow(_there()).copyWith(
            title: const Value('Another title'),
            data: Value(
              jsonEncode({
                'content': {'md': noteCombinedMarkdown(pages)},
                'pages': pages,
                kNoteDirtyPagesKey: ['p2'],
              }),
            ),
            dirtyData: const Value(true),
            dirtyTitle: const Value(true),
          ),
        );
    await notes.save(
      const NoteSave(
        title: 'Rope list',
        markdown: 'Three hooks',
        draftOf: 'rope-list',
        pageId: 'p2',
      ),
    );
    final row = (await db.notesDao.getNote('rope-list'))!;
    check(row.dirtyTitle).isTrue();
    check(row.dirtyData).isFalse();
    check(noteDirtyPageIds(decodeNoteData(row.data))).isEmpty();
  });

  test('kept as a note of one\'s own, what another window has stored since '
      'stays', () async {
    NoteSave own({List<Map<String, dynamic>>? baseOps, String? baseTitle}) =>
        NoteSave(
          title: 'Rope list',
          markdown: 'Four ropes',
          baseOps: baseOps,
          baseTitle: baseTitle,
          draftOf: 'rope-list',
        );
    // This window shows an older text, or what is stored with more typed on.
    for (final (shown, stays) in [('Two ropes', true), ('Three ropes', false)]) {
      if (shown == 'Three ropes') await notes.get('rope-list');
      await notes.save(own(baseOps: quillOpsFromMarkdown(shown)));
      final row = await db.notesDao.getNote('rope-list');
      check(because: shown, row?.dirtyData ?? false).equals(stays);
      if (stays) {
        check(noteDataMarkdown(row!)).equals('Three ropes');
      }
    }
  });

  test('of a note with several pages, they are let go of once the only page '
      'that holds some is kept', () async {
    Map<String, dynamic> page(String id, String md) => {
      'id': id,
      'title': id,
      'content': {'md': md},
      'revision': 1,
    };
    for (final (dirty, seen, stays) in [
      // Not opened in this shape yet.
      (['main', 'p2'], false, true),
      (['p2'], true, false),
      (['main', 'p2'], true, true),
      // Edited as one text by an earlier build.
      (const <String>[], true, true),
      // Its title alone was changed.
      (null, true, false),
    ]) {
      await db.notesDao.purgeReconciledNote('rope-list');
      final pages = [page('main', 'Two ropes'), page('p2', 'Three hooks')];
      final data = {
        'content': {'md': noteCombinedMarkdown(pages)},
        'pages': pages,
        kNoteDirtyPagesKey: ?dirty,
      };
      await db
          .into(db.notes)
          .insert(
            serverToNoteRow(_there()).copyWith(
              data: Value(jsonEncode(data)),
              dirtyData: Value(dirty != null),
              dirtyTitle: Value(dirty == null),
            ),
          );
      if (seen) await notes.get('rope-list');
      await notes.save(
        const NoteSave(
          title: 'Rope list',
          markdown: 'Three hooks',
          draftOf: 'rope-list',
          pageId: 'p2',
        ),
      );
      await readAgain();
      final row = await db.notesDao.getNote('rope-list');
      check(
        because: '$dirty, seen: $seen',
        (row?.dirtyData ?? false) || (row?.dirtyTitle ?? false),
      ).equals(stays);
      if (dirty case ['main', 'p2']) {
        // The page that was kept is no more sent there, and is read anew.
        final left = decodeNoteData(row!.data);
        check(noteDirtyPageIds(left)).deepEquals(['main']);
        final there = {
          ..._there(write: true),
          'data': {
            'content': {'md': ''},
            'pages': [page('main', 'One rope'), page('p2', 'One hook')],
          },
        };
        await db.notesDao.mergeServerNote(serverRaw: there, readerId: 'ren');
        final merged = await db.notesDao.getNote('rope-list');
        final now = decodeNoteData(merged!.data);
        check(notePageMarkdown(now, 'p2')).equals('One hook');
        check(notePageMarkdown(now, 'main')).equals('Two ropes');
      }
    }
  });

  test('of a note with several pages, they are told of on the pages that hold '
      'some', () async {
    for (final (dirty, title, told) in [
      (['main'], false, ['main']),
      (['p2'], false, ['p2']),
      (['main', 'p2'], false, ['main', 'p2']),
      // The title, and a text of an earlier build, are every page's.
      (['p2'], true, ['main', 'p2']),
      (const <String>[], false, ['main', 'p2']),
    ]) {
      await db.notesDao.purgeReconciledNote('rope-list');
      await db
          .into(db.notes)
          .insert(
            serverToNoteRow(_there()).copyWith(
              data: Value(
                jsonEncode({
                  'content': {'md': ''},
                  'pages': [
                    for (final id in ['main', 'p2'])
                      {
                        'id': id,
                        'title': id,
                        'content': {'md': id},
                        'revision': 1,
                      },
                  ],
                  kNoteDirtyPagesKey: dirty,
                }),
              ),
              dirtyData: const Value(true),
              dirtyTitle: Value(title),
            ),
          );
      check(because: '$dirty, title: $title', [
        for (final id in ['main', 'p2'])
          if ((await notes.get('rope-list', pageId: id))!.unsentDraft) id,
      ]).deepEquals(told);
    }
  });

  test('of a note opened under another account, nothing is kept or let go '
      'of', () async {
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
    for (final asked in [
      () => notes.discardDraft('rope-list'),
      () => notes.save(
        const NoteSave(
          title: 'Rope list',
          markdown: 'Three ropes',
          draftOf: 'rope-list',
        ),
      ),
    ]) {
      await check(asked()).throws<RpcError>(
        (it) => it
            .has((e) => e.code, 'code')
            .equals(ConduitErrorCodes.sessionExpired),
      );
    }
    check((await db.notesDao.getNote('rope-list'))!.dirtyData).isTrue();
  });

  test('a text handed out under another account gives a note of the same id '
      'no form', () async {
    Future<NoteDetail> kept() => notes.save(
      NoteSave(
        title: 'Rope list',
        markdown: '- One\n- Two\n- Three',
        baseOps: quillOpsFromMarkdown('- One\n- Two'),
        draftOf: 'rope-list',
      ),
    );
    Future<void> opened(String md) async {
      await db.notesDao.purgeReconciledNote('rope-list');
      await db
          .into(db.notes)
          .insert(
            serverToNoteRow({
              ..._there(),
              'data': {
                'content': {'md': md},
              },
            }).copyWith(dirtyData: const Value(true)),
          );
      await notes.get('rope-list');
    }

    await opened('* One\n* Two');
    check((await kept()).markdown).startsWith('* One');
    await opened('* One\n* Two');
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'server-b');
    await opened('Another list');
    check((await kept()).markdown).startsWith('- One');
  });

  test('nothing is given up once somebody else is signed in, the same server '
      'answering', () async {
    api.onRead = () => container.invalidate(openWebUiAuthSessionEpochProvider);
    await check(notes.discardDraft('rope-list')).throws<RpcError>();
    check((await db.notesDao.getNote('rope-list'))!.dirtyData).isTrue();
  });

  test('nothing is given up while the server can\'t be asked', () async {
    api.status = null;
    await check(notes.discardDraft('rope-list')).throws<RpcError>(
      (it) => it.has((e) => e.code, 'code').equals(ConduitErrorCodes.offline),
    );
    check((await notes.get('rope-list'))!.markdown).equals('Three ropes');
  });
}
