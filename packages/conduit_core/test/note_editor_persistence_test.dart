import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/notes/services/note_editor_persistence.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/models/note.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  final data = jsonDecode(
    File('test/fixtures/note_editor_persistence.json').readAsStringSync(),
  ) as _Row;
  final initial = data['initial'] as _Row;
  final title = initial['storedTitle'] as String;
  final note = Note(id: 'tree', title: title, createdAt: 1, updatedAt: 1);
  List<_Row> rows(String key) => (data[key] as List).cast<_Row>();
  for (final row in rows('saves')) {
    test(
      'autosave ${row["result"]} ${row["events"]} ${row["dirty"]} ${row["session"]} ${row["readError"]}',
      () async {
        final events = <String>[];
        final state = NoteEditorPersistence()
          ..dirty = true
          ..savedMarkdown = initial['savedMarkdown'] as String;
        final edit = NoteEditorWrite(
          pageId: initial['pageId'] as String,
          draft: (
            title: row['title'] as String? ?? title,
            markdown: row['text'] as String,
          ),
          linkBase: state.savedMarkdown,
          untitled: initial['untitled'] as String,
        );
        var current = row['session'] != 'before';
        var samePage = true;
        final result = await state.save(
          write: edit,
          storedTitle: title,
          auto: true,
          access: NoteWriteAccess.values.byName(
            row['access'] as String? ?? 'allowed',
          ),
          currentSession: () => current,
          currentPage: () => samePage,
          readDraft: () => (
            title: edit.draft.title,
            markdown: row['laterText'] as String? ?? edit.draft.markdown,
          ),
          persist: (write) async {
            events.add('persist');
            expect(write.title, row['storedAs'] ?? title);
            current = row['session'] != 'during';
            if (row['refusedDuringWrite'] == true) state.refuseWrite();
            return switch (row['failure']) {
              'denied' => throw NoteWriteDeniedException(note.id),
              'missing' => throw NotePageMissingException(edit.pageId),
              'null' => null,
              _ => note,
            };
          },
          readStored: () async {
            events.add('read');
            samePage = row['switchOnRead'] != true;
            if (row['readError'] == true) throw StateError('unavailable');
            return row['storedMain'] == true ? note : null;
          },
          accept: (_) => events.add('accept'),
          missing: (_) => events.add('keep'),
        );
        expect(result.name, row['result']);
        expect(events, row['events']);
        expect(state.dirty, row['dirty']);
        expect(state.writeRefused, row['refused'] == true);
        expect(state.pageMissing, row['missing'] == true);
        expect(
          state.savedMarkdown,
          result == NoteSaveResult.saved
              ? row['text']
              : initial['savedMarkdown'],
        );
        if (state.writeRefused || state.pageMissing) {
          expect(state.readOnly(NoteWriteAccess.allowed), isTrue);
          state.recovered(
            edit.draft.markdown,
            title: title,
            stored: edit.draft.markdown,
            edited: true,
          );
          expect(state.readOnly(NoteWriteAccess.allowed), isFalse);
          expect(state.dirty, isTrue);
        }
      },
    );
  }

  for (final row in rows('refresh')) {
    test('refresh ${row["events"]} ${row["result"]}', () async {
      final state = NoteEditorPersistence()..dirty = row['initialEdit'] == true;
      final events = <String>[];
      var current = true;
      var shown = 'local:tree';
      final result = await state.refresh(
        hadDraft: state.dirty,
        session: () => current,
        target: () => shown,
        save: () async {
          events.add('save');
          state.dirty = false;
          if (row['remapOnSave'] == true) shown = 'tree';
        },
        pull: () async {
          events.add('pull');
          current = row['sessionChange'] != true;
          if (row['rebindDuringPull'] == true) shown = 'elm';
          if (row['offline'] == true) throw StateError('offline');
        },
        reconcile: () async {
          events.add('reconcile');
        },
        read: () async {
          events.add('read');
          if (row['editDuringRead'] == true) state.dirty = true;
          return row['deleted'] == true ? null : note;
        },
        recover: () async {
          expect(state.dirty, isTrue);
          events.add('recover');
        },
        publish: (stored) => events.add(stored == null ? 'clear' : 'load'),
      );
      expect(result.name, row['result']);
      expect(events, row['events']);
    });
  }

  test('a newer refresh supersedes an outstanding read', () async {
    final state = NoteEditorPersistence();
    final published = <String>[];
    final pending = Completer<Note?>();
    Future<NoteRefreshResult> load(Future<Note?> Function() read) =>
        state.refresh(
          hadDraft: false,
          session: () => true,
          target: () => null,
          save: () async {},
          pull: () async {},
          reconcile: () async {},
          read: read,
          recover: () async => fail('nothing to recover'),
          publish: (note) => published.add(note!.title),
        );
    final reading = Completer<void>();
    final old = load(() {
      reading.complete();
      return pending.future;
    });
    await reading.future;
    await load(() async => note.copyWith(title: 'Ash'));
    pending.complete(note);
    expect(await old, NoteRefreshResult.stale);
    expect(published, ['Ash']);
  });

  // A save starts during every read: none can be trusted, and the refresh
  // says it ran out, unlike one whose session or note changed.
  test('a refresh whose every read overlaps a save says it ran out', () async {
    final state = NoteEditorPersistence()..savedMarkdown = 'seed';
    Future<NoteSaveResult> saveTyped(String text) {
      final draft = (title: title, markdown: text);
      return state.save(
        write: NoteEditorWrite(
          pageId: kNoteMainPageId,
          draft: draft,
          linkBase: 'seed',
          untitled: 'Untitled',
        ),
        storedTitle: title,
        auto: true,
        access: NoteWriteAccess.allowed,
        currentSession: () => true,
        currentPage: () => true,
        readDraft: () => draft,
        persist: (_) async => note,
        accept: (_) {},
        readStored: () async => null,
        missing: (_) {},
      );
    }

    final saves = <Future<NoteSaveResult>>[];
    final result = await state.refresh(
      hadDraft: false,
      session: () => true,
      target: () => null,
      save: () async {},
      pull: () async {},
      reconcile: () async {},
      read: () async {
        saves.add(saveTyped('typed ${saves.length}'));
        return note;
      },
      recover: () async => fail('nothing to recover'),
      publish: (_) => fail('nothing is reloaded'),
    );
    await Future.wait(saves);

    expect(result, NoteRefreshResult.exhausted);
    expect(saves, hasLength(3));
  });

  // A save in flight across the refresh read: the read may predate its
  // commit, so it is read again once the save settles. [purged]: sync
  // removed the row, so the save stores nothing and the draft is recovered.
  for (final (commitAfterRead, purged) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    test(
      'a save in flight across the refresh read is read again once it settles '
      '(${commitAfterRead ? "settles after the read" : "commits during the read"}'
      '${purged ? ", row purged" : ""})',
      () async {
        final state = NoteEditorPersistence()
          ..dirty = true
          ..savedMarkdown = 'seed';
        final persisting = Completer<void>();
        final committed = Completer<Note?>();
        final draft = (title: title, markdown: 'bud');
        final saving = state.save(
          write: NoteEditorWrite(
            pageId: kNoteMainPageId,
            draft: draft,
            linkBase: 'seed',
            untitled: 'Untitled',
          ),
          storedTitle: title,
          auto: true,
          access: NoteWriteAccess.allowed,
          currentSession: () => true,
          currentPage: () => true,
          readDraft: () => draft,
          persist: (_) {
            persisting.complete();
            return committed.future;
          },
          accept: (_) {},
          readStored: () async => null,
          missing: (_) {},
        );
        await persisting.future;
        final events = <String>[];
        final read = Completer<void>();
        final preCommit = note.copyWith(title: 'Before save');
        final postCommit = note.copyWith(title: 'After save');
        var readCount = 0;
        Note? published;
        final refreshing = state.refresh(
          hadDraft: true,
          session: () => true,
          target: () => null,
          // The flush joins the save already running.
          save: () async {},
          pull: () async {},
          reconcile: () async {},
          read: () async {
            readCount++;
            events.add('read');
            if (!read.isCompleted) read.complete();
            if (!commitAfterRead && !committed.isCompleted) {
              committed.complete(postCommit);
            }
            if (readCount == 1) return preCommit;
            return purged ? null : postCommit;
          },
          recover: () async {
            expect(state.dirty, isTrue);
            events.add('recover');
          },
          publish: (stored) {
            published = stored;
            events.add(stored == null ? 'clear' : 'load');
          },
        );
        await read.future;
        if (commitAfterRead) committed.complete(purged ? null : postCommit);
        expect(
          await saving,
          purged ? NoteSaveResult.failed : NoteSaveResult.saved,
        );
        expect(
          await refreshing,
          purged ? NoteRefreshResult.recovering : NoteRefreshResult.loaded,
        );
        expect(events, ['read', 'read', if (purged) 'recover' else 'load']);
        expect(published?.title, purged ? null : 'After save');
        expect(state.savedMarkdown, purged ? 'seed' : 'bud');
      },
    );
  }

  // Each row: how the second queued save ends after the first commits, and
  // what both storage and the editor must then hold as saved.
  for (final (second, expected) in [
    ('fails', ['saved', 'failed', 'bud']),
    ('commits', ['saved', 'saved', 'leaf']),
    ('session', ['stale', 'sessionChanged', 'seed']),
  ]) {
    test('overlapping saves serialize and keep the last committed text '
        '(second $second)', () async {
      final state = NoteEditorPersistence()
        ..dirty = true
        ..savedMarkdown = 'seed';
      var session = true;
      var draft = (title: title, markdown: 'bud');
      final commits = {'bud': Completer<Note?>(), 'leaf': Completer<Note?>()};
      final entered = {'bud': Completer<void>(), 'leaf': Completer<void>()};
      final started = <String>[];
      final accepted = <String>[];
      Future<NoteSaveResult> start(String text) => state.save(
        write: NoteEditorWrite(
          pageId: kNoteMainPageId,
          draft: (title: title, markdown: text),
          linkBase: 'seed',
          untitled: 'Untitled',
        ),
        storedTitle: title,
        auto: true,
        access: NoteWriteAccess.allowed,
        currentSession: () => session,
        currentPage: () => true,
        readDraft: () => draft,
        persist: (_) {
          started.add(text);
          entered[text]!.complete();
          return commits[text]!.future;
        },
        accept: (_) => accepted.add(text),
        readStored: () async => null,
        missing: (_) {},
      );
      final first = start('bud');
      draft = (title: title, markdown: 'leaf');
      final next = start('leaf');
      expect(started, ['bud']);
      if (second == 'session') session = false;
      commits['bud']!.complete(note);
      expect((await first).name, expected[0]);
      if (second != 'session') {
        await entered['leaf']!.future;
        expect(started, ['bud', 'leaf']);
        commits['leaf']!.complete(second == 'fails' ? null : note);
      }
      expect((await next).name, expected[1]);
      expect(state.savedMarkdown, expected.last);
      expect(started, second == 'session' ? ['bud'] : ['bud', 'leaf']);
      expect(accepted, [
        if (expected[0] == 'saved') 'bud',
        if (expected[1] == 'saved') 'leaf',
      ]);
      // The draft is back at the text before both saves. It differs from
      // the committed text, so autosave must write it again.
      draft = (title: title, markdown: 'seed');
      expect(state.changed(draft, title), expected.last != 'seed');
    });
  }

  test('an older in-flight save cannot overwrite storage after a newer save commits', () async {
    final state = NoteEditorPersistence()
      ..dirty = true
      ..savedMarkdown = 'seed';
    var draft = (title: title, markdown: 'bud');
    var storedText = 'seed';
    var activePersists = 0;
    var maxConcurrentPersists = 0;
    final started = <String>[];
    final releaseBud = Completer<void>();
    final budEntered = Completer<void>();

    Future<NoteSaveResult> start(String text) => state.save(
      write: NoteEditorWrite(
        pageId: kNoteMainPageId,
        draft: (title: title, markdown: text),
        linkBase: 'seed',
        untitled: 'Untitled',
      ),
      storedTitle: title,
      auto: true,
      access: NoteWriteAccess.allowed,
      currentSession: () => true,
      currentPage: () => true,
      readDraft: () => draft,
      persist: (write) async {
        started.add(write.draft.markdown);
        if (write.draft.markdown == 'bud') budEntered.complete();
        activePersists++;
        if (activePersists > maxConcurrentPersists) {
          maxConcurrentPersists = activePersists;
        }
        try {
          // The older save is slow; the newer save would commit first if
          // both ran concurrently on an unserialized API-first path.
          if (write.draft.markdown == 'bud') {
            await releaseBud.future;
          }
          storedText = write.draft.markdown;
          return note;
        } finally {
          activePersists--;
        }
      },
      accept: (_) {},
      readStored: () async => null,
      missing: (_) {},
    );

    final first = start('bud');
    draft = (title: title, markdown: 'leaf');
    final next = start('leaf');
    await budEntered.future;
    expect(started, ['bud']);
    releaseBud.complete();

    expect(await next, NoteSaveResult.saved);
    expect(await first, NoteSaveResult.saved);
    expect(storedText, 'leaf');
    expect(maxConcurrentPersists, 1);
    expect(started, ['bud', 'leaf']);
    expect(state.savedMarkdown, 'leaf');

    // When two newer saves queue behind an in-flight write, the superseded
    // middle save is skipped without calling persist and the newest wins.
    final holdSecond = Completer<void>();
    final queuedStarted = <String>[];
    Future<NoteSaveResult> queue(String text) => state.save(
      write: NoteEditorWrite(
        pageId: kNoteMainPageId,
        draft: (title: title, markdown: text),
        linkBase: 'leaf',
        untitled: 'Untitled',
      ),
      storedTitle: title,
      auto: true,
      access: NoteWriteAccess.allowed,
      currentSession: () => true,
      currentPage: () => true,
      readDraft: () => draft,
      persist: (write) async {
        queuedStarted.add(write.draft.markdown);
        if (write.draft.markdown == 'stem') {
          await holdSecond.future;
        }
        storedText = write.draft.markdown;
        return note;
      },
      accept: (_) {},
      readStored: () async => null,
      missing: (_) {},
    );

    draft = (title: title, markdown: 'stem');
    final s1 = queue('stem');
    draft = (title: title, markdown: 'petal');
    final s2 = queue('petal');
    draft = (title: title, markdown: 'fruit');
    final s3 = queue('fruit');
    holdSecond.complete();
    expect(await s1, NoteSaveResult.saved);
    expect(await s2, NoteSaveResult.stale);
    expect(await s3, NoteSaveResult.saved);
    expect(queuedStarted, ['stem', 'fruit']);
    expect(storedText, 'fruit');
    expect(state.savedMarkdown, 'fruit');
  });

  test('a queued save captured under an offline id persists after remap to server id', () async {
    final state = NoteEditorPersistence()
      ..dirty = true
      ..savedMarkdown = 'seed';
    var currentNoteId = 'local:tree';
    var draft = (title: title, markdown: 'bud');
    final persistedIds = <String>[];
    var storedText = 'seed';
    final releaseFirst = Completer<void>();

    Future<NoteSaveResult> start(String text) {
      final capturedId = currentNoteId;
      return state.save(
        write: NoteEditorWrite(
          pageId: kNoteMainPageId,
          draft: (title: title, markdown: text),
          linkBase: 'seed',
          untitled: 'Untitled',
        ),
        storedTitle: title,
        auto: true,
        access: NoteWriteAccess.allowed,
        currentSession: () => true,
        currentPage: () => state.sameNote(capturedId, currentNoteId),
        readDraft: () => draft,
        persist: (write) async {
          if (write.draft.markdown == 'bud') {
            await releaseFirst.future;
          }
          persistedIds.add(state.resolveNoteId(capturedId));
          storedText = write.draft.markdown;
          return note;
        },
        accept: (_) {},
        readStored: () async => null,
        missing: (_) {},
      );
    }

    final first = start('bud');
    draft = (title: title, markdown: 'leaf');
    final queued = start('leaf');

    // An attachment update remaps the offline note to its server id while
    // the first save is still in flight.
    state.noteRemapped(from: 'local:tree', to: 'tree');
    currentNoteId = 'tree';
    releaseFirst.complete();

    expect(await first, NoteSaveResult.saved);
    expect(await queued, NoteSaveResult.saved);
    expect(persistedIds, ['tree', 'tree']);
    expect(storedText, 'leaf');
    expect(state.savedMarkdown, 'leaf');

    // An unrelated note or a deleted note (null) is still rejected.
    expect(state.sameNote('local:tree', 'elm'), isFalse);
    expect(state.sameNote('local:tree', null), isFalse);
    expect(state.sameNote('tree', 'elm'), isFalse);
  });

  test(
    'isSaving stays true across queued handoff until the active write finishes',
    () async {
      final state = NoteEditorPersistence()
        ..dirty = true
        ..savedMarkdown = 'seed';
      var draft = (title: title, markdown: 'bud');
      final gates = {'bud': Completer<void>(), 'leaf': Completer<void>()};
      final leafStarted = Completer<void>();

      Future<NoteSaveResult> start(String text) => state.save(
        write: NoteEditorWrite(
          pageId: kNoteMainPageId,
          draft: (title: title, markdown: text),
          linkBase: 'seed',
          untitled: 'Untitled',
        ),
        storedTitle: title,
        auto: true,
        access: NoteWriteAccess.allowed,
        currentSession: () => true,
        currentPage: () => true,
        readDraft: () => draft,
        persist: (write) async {
          if (write.draft.markdown == 'leaf' && !leafStarted.isCompleted) {
            leafStarted.complete();
          }
          await gates[write.draft.markdown]!.future;
          return note;
        },
        accept: (_) {},
        readStored: () async => null,
        missing: (_) {},
      );

      expect(state.isSaving, isFalse);
      final first = start('bud');
      expect(state.isSaving, isTrue);
      draft = (title: title, markdown: 'leaf');
      final next = start('leaf');
      expect(state.isSaving, isTrue);

      // Completing the first write hands off to the queued write: isSaving
      // must remain true even after the first save's continuation runs.
      gates['bud']!.complete();
      expect(await first, NoteSaveResult.saved);
      await leafStarted.future;
      expect(state.isSaving, isTrue);

      // An early-returning save does not clear the active write's indicator.
      final skipped = await state.save(
        write: NoteEditorWrite(
          pageId: kNoteMainPageId,
          draft: (title: title, markdown: 'petal'),
          linkBase: 'seed',
          untitled: 'Untitled',
        ),
        storedTitle: title,
        auto: true,
        access: NoteWriteAccess.denied,
        currentSession: () => true,
        currentPage: () => true,
        readDraft: () => draft,
        persist: (_) async => fail('blocked save should not persist'),
        accept: (_) {},
        readStored: () async => null,
        missing: (_) {},
      );
      expect(skipped, NoteSaveResult.blocked);
      expect(state.isSaving, isTrue);

      gates['leaf']!.complete();
      expect(await next, NoteSaveResult.saved);
      expect(state.isSaving, isFalse);
    },
  );

  for (final autosaveBeforeLeave in [true, false]) {
    test(
      'restoring earlier text while a save is in flight and leaving writes the restored text '
      '(${autosaveBeforeLeave ? "after autosave" : "directly on leave"})',
      () async {
        final state = NoteEditorPersistence()
          ..dirty = true
          ..savedMarkdown = 'A';
        var draft = (title: title, markdown: 'B');
        var storedText = 'A';
        final releaseB = Completer<void>();
        final bEntered = Completer<void>();
        final order = <String>[];

        NoteEditorWrite snapshot() => NoteEditorWrite(
          pageId: kNoteMainPageId,
          draft: draft,
          linkBase: state.savedMarkdown,
          untitled: 'Untitled',
        );

        Future<NoteSaveResult> autoSave() => state.save(
          write: snapshot(),
          storedTitle: title,
          auto: true,
          access: NoteWriteAccess.allowed,
          currentSession: () => true,
          currentPage: () => true,
          readDraft: () => draft,
          persist: (write) async {
            if (write.draft.markdown == 'B') {
              bEntered.complete();
              await releaseB.future;
              order.add('B stored');
            }
            storedText = write.draft.markdown;
            return note;
          },
          accept: (_) {},
          readStored: () async => null,
          missing: (_) {},
        );

        // Save of B starts and stays in flight.
        final savingB = autoSave();
        await bEntered.future;

        // User restores the original text A while B is still in flight.
        draft = (title: title, markdown: 'A');
        Future<NoteSaveResult>? autosaveA;
        if (autosaveBeforeLeave) {
          autosaveA = autoSave();
        }

        // User leaves the editor while B is still in flight.
        final leaving = state
            .flush(
              open: () => true,
              unsavedText: () => state.unsaved(snapshot(), title),
              save: () async {
                await autoSave();
              },
              retry: () => fail('should save restored text before leaving'),
            )
            .then((value) {
              order.add('left');
              return value;
            });

        releaseB.complete();
        expect(await savingB, NoteSaveResult.saved);
        if (autosaveA != null) {
          expect(await autosaveA, NoteSaveResult.saved);
        }
        expect(await leaving, isTrue);
        expect(
          order,
          ['B stored', 'left'],
          reason: 'cannot leave while the in-flight save of B has not settled',
        );
        expect(storedText, 'A');
        expect(state.savedMarkdown, 'A');
        expect(state.dirty, isFalse);
      },
    );
  }

  // The editor takes stored content renamed elsewhere after its own save
  // committed another title; a write then fails while a deferred autosave
  // waits behind it. The title shown is the stored one: nothing to write.
  test('taking stored content moves the saved title too', () async {
    final state = NoteEditorPersistence()
      ..dirty = true
      ..savedMarkdown = 'seed';
    var draft = (title: 'Kite plans', markdown: 'bud');
    final written = <String>[];
    final failing = Completer<Note?>();
    Future<NoteSaveResult> autoSave({required String storedTitle}) =>
        state.save(
          write: NoteEditorWrite(
            pageId: kNoteMainPageId,
            draft: draft,
            linkBase: state.savedMarkdown,
            untitled: 'Untitled',
          ),
          storedTitle: storedTitle,
          auto: true,
          access: NoteWriteAccess.allowed,
          currentSession: () => true,
          currentPage: () => true,
          readDraft: () => draft,
          persist: (write) {
            written.add('${write.title}: ${write.draft.markdown}');
            return write.draft.markdown == 'leaf'
                ? failing.future
                : Future<Note?>.value(note);
          },
          accept: (_) {},
          readStored: () async => null,
          missing: (_) {},
        );

    expect(await autoSave(storedTitle: title), NoteSaveResult.saved);
    // Renamed elsewhere; the editor takes the stored note.
    state.tookStored('bud', title: 'Kite festival', stored: 'bud');
    draft = (title: 'Kite festival', markdown: 'leaf');
    final failed = autoSave(storedTitle: 'Kite festival');
    draft = (title: 'Kite festival', markdown: 'bud');
    final deferred = autoSave(storedTitle: 'Kite festival');
    failing.complete(null);

    expect(await failed, NoteSaveResult.failed);
    expect(await deferred, NoteSaveResult.unchanged);
    expect(written, ['Kite plans: bud', 'Kite festival: leaf']);
  });

  test('a deferred unchanged autosave does not overwrite B with A after the user types B again', () async {
    final state = NoteEditorPersistence()
      ..dirty = true
      ..savedMarkdown = 'A';
    var draft = (title: title, markdown: 'B');
    var storedText = 'A';
    final releaseB = Completer<void>();
    final bEntered = Completer<void>();

    NoteEditorWrite snapshot() => NoteEditorWrite(
      pageId: kNoteMainPageId,
      draft: draft,
      linkBase: state.savedMarkdown,
      untitled: 'Untitled',
    );

    Future<NoteSaveResult> autoSave() => state.save(
      write: snapshot(),
      storedTitle: title,
      auto: true,
      access: NoteWriteAccess.allowed,
      currentSession: () => true,
      currentPage: () => true,
      readDraft: () => draft,
      persist: (write) async {
        if (write.draft.markdown == 'B') {
          bEntered.complete();
          await releaseB.future;
        }
        storedText = write.draft.markdown;
        return note;
      },
      accept: (_) {},
      readStored: () async => null,
      missing: (_) {},
    );

    // Save of B is in flight.
    final savingB = autoSave();
    await bEntered.future;

    // User briefly restores A (queuing the deferred unchanged autosave),
    // then types B again before B commits.
    draft = (title: title, markdown: 'A');
    final deferredA = autoSave();
    draft = (title: title, markdown: 'B');

    releaseB.complete();
    expect(await savingB, NoteSaveResult.saved);
    expect(await deferredA, NoteSaveResult.stale);
    expect(storedText, 'B');
    expect(state.savedMarkdown, 'B');
    expect(state.dirty, isFalse);

    // Leaving sees no unsaved changes and keeps B stored.
    final left = await state.flush(
      open: () => true,
      unsavedText: () => state.unsaved(snapshot(), title),
      save: () async {
        await autoSave();
      },
      retry: () => fail('nothing left to retry'),
    );
    expect(left, isTrue);
    expect(storedText, 'B');
  });

  test('debounce, recovery retry and discard', () {
    for (final row in rows('debounce')) {
      fakeAsync((clock) {
        final state = NoteEditorPersistence();
        final events = <String>[];
        state.debounce(
          save: () => events.add('save'),
          retry: row['retry'] == true ? () => events.add('retry') : null,
        );
        if (row['discard'] == true) state.discard(() => events.add('forget'));
        clock.elapse(Duration(milliseconds: row['elapsedMs'] as int));
        expect(events, row['events']);
        state.cancel();
      });
    }
  });
  test('back catches up or retains the unsaved editor', () async {
    for (final row in rows('leave')) {
      final state = NoteEditorPersistence()..dirty = true;
      var writes = 0;
      var retried = false;
      final leave = await state.flush(
        open: () => true,
        unsavedText: () => false,
        save: () async {
          if (++writes == row['cleanAfter']) state.dirty = false;
        },
        retry: () => retried = true,
      );
      expect(leave, row['leave']);
      expect(writes, row['writes']);
      expect(retried, !leave);
    }
  });
}
