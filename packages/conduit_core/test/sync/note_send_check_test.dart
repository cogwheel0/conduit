/// A note edited here and somewhere else: what is sent looks at the server's
/// note first (#2469).
library;

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/notes_dao.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/note_adapter.dart';
import 'package:conduit_core/sync/note_sent_texts.dart';
import 'package:conduit_core/sync/note_sync.dart';
import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:conduit_core/testing/fake_open_webui_server.dart';
import 'package:conduit_core/testing/fake_sync_api_client.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

const _t1 = 1718000000 * 1000000000;
const _me = FakeOpenWebUiServer.userId;

/// A client whose answers to saves can get lost, and that can run something
/// between the look at the note and the save.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  bool loseAnswer = false;
  void Function()? beforeSave;

  @override
  Future<Map<String, dynamic>?> updateNote(
    String id,
    Map<String, dynamic> patch,
  ) async {
    final before = beforeSave;
    beforeSave = null;
    before?.call();
    server.tickNoteNs();
    final answer = await super.updateNote(id, patch);
    if (loseAnswer) throw TimeoutException('the answer got lost');
    return answer;
  }
}

void main() {
  late FakeOpenWebUiServer server;
  late _Client client;
  late AppDatabase db;
  late NoteLocks locks;
  late IdRemapper remapper;

  setUp(() {
    server = FakeOpenWebUiServer()..tickNoteNs(_t1);
    client = _Client(server);
    db = AppDatabase(NativeDatabase.memory());
    locks = NoteLocks();
    remapper = IdRemapper(db);
  });
  tearDown(() async {
    await remapper.dispose();
    await db.close();
  });

  NotePushSync push() => NotePushSync(
    client: client,
    db: db,
    noteLocks: locks,
    remapper: remapper,
    currentAccountId: () => _me,
    notePagesServer: () => server.notePagesEnabled,
  );

  Future<void> pull() => runPullFor(
    NoteAdapter(
      pull: NotePullSync(
        client: client,
        db: db,
        locks: locks,
        remapper: remapper,
        readerAccountId: () => _me,
      ),
      push: push(),
    ),
    db: db,
  );

  Future<void> send() => push().pushNoteUpdate('n1', const {});

  Future<void> seed(
    String md, {
    Map<String, dynamic>? data,
    String owner = _me,
  }) async {
    server.seedNote(
      id: 'n1',
      title: 'Herons',
      data:
          data ??
          {
            'content': {'json': null, 'html': '', 'md': md},
          },
      createdAt: _t1,
      updatedAt: _t1,
      extra: {'user_id': owner, 'write_access': true},
    );
    await pull();
  }

  Future<void> editHere({String? md, String? title, String? pageId}) =>
      locks.runExclusive('n1', () async {
        final row = (await db.notesDao.getNote('n1'))!;
        await db.notesDao.updateNoteWithOutbox(
          'n1',
          title: title == null ? const Value.absent() : Value(title),
          data: md == null
              ? const Value.absent()
              : Value(
                  jsonEncode(
                    applyNoteContentEdit(decodeNoteData(row.data), {
                      'content': {'json': null, 'html': '', 'md': md},
                    }, pageId: pageId),
                  ),
                ),
          localUpdatedAtNs: _t1 + 1,
          enqueue: true,
        );
      });

  void editThere({String? md, String? title, String? pageId}) {
    server.tickNoteNs();
    server.updateNote('n1', {
      'title': title ?? server.getNoteById('n1')!['title'],
      if (md != null)
        'data': {
          'content': {'json': null, 'html': '', 'md': md},
        },
      'page_id': ?pageId,
    });
  }

  String textThere([String pageId = kNoteMainPageId]) => notePageMarkdown(
    server.getNoteById('n1')!['data'] as Map<String, dynamic>,
    pageId,
  );

  Future<List<String>> here() async => [
    for (final note in await db.select(db.notes).get())
      '${note.title}: ${notePageMarkdown(decodeNoteData(note.data), kNoteMainPageId)}'
          '${note.dirtyData ? ' (to send)' : ''}',
  ];

  for (final paged in [false, true]) {
    group(paged ? 'with pages (0.12.5)' : 'without pages', () {
      setUp(() => server.notePagesEnabled = paged);

      test('both texts stay when the note was edited there too', () async {
        await seed('One');
        await editHere(md: 'Two here');
        editThere(md: 'Two there');

        await send();

        check(textThere()).equals('Two there');
        check(await here()).unorderedEquals([
          'Herons: Two there',
          'Herons$kNoteConflictCopySuffix: Two here (to send)',
        ]);
        check(client.updateNoteCalls).equals(0);
      });

      test('a title changed there stays, and so does the text here', () async {
        await seed('One');
        await editHere(md: 'Two');
        editThere(title: 'Grey herons');

        await send();

        check(server.getNoteById('n1')!['title']).equals('Grey herons');
        // Without pages the server doesn't tell what was changed.
        check(await here()).unorderedEquals(
          paged
              ? ['Grey herons: Two']
              : [
                  'Grey herons: One',
                  'Herons$kNoteConflictCopySuffix: Two (to send)',
                ],
        );
        check(textThere()).equals(paged ? 'Two' : 'One');
      });

      test('a title changed here goes out beside the copy', () async {
        await seed('One');
        await editHere(md: 'Two here', title: 'Egrets');
        editThere(md: 'Two there');

        await send();

        check(server.getNoteById('n1')!['title']).equals('Egrets');
        check(textThere()).equals('Two there');
        check(await here()).unorderedEquals([
          'Egrets: Two there',
          'Egrets$kNoteConflictCopySuffix: Two here (to send)',
        ]);
      });

      test('the same text on both sides makes no copy', () async {
        await seed('One');
        await editHere(md: 'Two');
        editThere(md: 'Two');

        await send();

        check(textThere()).equals('Two');
        check(await here()).deepEquals(['Herons: Two']);
      });

      test('a lost answer makes no copy of our own text', () async {
        await seed('One');
        await editHere(md: 'Two');
        client.loseAnswer = true;
        await check(send()).throws<TimeoutException>();
        // Written on meanwhile, and the answer gets lost again.
        await editHere(md: 'Two and three');
        await check(send()).throws<TimeoutException>();
        await editHere(md: 'Two, three and four');
        client.loseAnswer = false;

        await send();

        check(textThere()).equals('Two, three and four');
        check(await here()).deepEquals(['Herons: Two, three and four']);
      });

      test('a rename whose answer got lost makes no copy either', () async {
        await seed('One');
        await editHere(title: 'Egrets');
        client.loseAnswer = true;
        await check(send()).throws<TimeoutException>();
        await editHere(md: 'Two');
        client.loseAnswer = false;

        await send();

        check(server.getNoteById('n1')!['title']).equals('Egrets');
        check(textThere()).equals('Two');
        check(await here()).deepEquals(['Egrets: Two']);
      });

      test('a rename brings the text that was changed there', () async {
        await seed('One');
        await editHere(title: 'Egrets');
        editThere(md: 'Two there');

        await send();
        await pull();
        check(await here()).deepEquals(['Egrets: Two there']);

        // So the next edit here is made from it.
        await editHere(md: 'Two there and here');
        await send();
        check(textThere()).equals('Two there and here');
        check(await here()).deepEquals(['Egrets: Two there and here']);
      });

      test('a sync after a lost answer makes no copy either', () async {
        await seed('One');
        await editHere(md: 'Two');
        client.loseAnswer = true;
        await check(send()).throws<TimeoutException>();
        await editHere(md: 'Two and three');
        client.loseAnswer = false;

        await pull();
        check(await here()).deepEquals(['Herons: Two and three (to send)']);
        await send();
        check(textThere()).equals('Two and three');
      });

      test('one save after another reads the note once each', () async {
        await seed('One');
        client.noteFetchStarts.clear();
        for (final md in ['Two', 'Two and three']) {
          await editHere(md: md);
          await send();
        }
        check(client.noteFetchStarts).deepEquals(['n1', 'n1']);
        check(client.updateNoteCalls).equals(2);
        check(await here()).deepEquals(['Herons: Two and three']);
      });

      test('nothing is sent when the note cannot be read', () async {
        await seed('One');
        await editHere(md: 'Two here');
        editThere(md: 'Two there');
        client.failNoteIds.add('n1');

        await check(send()).throws<StateError>();

        check(client.updateNoteCalls).equals(0);
        check(await here()).deepEquals(['Herons: Two here (to send)']);
      });

      test('a note deleted there keeps the edit here', () async {
        await seed('One');
        await editHere(md: 'Two here');
        client.nullNoteIds.add('n1');

        await send();

        check(client.updateNoteCalls).equals(0);
        check(await here()).deepEquals(['Herons: Two here (to send)']);
      });
    });
  }

  test('both texts of a note shared with this account stay, and so does its '
      'write access', () async {
    await seed('One', owner: 'user-2');
    await editHere(md: 'Two');
    await send();
    final kept = decodeJsonMap((await db.notesDao.getNote('n1'))!.rawExtra);
    check(kept['write_access']).equals(true);
    check(kept.keys).not((it) => it.contains(kNoteSentTextsKey));

    await editHere(md: 'Three here');
    editThere(md: 'Three there');
    await send();

    check(textThere()).equals('Three there');
    check(await here()).unorderedEquals([
      'Herons: Three there',
      'Herons$kNoteConflictCopySuffix: Three here (to send)',
    ]);
  });

  group('a note with two pages', () {
    setUp(() async {
      server.notePagesEnabled = true;
      await seed(
        '',
        data: {
          'pages': [
            for (final (id, md) in [('main', 'One'), ('p2', 'Two')])
              {
                'id': id,
                'title': 'Page',
                'content': {'json': null, 'html': '', 'md': md},
              },
          ],
        },
      );
    });

    test('edits of different pages both stay, without a copy', () async {
      await editHere(md: 'One here', pageId: 'main');
      editThere(md: 'Two there', pageId: 'p2');

      await send();

      check(textThere('main')).equals('One here');
      check(textThere('p2')).equals('Two there');
      check(await here()).length.equals(1);
    });
  });

  test(
    'a page changed between the look and the save is not replaced',
    () async {
      server.notePagesEnabled = true;
      await seed('One');
      await editHere(md: 'Two here');
      client.beforeSave = () => editThere(md: 'Two there');

      await check(send()).throws<Object>();
      check(textThere()).equals('Two there');

      await send();
      check(textThere()).equals('Two there');
      check(await here()).unorderedEquals([
        'Herons: Two there',
        'Herons$kNoteConflictCopySuffix: Two here (to send)',
      ]);
    },
  );
}
