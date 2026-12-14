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
          state.recovered(edit.draft.markdown, edited: true);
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
        final refreshing = state.refresh(
          hadDraft: true,
          session: () => true,
          target: () => null,
          // The flush joins the save already running.
          save: () async {},
          pull: () async {},
          reconcile: () async {},
          read: () async {
            events.add('read');
            if (!read.isCompleted) read.complete();
            if (!commitAfterRead && !committed.isCompleted) {
              committed.complete(note);
            }
            return purged ? null : note;
          },
          recover: () async {
            expect(state.dirty, isTrue);
            events.add('recover');
          },
          publish: (stored) => events.add(stored == null ? 'clear' : 'load'),
        );
        await read.future;
        if (commitAfterRead) committed.complete(purged ? null : note);
        expect(
          await saving,
          purged ? NoteSaveResult.failed : NoteSaveResult.saved,
        );
        expect(
          await refreshing,
          purged ? NoteRefreshResult.recovering : NoteRefreshResult.loaded,
        );
        expect(events, ['read', 'read', if (purged) 'recover' else 'load']);
        expect(state.savedMarkdown, purged ? 'seed' : 'bud');
      },
    );
  }

  // Each row: the order the two overlapping saves settle, how the second
  // one ends, and what the editor must then hold as saved.
  for (final (order, second, expected) in [
    (['bud', 'leaf'], 'fails', ['saved', 'failed', 'bud']),
    (['bud', 'leaf'], 'commits', ['saved', 'saved', 'leaf']),
    (['leaf', 'bud'], 'commits', ['stale', 'saved', 'leaf']),
    (['bud', 'leaf'], 'session', ['stale', 'sessionChanged', 'seed']),
  ]) {
    test('overlapping saves keep the last committed text '
        '(${order.join(" then ")}, second $second)', () async {
      final state = NoteEditorPersistence()
        ..dirty = true
        ..savedMarkdown = 'seed';
      var session = true;
      var draft = (title: title, markdown: 'bud');
      final commits = {'bud': Completer<Note?>(), 'leaf': Completer<Note?>()};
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
        persist: (_) => commits[text]!.future,
        accept: (_) => accepted.add(text),
        readStored: () async => null,
        missing: (_) {},
      );
      final first = start('bud');
      draft = (title: title, markdown: 'leaf');
      final next = start('leaf');
      if (second == 'session') session = false;
      for (final text in order) {
        commits[text]!.complete(
          text == 'leaf' && second == 'fails' ? null : note,
        );
        await (text == 'bud' ? first : next);
      }
      expect([(await first).name, (await next).name], expected.take(2));
      expect(state.savedMarkdown, expected.last);
      expect(accepted, [
        for (final text in order)
          if (expected[text == 'bud' ? 0 : 1] == 'saved') text,
      ]);
      // The draft is back at the text before both saves. It differs from
      // the committed text, so autosave must write it again.
      draft = (title: title, markdown: 'seed');
      expect(state.changed(draft, title), expected.last != 'seed');
    });
  }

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
