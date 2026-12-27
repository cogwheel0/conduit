/// A note open in an editor here while it is changed somewhere else (#2469),
/// from the editor's save to the server.
library;

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/sync_meta_dao.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/services/note_editor_persistence.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/features/notes/utils/note_file_cards.dart';
import 'package:conduit_core/features/notes/utils/note_persistence.dart';
import 'package:conduit_core/features/notes/services/note_attachments_controller.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sent_texts.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/testing/fake_open_webui_server.dart';
import 'package:conduit_core/testing/fake_sync_api_client.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _t1 = 1718000000 * 1000000000;
const _me = FakeOpenWebUiServer.userId;

/// Sends only when the test says so.
class _NoDrain extends SyncEngine {
  @override
  Future<void> drainNow() async {}
}

/// A device with its own store, signed in to [server].
class _Device {
  _Device(this.server) {
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(null),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          const User(
            id: _me,
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        syncEngineProvider.overrideWith(_NoDrain.new),
      ],
    );
    remapper = IdRemapper(db);
    final locks = container.read(noteLocksProvider);
    adapter = NoteAdapter(
      pull: NotePullSync(
        client: client,
        db: db,
        locks: locks,
        remapper: remapper,
        readerAccountId: () => _me,
      ),
      push: NotePushSync(
        client: client,
        db: db,
        noteLocks: locks,
        remapper: remapper,
        currentAccountId: () => _me,
        notePagesServer: () => server.notePagesEnabled,
      ),
    );
  }

  final FakeOpenWebUiServer server;
  late final client = FakeSyncApiClient(server);
  final db = AppDatabase(NativeDatabase.memory());
  late final ProviderContainer container;
  late final IdRemapper remapper;
  late final NoteAdapter adapter;

  Future<void> close() async {
    container.dispose();
    await remapper.dispose();
    await db.close();
  }

  Future<void> pull() => runPullFor(adapter, db: db);

  /// What the outbox does with the notes' changes.
  Future<void> send() async {
    while (true) {
      final op = await db.outboxDao.claimNextRunnable(
        busyChatIds: const {},
        nowEpochSeconds: 1 << 40,
      );
      if (op == null) return;
      server.tickNoteNs();
      await adapter.pushOp(op);
      await db.outboxDao.markDone(op.seq);
    }
  }

  Future<List<String>> notes() async => [
    for (final note in await db.select(db.notes).get())
      '${note.title}: ${notePageMarkdown(decodeNoteData(note.data), kNoteMainPageId)}',
  ];

  Future<_Editor> open(String id) async {
    final row = await db.notesDao.getNote(id);
    return _Editor(this, Note.fromJson(noteRowToServer(row!)));
  }
}

/// The phone's editor, without its page: what `NoteEditorPage` hands to
/// [NoteEditorPersistence] and takes back.
class _Editor {
  _Editor(this.device, this.note) : title = note.title {
    linkBase = _stored(note);
    text = noteMarkdownFromDocument(noteDocumentFromMarkdown(linkBase));
    persistence.tookStored(text, title: title, stored: linkBase);
  }

  final _Device device;
  final persistence = NoteEditorPersistence();
  Note note;
  String title;
  late String text;
  late String linkBase;

  /// Runs once as the next save has read the row it is to replace.
  void Function()? onRead;

  void _took(Note stored) {
    note = stored;
    linkBase = _stored(stored);
  }

  static String _stored(Note note) => note.isMultiPage
      ? note.data.pages.first.content.md
      : note.markdownContent;

  Future<NoteSaveResult> save() {
    final draft = (title: title, markdown: text);
    return persistence.save(
      write: NoteEditorWrite(
        pageId: kNoteMainPageId,
        draft: draft,
        linkBase: linkBase,
        untitled: 'Untitled',
      ),
      storedTitle: note.title,
      auto: true,
      access: NoteWriteAccess.allowed,
      currentSession: () => true,
      currentPage: () => true,
      readDraft: () => (title: title, markdown: text),
      persist: (edit) => persistNoteUpdate(
        device.container,
        noteId: note.id,
        api: null,
        db: device.db,
        title: edit.title,
        data: edit.data,
        dataFrom: (existing) {
          onRead?.call();
          onRead = null;
          return edit.merge(existing);
        },
        pageId: edit.pageId,
        seen: edit.seen,
      ),
      accept: _took,
      readStored: () async => null,
      missing: (_) {},
    );
  }

  Future<void> write(String next) {
    text = next;
    return save();
  }

  /// Attaches [file] as the page does: the stored note takes it, and the
  /// editor shows a card, not the text it came with.
  Future<void> attach(String file) async {
    final stored = await persistNoteUpdate(
      device.container,
      noteId: note.id,
      api: null,
      db: device.db,
      title: note.title,
      data: const {},
      dataFrom: (existing) => noteDataWithFileLink(existing, {
        'id': file,
        'name': file,
      }, pageId: kNoteMainPageId)!,
      pageId: kNoteMainPageId,
    );
    _took(stored!);
    text = '${text.trimRight()}\n\n[$file](/api/v1/files/$file/content)';
  }
}

void main() {
  // Two devices, each with a store of its own.
  final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  test('the conflict copy named is the one filled last, under its new id '
      'too', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final tides = serverToNoteRow({
      'id': 'n1',
      'title': 'Tides',
      'data': {
        'content': {'md': 'High'},
      },
      'created_at': 1,
      'updated_at': 5,
    });
    await db.into(db.notes).insert(tides);
    final note = (await db.notesDao.getNote('n1'))!;
    Map<String, dynamic> says(String md) => {
      'content': {'json': null, 'html': '', 'md': md},
    };
    Future<String?> fill(String md) async {
      await db.notesDao.keepInConflictCopy(note, says(md), beside: says('-'));
      return (await db.notesDao.conflictCopyOf('n1')).id;
    }

    check((await db.notesDao.conflictCopyOf('n1')).id).isNull();
    final first = (await fill('Low'))!;
    // Written in since, it is dated after a copy that comes later.
    await db.notesDao.updateNoteWithOutbox(
      first,
      data: Value(jsonEncode(says('Low, at dusk'))),
      localUpdatedAtNs: 9,
      enqueue: true,
    );
    final second = (await fill('Slack'))!;
    check(second).not((it) => it.equals(first));
    // The first one again, as it says no more than this.
    check(await fill('Low, at dusk and dawn')).equals(first);
    check(await fill('Slack water')).equals(second);

    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    await remapper.remapNote(
      localId: second,
      serverId: 's2',
      serverCreatedAt: 6,
      serverUpdatedAt: 6,
    );
    check((await db.notesDao.conflictCopyOf('n1')).id).equals('s2');
    // The note goes and comes back, as after a refused deletion of it.
    await db.notesDao.dropRefusedDelete('n1');
    await db.into(db.notes).insert(tides);
    check((await db.notesDao.conflictCopyOf('n1')).id).equals('s2');
    // Deleted, the one filled last before it is left.
    // Filled before the last number was kept.
    await (db.delete(
      db.syncMeta,
    )..where((t) => t.key.equals(SyncMetaDao.kConflictFillKey))).go();
    final (id: _, fill: last, :newest) = await db.notesDao.conflictCopyOf('n1');
    check(last).equals(newest);
    await db.notesDao.purgeReconciledNote('s2');
    check((await db.notesDao.conflictCopyOf('n1')).newest).equals(newest);
    check((await db.notesDao.conflictCopyOf('n1')).id).equals(first);
    // A pull brought it before its creation was answered.
    await db
        .into(db.notes)
        .insert(
          serverToNoteRow({
            'id': 's1',
            'title': 'Tides (conflict copy)',
            'created_at': 7,
            'updated_at': 7,
          }),
        );
    await remapper.remapNote(
      localId: first,
      serverId: 's1',
      serverCreatedAt: 7,
      serverUpdatedAt: 7,
    );
    check((await db.notesDao.conflictCopyOf('n1')).id).equals('s1');
    // The number of the one that is gone is not given again.
    await fill('Neap');
    check((await db.notesDao.conflictCopyOf('n1')).fill).equals(newest + 1);
  });

  test('a conflict copy whose deletion is refused stays one, and is found by '
      'its words', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    Map<String, dynamic> server(String id, String md) => {
      'id': id,
      'title': 'Tides',
      'data': {
        'content': {'json': null, 'html': '', 'md': md},
      },
      'created_at': 1,
      'updated_at': 5,
    };
    await db.into(db.notes).insert(serverToNoteRow(server('n1', 'High')));
    await db.notesDao.spawnConflictCopy(
      (await db.notesDao.getNote('n1'))!,
      data: server('', 'Slack water')['data'] as Map<String, dynamic>,
    );
    final made = (await db.notesDao.conflictCopyOf('n1')).id!;
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    await remapper.remapNote(
      localId: made,
      serverId: 's1',
      serverCreatedAt: 5,
      serverUpdatedAt: 5,
    );
    Future<List<String>> found() async => [
      for (final row
          in await db
              .customSelect(
                "SELECT chat_id FROM chat_fts WHERE chat_fts MATCH 'slack'",
              )
              .get())
        row.read<String>('chat_id'),
    ];
    check(await found()).deepEquals(['s1']);
    await (db.update(db.notes)..where((t) => t.id.equals('s1'))).write(
      const NotesCompanion(deleted: Value(true)),
    );
    check(await found()).isEmpty();

    await db.notesDao.dropRefusedDelete('s1');
    check((await db.notesDao.conflictCopyOf('n1')).id).equals('s1');
    check(await found()).deepEquals(['s1']);
    // The pull that follows brings it as the server has it.
    await db.notesDao.mergeServerNote(
      serverRaw: server('s1', 'Slack water at noon'),
    );
    final back = (await db.notesDao.getNote('s1'))!;
    check(back.data).contains('at noon');
    check(back.isConflictCopy).isTrue();
    check((await db.notesDao.conflictCopyOf('n1')).id).equals('s1');
    // By the id it had before the server's, too.
    check(await db.notesDao.resolveNoteRemapTarget(made)).equals('s1');

    // Written in before that pull, it keeps what was written.
    await db.notesDao.tombstoneWithOutbox('s1');
    await db.notesDao.dropRefusedDelete('s1');
    await db.notesDao.updateNoteWithOutbox(
      's1',
      data: Value(jsonEncode(server('', 'Slack water, says I')['data'])),
      localUpdatedAtNs: 9,
      enqueue: true,
    );
    await db.notesDao.mergeServerNote(
      serverRaw: server('s1', 'Slack water at noon'),
    );
    check([for (final note in await db.select(db.notes).get()) note.data])
        .any((it) => it.contains('says I'));
  });

  test('a note is asked for by its old id, and copies of both ids count by '
      'when they were filled', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    for (final id in ['local:n1', 'n1']) {
      await db
          .into(db.notes)
          .insert(
            serverToNoteRow({
              'id': id,
              'title': 'Tides',
              'data': {
                'content': {'md': 'High'},
              },
              'created_at': 1,
              'updated_at': 5,
            }),
          );
    }
    Future<void> fill(String id, String md) async =>
        db.notesDao.spawnConflictCopy(
          (await db.notesDao.getNote(id))!,
          data: {
            'content': {'json': null, 'html': '', 'md': md},
          },
        );
    await fill('local:n1', 'Low');
    await fill('n1', 'Slack');
    final last = (await db.notesDao.conflictCopyOf('n1')).id;
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    await remapper.remapNote(
      localId: 'local:n1',
      serverId: 'n1',
      serverCreatedAt: 6,
      serverUpdatedAt: 6,
    );
    for (final id in ['n1', 'local:n1']) {
      check((await db.notesDao.conflictCopyOf(id)).id)
          .isNotNull()
          .equals(last!);
    }
  });
  late FakeOpenWebUiServer server;
  late _Device here;

  Future<void> start({
    required bool paged,
    Map<String, dynamic> content = const {
      'json': null,
      'html': '',
      'md': 'One\n',
    },
  }) async {
    server = FakeOpenWebUiServer()
      ..tickNoteNs(_t1)
      ..notePagesEnabled = paged
      ..seedNote(
        id: 'n1',
        title: 'Herons',
        data: {'content': content},
        createdAt: _t1,
        updatedAt: _t1,
        extra: {'user_id': _me, 'write_access': true},
      );
    here = _Device(server);
    addTearDown(here.close);
    await here.pull();
  }

  void editThere({String? md, String? title}) {
    server.tickNoteNs();
    server.updateNote('n1', {
      'title': title ?? server.getNoteById('n1')!['title'],
      if (md != null) ...{
        'data': {
          'content': {'json': null, 'html': '', 'md': md},
        },
        'page_id': kNoteMainPageId,
      },
    });
  }

  String onServer(String id) {
    final note = server.getNoteById(id)!;
    return '${note['title']}: '
        '${notePageMarkdown(note['data'] as Map<String, dynamic>, kNoteMainPageId)}';
  }

  /// The note edited here and, before that is sent, there; then sent, or only
  /// pulled, so that the copy of the text from here has not left this device.
  Future<_Editor> overlap({bool sent = true}) async {
    final editor = await here.open('n1');
    await editor.write('Two here');
    editThere(md: 'Two there');
    await (sent ? here.send() : here.pull());
    return editor;
  }

  Future<NoteRow> copyHere() async =>
      (await here.db.select(here.db.notes).get()).firstWhere(
        (note) => note.isConflictCopy,
      );

  test('a copy that has not left this device is used again', () async {
    await start(paged: true);
    final editor = await overlap(sent: false);
    for (final text in ['Two here, three', 'Two here, three, four']) {
      await editor.write(text);
      check(
        await here.notes(),
      ).unorderedEquals(['Herons: $text', 'Herons (conflict copy): Two there']);
    }
    await here.send();
    check(onServer('n1')).equals('Herons: Two here, three, four');
    check(onServer((await copyHere()).id))
        .equals('Herons (conflict copy): Two there');
  });

  for (final (tried, change) in [
    // As an earlier version left it, without a mark.
    ('was tried', 'attempts = 1'),
    ('was refused', "status = 'failed', attempts = 0"),
  ]) {
    test('a copy whose creation $tried is not used again', () async {
      await start(paged: true);
      final editor = await overlap(sent: false);
      await here.db.customStatement(
        "UPDATE outbox_ops SET $change WHERE kind = 'noteCreate'",
      );
      await editor.write('Two here, three');
      check(await here.notes()).unorderedEquals([
        'Herons: Two here, three',
        'Herons (conflict copy): Two here',
        'Herons (conflict copy): Two there',
      ]);
    });
  }

  test('a recording listed beside a text goes with it into a copy', () async {
    await start(paged: true);
    await overlap(sent: false);
    final copy = await copyHere();
    // As an earlier version left its copies, with pages.
    await (here.db.update(
      here.db.notes,
    )..where((note) => note.id.equals(copy.id))).write(
      NotesCompanion(
        data: Value(
          jsonEncode({
            'content': {'json': null, 'html': '', 'md': 'Two here'},
            'pages': [
              {
                'id': kNoteMainPageId,
                'content': {'json': null, 'html': '', 'md': 'Two here'},
              },
            ],
          }),
        ),
      ),
    );
    final note = (await here.db.notesDao.getNote('n1'))!;
    await here.db.notesDao.keepInConflictCopy(note, {
      'content': {'json': null, 'html': '', 'md': 'Two here'},
      'files': [
        {'id': 'recording'},
      ],
    }, beside: const {});
    check([
      for (final note in await here.db.select(here.db.notes).get())
        if (note.isConflictCopy) note.data.contains('recording'),
    ]).unorderedEquals([false, true]);
  });

  test('a copy on the server never takes another text of its note: it can have '
      'readers', () async {
    await start(paged: true);
    final editor = await overlap();
    final shared = (await copyHere()).id;

    await editor.write('Two here, three');
    await here.send();
    check(onServer(shared)).equals('Herons (conflict copy): Two here');
    check(await here.notes()).contains('Herons (conflict copy): Two there');
  });

  test('a text is not lost with a copy that was deleted there', () async {
    await start(paged: true);
    final editor = await overlap();
    final gone = (await copyHere()).id;
    server.deleteNote(gone);

    await editor.write('Two here, three');
    await here.send();
    await here.db.notesDao.purgeReconciledNote(gone);
    check(await here.notes()).unorderedEquals([
      'Herons: Two here, three',
      'Herons (conflict copy): Two there',
    ]);
    check(onServer((await copyHere()).id))
        .equals('Herons (conflict copy): Two there');
  });

  test(
    'writing on after an overlap keeps the text from there once, and what is '
    'in the editor in the note',
    () async {
      await start(paged: true);
      final editor = await overlap();
      check(editor.text).equals('Two here');
      check(await here.notes()).unorderedEquals([
        'Herons: Two there',
        'Herons (conflict copy): Two here',
      ]);

      for (final text in ['Two here, three', 'Two here, three, four']) {
        await editor.write(text);
        await here.send();
        check(editor.text).equals(text);
        check(await here.notes()).unorderedEquals([
          'Herons: $text',
          'Herons (conflict copy): Two here',
          'Herons (conflict copy): Two there',
        ]);
        check(onServer('n1')).equals('Herons: $text');
      }
    },
  );

  test('a text that a sync put under the open editor is kept once', () async {
    await start(paged: false);
    final editor = await here.open('n1');
    editThere(md: 'Two there', title: 'Grey herons');
    await here.pull();

    await editor.write('One and two');
    await editor.write('One, two and three');
    await here.send();

    check(await here.notes()).unorderedEquals([
      'Grey herons: One, two and three',
      'Grey herons (conflict copy): Two there',
    ]);
    // Nothing is left to save, so the editor can be left.
    check(
      editor.persistence.changed((
        title: editor.title,
        markdown: editor.text,
      ), editor.note.title),
    ).isFalse();
  });

  test(
    'leaving after an overlap owes nothing, nor does taking it back',
    () async {
      await start(paged: true);
      final editor = await overlap();
      check(await editor.save()).equals(NoteSaveResult.unchanged);

      // Written on, and undone.
      await editor.write('Two here, three');
      await editor.write('Two here');
      await here.send();

      check(await editor.save()).equals(NoteSaveResult.unchanged);
      check(
        await here.db.outboxDao.claimNextRunnable(
          busyChatIds: const {},
          nowEpochSeconds: 1 << 40,
        ),
      ).isNull();
      check(await here.notes()).unorderedEquals([
        'Herons: Two here',
        'Herons (conflict copy): Two here',
        'Herons (conflict copy): Two there',
      ]);
    },
  );

  test('a rename in between does not make the text from there seen', () async {
    await start(paged: true);
    final editor = await overlap();
    editor.title = 'Egrets';
    await editor.save();
    await here.send();
    check(await here.notes()).unorderedEquals([
      'Egrets: Two there',
      'Herons (conflict copy): Two here',
    ]);

    await editor.write('Two here, three');
    check(await here.notes()).unorderedEquals([
      'Egrets: Two here, three',
      'Herons (conflict copy): Two here',
      'Egrets (conflict copy): Two there',
    ]);
  });

  test('a save that waited for another one makes no copy of it', () async {
    await start(paged: true);
    final editor = await here.open('n1');
    editor.text = 'Two';
    final first = editor.save();
    editor.text = 'Something else';
    await Future.wait([first, editor.save()]);
    check(await here.notes()).deepEquals(['Herons: Something else']);
  });

  group('a text from there is kept, though', () {
    test('a file was attached here in between', () async {
      await start(paged: true);
      final editor = await here.open('n1');
      editThere(md: 'Two there');
      await here.pull();
      await editor.attach('map');
      check(await here.notes()).single.startsWith('Herons: Two there');

      await editor.write('One and two');
      final notes = await here.notes();
      check(notes).length.equals(2);
      check(notes).any((note) => note.contains('Two there'));
      check(notes).any((note) => note.startsWith('Herons: One and two'));
    });

    test('it comes right after a save here', () async {
      await start(paged: true);
      final editor = await here.open('n1');
      final outside = Zone.current;
      late Future<void> merged;
      editor.onRead = () => outside.run(() {
        merged = here.container
            .read(noteLocksProvider)
            .runExclusive(
              'n1',
              () => here.db.notesDao.updateNoteWithOutbox(
                'n1',
                data: Value(
                  jsonEncode({
                    'content': {'json': null, 'html': '', 'md': 'Two there'},
                  }),
                ),
                localUpdatedAtNs: _t1,
                enqueue: false,
              ),
            );
      });
      await editor.write('Two');
      await merged;

      await editor.write('Two, three');
      check(await here.notes()).unorderedEquals([
        'Herons: Two, three',
        'Herons (conflict copy): Two there',
      ]);
    });

    test('the copy it goes to is being written in', () async {
      await start(paged: true);
      await overlap(sent: false);
      final rows = await here.db.select(here.db.notes).get();
      final note = rows.firstWhere((note) => !note.isConflictCopy);
      final copy = await here.open(
        rows.firstWhere((note) => note.isConflictCopy).id,
      );
      final outside = Zone.current;
      late Future<void> kept;
      copy.onRead = () => outside.run(() {
        kept = here.db.notesDao.keepInConflictCopy(
          note,
          {
            'content': {'json': null, 'html': '', 'md': 'Two there'},
          },
          beside: {
            'content': {'json': null, 'html': '', 'md': 'Two here, three'},
          },
        );
      });
      await copy.write('Two here, mine');
      await kept;
      check(await here.notes()).unorderedEquals([
        'Herons: Two there',
        'Herons (conflict copy): Two here, mine',
        'Herons (conflict copy): Two there',
      ]);
    });
  });

  test('a save that fails leaves the note and its copy as they were', () async {
    await start(paged: true);
    final editor = await overlap(sent: false);
    final before = await here.notes();
    await here.db.customStatement(
      "CREATE TRIGGER full BEFORE UPDATE ON notes WHEN NEW.id = 'n1' "
      "BEGIN SELECT RAISE(ABORT, 'full'); END",
    );
    await check(editor.write('Two here, three')).throws<Object>();
    check(await here.notes()).unorderedEquals(before);

    await here.db.customStatement('DROP TRIGGER full');
    await editor.save();
    check(await here.notes()).unorderedEquals([
      'Herons: Two here, three',
      'Herons (conflict copy): Two there',
    ]);
  });

  test('a copy is used again only if all of it is in the other text', () {
    Map<String, dynamic> says(
      String md, {
      String html = '',
      Object? json,
      List<String> files = const [],
    }) => {
      'content': {'json': json, 'html': html, 'md': md},
      'files': [
        for (final id in files) {'id': id},
      ],
    };
    final text = says(
      '- [ ] Herons at the weir: a <= b, 👩 and 🔬, 🇺🇳 🇨🇸\n\n'
      '[map](/api/v1/files/map/content)\n',
      files: ['def', 'abc'],
    );
    for (final (part, holds) in [
      (says('Herons at the weir'), true),
      (says('- [ ] Herons at the we\n'), true),
      (says('', files: ['abc']), true),
      (says(''), true),
      // A word, an order, a mark or a sign that isn't there.
      (says('Herons at the lake'), false),
      (says('weir at the Herons'), false),
      (says('- [x] Herons at the weir'), false),
      (says('a >= b'), false),
      (says('👩‍🔬'), false),
      (says('🇺🇸'), false),
      // Code there, and prose here.
      (says('    Herons at the weir'), false),
      // A file that isn't, or is listed here and attached there.
      (says('Herons', files: ['ab']), false),
      (says('Herons', files: ['abc', 'xyz']), false),
      (says('Herons', files: ['map']), true),
      // More than Markdown.
      (says('', html: '<p>Only here</p>'), false),
      (says('Herons', json: {'type': 'doc'}), false),
    ]) {
      check(because: '$part', noteTextHolds(text, part)).equals(holds);
    }
  });

  test(
    'ten saves in turn on two devices, each sent, keep every word',
    () async {
      await start(paged: true);
      final there = _Device(server);
      addTearDown(there.close);
      await there.pull();
      final editors = [await here.open('n1'), await there.open('n1')];
      final texts = ['Here', 'There'];
      for (var turn = 0; turn < 10; turn++) {
        final at = turn % 2;
        texts[at] += ' word$turn';
        await editors[at].write(texts[at]);
        await [here, there][at].send();
        check(editors[at].text).equals(texts[at]);
      }

      final copies = [
        for (final device in [here, there])
          for (final note in await device.db.select(device.db.notes).get())
            if (note.isConflictCopy) note.id,
      ];
      // One for each text that was replaced, as each copy was sent.
      check(copies).length.equals(9);
      // Every word is on the server.
      final all = [
        for (final id in ['n1', ...copies]) onServer(id),
      ].join(' ');
      for (var turn = 0; turn < 10; turn++) {
        check(all).contains('word$turn');
      }
    },
  );

  test('a conflict copy edited here and there has both texts, once', () async {
    await start(paged: true);
    await overlap();
    final copy = (await here.db.select(here.db.notes).get()).firstWhere(
      (note) => note.isConflictCopy,
    );
    final editor = await here.open(copy.id);
    await editor.write('Two here, mine');
    server
      ..tickNoteNs()
      ..updateNote(copy.id, {
        'title': copy.title,
        'data': {
          'content': {'json': null, 'html': '', 'md': 'Two here, theirs'},
        },
        'page_id': kNoteMainPageId,
      });
    await here.send();
    await here.pull();
    await here.send();

    check(await here.notes()).unorderedEquals([
      'Herons: Two there',
      'Herons (conflict copy): Two here, theirs',
      'Herons (conflict copy): Two here, mine',
    ]);
  });

  test('a text saved here leaves a title changed there', () async {
    await start(paged: true);
    final editor = await here.open('n1');
    await editor.write('Two');
    editThere(title: 'Grey herons');

    await here.send();

    check(onServer('n1')).equals('Grey herons: Two');
    check(await here.notes()).deepEquals(['Grey herons: Two']);
  });

  // As Open WebUI's editor stores them (`RichTextInput.svelte`).
  const written = {
    'a line without a line break': 'Three below the weir',
    'headings': '# Weir\n\nBelow it\n\n### Herons',
    'lists': '- One\n- Two\n  - Three\n\n1. Four\n2. Five',
    'checkboxes': '- [x] Count them\n- [ ] Write it down',
    'a table': '| Bird | Count |\n| --- | --- |\n| Heron | 3 |',
    'code, a quote and a rule': '```dart\nfinal n = 3;\n```\n\n> Quiet\n\n---',
    'marks and a link': '**Three** _grey_ ~~geese~~ [map](https://a.test)',
    'an underline and a picture': '<u>Three</u>\n\n![](https://a.test/h.png)',
  };
  for (final MapEntry(key: what, value: md) in written.entries) {
    for (final paged in [false, true]) {
      test('a note from the web with $what: a rename leaves the text, '
          '${paged ? 'with' : 'without'} pages', () async {
        final content = {
          'json': {'type': 'doc', 'content': []},
          'html': '<p>As the web wrote it</p>',
          'md': md,
        };
        await start(paged: paged, content: content);
        final editor = await here.open('n1');
        check(await editor.save()).equals(NoteSaveResult.unchanged);

        editor.title = 'Egrets';
        await editor.save();
        await here.send();
        check(onServer('n1')).equals('Egrets: $md');
        final stored = server.getNoteById('n1')!['data'] as Map;
        check(stored['content']).isA<Map>().deepEquals(content);

        editor.title = 'Swans';
        await editor.save();
        editThere(md: '$md and one more');
        await here.send();
        check(await here.notes()).deepEquals(['Swans: $md and one more']);

        // An edit of the text is one, and makes no copy by itself.
        final again = await here.open('n1');
        await again.write('${again.text}Written here');
        await here.send();
        final whole = 'Swans: $md and one more\n\nWritten here';
        check(await here.notes()).deepEquals([whole]);
        check(onServer('n1')).equals(whole);
        // Nor does the next.
        await again.write('${again.text}, twice');
        await here.send();
        check(await here.notes()).deepEquals(['$whole, twice']);
      });
    }
  }

  for (final paged in [false, true]) {
    test('a title saved here leaves a text changed there, '
        '${paged ? 'with' : 'without'} pages', () async {
      await start(paged: paged);
      final editor = await here.open('n1');
      editor.title = 'Egrets';
      await editor.save();
      editThere(md: 'Two there');

      await here.send();

      check(onServer('n1')).equals('Egrets: Two there');
      check(await here.notes()).deepEquals(['Egrets: Two there']);
    });
  }
}
