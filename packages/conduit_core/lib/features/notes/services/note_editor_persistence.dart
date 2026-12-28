import 'dart:async';

import 'package:conduit_core/features/notes/services/deleted_note_draft_recovery.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/features/notes/utils/note_kept_text.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/services/worker_manager.dart';

bool noteEditorHasPage(Note note, String pageId) =>
    pageId == kNoteMainPageId ||
    (note.isMultiPage && note.data.pages.any((page) => page.id == pageId));

enum NoteSaveResult {
  unchanged,
  blocked,
  sessionChanged,
  stale,
  saved,
  failed,
  denied,
  missingPage,
}

/// The page and text captured before a write. A concurrent attachment may
/// have added links to the stored data by the time the note lock is taken.
final class NoteEditorWrite {
  NoteEditorWrite({
    required this.pageId,
    required this.draft,
    required this.linkBase,
    required this.untitled,
    this.namesText = true,
    this.seen,
  });

  final String pageId;
  final NoteDraftSnapshot draft;
  final String linkBase;
  final String untitled;

  /// Whether the text was edited. The editor writes Markdown its own way, so
  /// one that was not edited can still differ from the stored one, and saving
  /// it would be an edit nobody made.
  final bool namesText;

  /// What the editor showed as stored when this write began.
  final NoteSeen? seen;

  NoteEditorWrite _as({required NoteSeen? seen, required bool namesText}) =>
      NoteEditorWrite(
        pageId: pageId,
        draft: draft,
        linkBase: linkBase,
        untitled: untitled,
        namesText: namesText,
        seen: seen,
      );

  String resolvedTitle(String raw) =>
      raw.trim().isEmpty ? untitled : raw.trim();
  String get title => resolvedTitle(draft.title);

  /// The text as it is stored: what was not edited stays as it stood in the
  /// page the editor showed.
  late final String text = switch (seen) {
    final seen? => keepNoteText(source: seen.text, mine: draft.markdown),
    null => draft.markdown,
  };
  Map<String, dynamic> get data => namesText ? noteContentData(text) : const {};
  Map<String, dynamic> merge(Map<String, dynamic> existing) => namesText
      ? noteContentData(
          mergeNoteFileLinks(
            base: linkBase,
            stored: notePageMarkdown(existing, pageId),
            mine: text,
          ),
        )
      : const {};

  bool editedSince(NoteDraftSnapshot now) =>
      now.title.trim() != draft.title.trim() || now.markdown != draft.markdown;
}

enum NoteRefreshResult {
  stale,
  preserved,
  loaded,
  cleared,
  recovering,

  /// A save overlapped every read, so nothing was reloaded: try again.
  exhausted,
}

/// Persistence state of one open editor. The host owns the document and reads
/// its markdown only at save/refresh boundaries, never on each keystroke.
final class NoteEditorPersistence {
  NoteEditorPersistence({WorkerManager Function()? worker}) : _worker = worker;

  final WorkerManager Function()? _worker;

  /// From this length on, a page is read ahead of its first save.
  static const int _long = 2048;

  Timer? _timer;
  bool dirty = false;
  bool writeRefused = false;
  bool pageMissing = false;
  String savedMarkdown = '';
  String? _savedTitle;

  /// The stored Markdown the editor was given last for the page it shows, or
  /// saved itself since. Never what a write or an attachment merely found.
  String? _shownText;

  /// The text and the title the editor knows to be stored.
  ({String? text, String? title}) get known =>
      (text: _shownText, title: _savedTitle);
  int _refresh = 0;

  /// Moves on each save started and each change that ends every save under
  /// way ([_ended]).
  int _write = 0;

  /// Moves only on a change that ends every save under way: a refused
  /// write, a missing page, a recovery or a discard. A save started before
  /// one is never taken.
  int _ended = 0;

  /// The ticket of the newest save taken. An older save that commits after
  /// it is stale; one that commits while a newer save is still running is
  /// taken, as the newer one may yet fail.
  int _committed = 0;

  /// Saves between their write ticket and their result. A refresh read that
  /// overlaps one may return the row from before it commits.
  int _saving = 0;
  Completer<void>? _savesSettled;

  /// Whether at least one save is currently queued or persisting.
  bool get isSaving => _saving > 0;

  /// Tail of the serialized persistence queue while any write is in flight.
  /// Null when idle so the first save starts immediately without yielding.
  Future<void>? _persistTail;

  /// Offline-to-server id remaps observed for this open note, so a save
  /// queued under `local:X` before a remap still recognizes server id `X` as
  /// the same note and writes to `X`.
  final Map<String, String> _remaps = <String, String>{};

  /// Records that the open offline note [from] was remapped to server id [to].
  void noteRemapped({required String from, required String to}) {
    if (from == to || !from.startsWith('local:') || to.startsWith('local:')) {
      return;
    }
    _remaps[from] = to;
  }

  /// Resolves [noteId] through any remap observed for this editor.
  String resolveNoteId(String noteId) => _remaps[noteId] ?? noteId;

  /// Whether [currentId] refers to the same logical note as [capturedId],
  /// accounting for a `local:` to server-id remap while rejecting a null or
  /// different note.
  bool sameNote(String capturedId, String? currentId) =>
      currentId != null && resolveNoteId(capturedId) == currentId;

  /// Completes once no save is between its ticket and its result.
  Future<void> _settled() => _saving == 0
      ? Future<void>.value()
      : (_savesSettled ??= Completer<void>()).future;

  bool readOnly(NoteWriteAccess? access) =>
      writeRefused || pageMissing || access != NoteWriteAccess.allowed;

  void cancel() => _timer?.cancel();

  void schedule(Duration delay, void Function() action) {
    cancel();
    _timer = Timer(delay, action);
  }

  void debounce({required void Function() save, void Function()? retry}) =>
      schedule(const Duration(milliseconds: 800), retry ?? save);

  void _endSaves() {
    _write++;
    _ended++;
  }

  void refuseWrite() {
    cancel();
    _endSaves();
    writeRefused = true;
  }

  void keepMissingPage() {
    cancel();
    _endSaves();
    pageMissing = true;
    dirty = true;
  }

  void recovered(
    String markdown, {
    required String title,
    required String stored,
    required bool edited,
  }) {
    _endSaves();
    _refresh++;
    tookStored(markdown, title: title, stored: stored);
    pageMissing = false;
    writeRefused = false;
    dirty = edited;
  }

  void discard(void Function() forgetRetry) {
    cancel();
    forgetRetry();
    _endSaves();
    _refresh++;
    dirty = false;
    pageMissing = false;
  }

  /// The editor shows stored content, [stored], which it writes as
  /// [markdown], under [title]: that is what is saved now, so a later save
  /// compares against all of it together. Without [title], the one shown
  /// stays.
  void tookStored(String markdown, {required String stored, String? title}) {
    savedMarkdown = markdown;
    _shownText = stored;
    _savedTitle = title ?? _savedTitle;
    if (stored.length >= _long) unawaited(_readAhead(stored, markdown));
  }

  /// The first save reads the whole page, while the next letters are typed.
  Future<void> _readAhead(String stored, String markdown) async {
    final worker = _worker?.call();
    if (worker == null) return;
    try {
      rememberNoteTextPieces(
        await worker.schedule(noteTextPieces, (
          stored,
          markdown,
        ), debugLabel: 'note_read_ahead'),
      );
    } catch (_) {
      // The save reads the page itself.
    }
  }

  /// [markdown], the editor's, with what was not edited as it stands in the
  /// text the editor was given.
  String kept(String markdown) => switch (_shownText) {
    final shown? => keepNoteText(source: shown, mine: markdown),
    null => markdown,
  };

  /// Nothing is left to save, though the title shown, [title], is stored
  /// nowhere: its note is gone.
  void settle(String title) {
    cancel();
    _savedTitle = title;
    dirty = false;
  }

  /// The stored title may be one given to the note elsewhere since, which the
  /// editor doesn't show and has nothing to save against.
  bool changed(NoteDraftSnapshot draft, String storedTitle) =>
      draft.title != (_savedTitle ?? storedTitle) ||
      draft.markdown != savedMarkdown;

  /// A padded or empty title from storage need not be rewritten on exit.
  bool unsaved(NoteEditorWrite write, String storedTitle) {
    final saved = _savedTitle ?? storedTitle;
    return (write.draft.title != saved && write.title != saved) ||
        write.draft.markdown != savedMarkdown;
  }

  Future<bool> flush({
    required bool Function() open,
    required bool Function() unsavedText,
    required Future<void> Function() save,
    required void Function() retry,
  }) async {
    cancel();
    // Wait for any save already in flight before deciding nothing is left to
    // write: a commit landing now can move `savedMarkdown` away from the
    // current draft (for example, after the user restored earlier text).
    for (
      var round = 0;
      round < 3 && open() && (_saving > 0 || dirty || unsavedText());
      round++
    ) {
      if (_saving > 0) {
        await _settled();
        if (!open()) return false;
        if (!dirty && !unsavedText()) break;
      }
      await save();
    }
    if (!open()) return false;
    if (_saving == 0 && !dirty && !unsavedText()) return true;
    retry();
    return false;
  }

  Future<NoteSaveResult> save({
    required NoteEditorWrite write,
    required String storedTitle,
    required bool auto,
    required NoteWriteAccess access,
    required bool Function() currentSession,
    required bool Function() currentPage,
    required NoteDraftSnapshot Function() readDraft,
    required Future<Note?> Function(NoteEditorWrite) persist,
    required void Function(Note) accept,
    required Future<Note?> Function() readStored,
    required void Function(Note?) missing,
  }) async {
    if (pageMissing) return NoteSaveResult.blocked;
    final deferredUnchanged = auto && !changed(write.draft, storedTitle);
    // Only short-circuit an unchanged autosave when no save is in flight: a
    // running write can commit different text and make this draft dirty again.
    if (deferredUnchanged && _saving == 0) {
      dirty = false;
      return NoteSaveResult.unchanged;
    }
    if (readOnly(access)) return NoteSaveResult.blocked;
    if (!currentSession()) {
      cancel();
      return NoteSaveResult.sessionChanged;
    }
    // A deferred unchanged check waits for the in-flight write without
    // advancing `_write`, so an in-flight write that hits denied/missingPage
    // is not marked obsolete before this check learns whether it committed.
    final seenWrite = _write;
    var ticket = deferredUnchanged ? seenWrite : ++_write;
    final ended = _ended;
    _saving++;
    final previous = _persistTail;
    final gate = Completer<void>();
    _persistTail = gate.future;
    try {
      if (previous != null) {
        await previous;
        if (ended != _ended || ticket != _write || !currentPage()) {
          return NoteSaveResult.stale;
        }
        if (!currentSession()) {
          return NoteSaveResult.sessionChanged;
        }
        if (deferredUnchanged) {
          final current = readDraft();
          final committedTitle = _savedTitle ?? storedTitle;
          final currentDirty =
              current.markdown != savedMarkdown ||
              write.resolvedTitle(current.title) != committedTitle;
          if (write.editedSince(current)) {
            dirty = currentDirty;
            return NoteSaveResult.stale;
          }
          if (!currentDirty) {
            dirty = false;
            return NoteSaveResult.unchanged;
          }
          ticket = ++_write;
        }
      }
      return await _persist(
        ticket: ticket,
        ended: ended,
        write: write._as(
          namesText: write.draft.markdown != savedMarkdown,
          seen: switch (_shownText) {
            final text? => NoteSeen(
              title: _savedTitle ?? storedTitle,
              text: text,
            ),
            null => null,
          },
        ),
        currentSession: currentSession,
        currentPage: currentPage,
        readDraft: readDraft,
        persist: persist,
        accept: accept,
        readStored: readStored,
        missing: missing,
      );
    } finally {
      if (identical(_persistTail, gate.future)) {
        _persistTail = null;
      }
      gate.complete();
      if (--_saving == 0) {
        _savesSettled?.complete();
        _savesSettled = null;
      }
    }
  }

  Future<NoteSaveResult> _persist({
    required int ticket,
    required int ended,
    required NoteEditorWrite write,
    required bool Function() currentSession,
    required bool Function() currentPage,
    required NoteDraftSnapshot Function() readDraft,
    required Future<Note?> Function(NoteEditorWrite) persist,
    required void Function(Note) accept,
    required Future<Note?> Function() readStored,
    required void Function(Note?) missing,
  }) async {
    NoteSaveResult? obsolete() {
      if (ticket != _write || !currentPage()) return NoteSaveResult.stale;
      if (!currentSession()) return NoteSaveResult.sessionChanged;
      return null;
    }

    final Note? stored;
    try {
      stored = await persist(write);
      // For the write that waits for this one, too.
      if (stored != null &&
          write.namesText &&
          ended == _ended &&
          currentPage()) {
        _shownText = write.text;
      }
    } on NoteWriteDeniedException {
      final rejected = obsolete();
      if (rejected != null) return rejected;
      refuseWrite();
      return NoteSaveResult.denied;
    } on NotePageMissingException {
      final rejected = obsolete();
      if (rejected != null) return rejected;
      cancel();
      Note? replacement;
      try {
        replacement = await readStored();
      } catch (_) {
        // An unreadable row still leaves a draft with nowhere to save.
      }
      final superseded = obsolete();
      if (superseded != null) return superseded;
      final current = readDraft();
      if (replacement != null &&
          !noteEditorHasPage(replacement, write.pageId) &&
          current.markdown == savedMarkdown) {
        // The edit was undone while the save ran. The host can show main.
        dirty = write.resolvedTitle(current.title) != replacement.title;
        accept(replacement);
      } else {
        keepMissingPage();
        missing(replacement);
      }
      return NoteSaveResult.missingPage;
    }
    // A newer save still running does not make this one's commit stale:
    // the newer one may fail and leave this text stored.
    if (ended != _ended || ticket < _committed || !currentPage()) {
      return NoteSaveResult.stale;
    }
    if (!currentSession()) {
      return ticket == _write
          ? NoteSaveResult.sessionChanged
          : NoteSaveResult.stale;
    }
    if (stored == null) return NoteSaveResult.failed;
    _committed = ticket;
    savedMarkdown = write.draft.markdown;
    _savedTitle = write.title;
    dirty = write.editedSince(readDraft());
    accept(stored);
    return NoteSaveResult.saved;
  }

  /// A pull may remove the row even after the initial edit was flushed.
  /// In that case either the initial draft or later typing needs recovery.
  ///
  /// [target] names the note and page shown. It is taken after the flush, so
  /// a flush that resolves an offline note to its server row, or settles a
  /// removed page onto the main page, still refreshes; any later change, or
  /// a change of [session], makes the refresh stale.
  Future<NoteRefreshResult> refresh({
    required bool hadDraft,
    required bool Function() session,
    required Object? Function() target,
    required Future<void> Function() save,
    required Future<void> Function() pull,
    required Future<void> Function() reconcile,
    required Future<Note?> Function() read,
    required Future<void> Function() recover,
    required void Function(Note?) publish,
  }) async {
    final ticket = ++_refresh;
    if (dirty) {
      cancel();
      await save();
    }
    if (ticket != _refresh || !session()) return NoteRefreshResult.stale;
    final shown = target();
    bool active() => ticket == _refresh && session() && target() == shown;
    try {
      await pull();
      if (!active()) return NoteRefreshResult.stale;
      await reconcile();
    } catch (_) {
      // Even offline the local row can be newer than the editor.
    }
    // A read that overlaps a save may return the row from before it
    // commits, or miss a row a pull removed under it. Such a read is taken
    // again once the saves settle, a few times while typing goes on.
    Note? note;
    for (var reads = 0; ; reads++) {
      if (!active()) return NoteRefreshResult.stale;
      final beforeRead = _write;
      final savingDuringRead = _saving > 0;
      note = await read();
      if (!active()) return NoteRefreshResult.stale;
      if (beforeRead == _write && !savingDuringRead) break;
      if (reads == 2) return NoteRefreshResult.exhausted;
      await _settled();
    }
    if (note == null && (hadDraft || dirty)) {
      dirty = true;
      await recover();
      return NoteRefreshResult.recovering;
    }
    if (dirty) return NoteRefreshResult.preserved;
    publish(note);
    return note == null ? NoteRefreshResult.cleared : NoteRefreshResult.loaded;
  }
}
