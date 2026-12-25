/// A note open in an editor here while it is changed somewhere else (#2469),
/// from the editor's save to the server.
library;

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/services/note_editor_persistence.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/features/notes/utils/note_file_cards.dart';
import 'package:conduit_core/features/notes/utils/note_persistence.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/testing/fake_open_webui_server.dart';
import 'package:conduit_core/testing/fake_sync_api_client.dart';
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
    persistence.tookStored(text, title: title);
  }

  final _Device device;
  final persistence = NoteEditorPersistence();
  Note note;
  String title;
  late String text;
  late String linkBase;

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
        dataFrom: edit.merge,
        pageId: edit.pageId,
      ),
      accept: (stored) {
        note = stored;
        linkBase = _stored(stored);
      },
      readStored: () async => null,
      missing: (_) {},
    );
  }

  Future<void> write(String next) {
    text = next;
    return save();
  }
}

void main() {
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
        check(await here.notes()).deepEquals(['Swans: ${again.text}']);
        check(onServer('n1')).equals('Swans: ${again.text}');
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
