import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'notes_providers.dart';

/// How a stored note stands: whether it holds words that its server doesn't
/// take ([noteRowHoldsUnsentDraft]), and whether it may be edited.
typedef StoredNoteStanding = ({bool unsent, bool mayEdit});

/// How note [id] stands, as that changes.
final storedNoteStandingProvider = StreamProvider.autoDispose
    .family<StoredNoteStanding, String>((ref, id) {
      final db = ref.watch(appDatabaseProvider);
      final accountId = ref.watch(
        currentUserProvider2.select((user) => user?.id),
      );
      return db == null
          ? Stream.value((unsent: false, mayEdit: false))
          : db.notesDao
                .watchNote(id)
                .map(
                  (row) => (
                    unsent:
                        row != null &&
                        noteRowHoldsUnsentDraft(row, accountId: accountId),
                    mayEdit:
                        row != null &&
                        noteRowWriteAccess(row, accountId: accountId) ==
                            NoteWriteAccess.allowed,
                  ),
                )
                .distinct();
    });

/// Gives up the words in note [id] that its server doesn't take, once the server
/// has answered: false, with nothing given up, where it can't be asked. A note
/// that is gone there, or that the account may no longer read, leaves nothing.
/// Nothing is sent meanwhile, also when the right to edit comes back just then:
/// a sync waits for the note's lock. What was stored since, the right being back,
/// stays.
Future<bool> discardUnsentNoteDraft(
  dynamic ref,
  AppDatabase db, {
  required String id,
  required String? accountId,
}) async {
  final owner = NoteMutationOwner.capture(ref);
  final api = owner.api;
  if (api == null || !identical(owner.db, db)) return false;
  final locks = ref.read(noteLocksProvider) as NoteLocks;
  final asked = await db.notesDao.getNote(id);
  return locks.runExclusive(id, () async {
    final row = await db.notesDao.getNote(id);
    // The words are what was chosen, whatever the right to edit is by now.
    final chosen =
        row != null &&
        (noteRowHoldsUnsentDraft(row, accountId: accountId) ||
            !row.deleted &&
                (row.dirtyTitle || row.dirtyData) &&
                row.title == asked?.title &&
                row.data == asked?.data);
    // Asked even when the app holds itself offline: it may not have noticed yet
    // that the server is back.
    Map<String, dynamic>? there;
    try {
      there = await api.getNoteById(id);
    } catch (error) {
      if (error is! DioException ||
          noteServerNotReached(error) ||
          !const {403, 404}.contains(error.response?.statusCode)) {
        return false;
      }
    }
    if (!owner.isCurrent(ref)) return false;
    if (!chosen) return true;
    await db.notesDao.dropRefusedDelete(id);
    if (there != null) {
      await db.notesDao.mergeServerNote(serverRaw: there, readerId: accountId);
    }
    return true;
  });
}

/// What a note of one's own was made of: the page it was written on, and what
/// the editor held of it, each the words kept and those it knew to be stored.
typedef KeptNoteWords = ({
  String pageId,
  Iterable<String> texts,
  Iterable<String> titles,
});

/// The words of note [id] that [keep] puts into a note of one's own are let go
/// of here, also when the right to edit has come back: they were taken out. A
/// sync waits meanwhile, and one under way is waited for: [keep] looks again
/// whether it still may. What the editor did not hold stays: other pages, and
/// words that another one has stored since. All of it does with none kept.
Future<T> takeNoteWordsOut<T>(
  dynamic ref,
  AppDatabase db,
  String id,
  Future<(T, KeptNoteWords?)> Function() keep,
) => (ref.read(noteLocksProvider) as NoteLocks).runExclusive(id, () async {
  final (made, kept) = await keep();
  try {
    if (kept != null) await _letGoOf(db, id, kept);
  } catch (error, stackTrace) {
    // They are kept all the same: failing here would have them kept twice.
    DebugLogger.error(
      'note-draft-drop-failed',
      scope: 'notes/draft',
      error: error,
      stackTrace: stackTrace,
      data: {'noteId': id},
    );
  }
  return made;
});

Future<void> _letGoOf(AppDatabase db, String id, KeptNoteWords kept) async {
  final row = await db.notesDao.getNote(id);
  if (row == null || row.deleted || !row.dirtyTitle && !row.dirtyData) return;
  bool among(Iterable<String> held, String stored) =>
      held.any((words) => words.trim() == stored.trim());
  final data = decodeNoteData(row.data);
  final pages = noteDirtyPageIds(data);
  final paged = noteDataIsMultiPage(data);
  // With none marked, an earlier build edited all of them as one text.
  if (row.dirtyData && paged && pages.isEmpty) return;
  final textGoes =
      row.dirtyData &&
      (!paged || pages.contains(kept.pageId)) &&
      among(kept.texts, notePageMarkdown(data, kept.pageId));
  final pagesLeft = [
    for (final page in pages)
      if (!textGoes || page != kept.pageId) page,
  ];
  final textStays =
      row.dirtyData && (!textGoes || paged && pagesLeft.isNotEmpty);
  final titleStays = row.dirtyTitle && !among(kept.titles, row.title);
  if (!textStays && !titleStays) {
    await db.notesDao.dropRefusedDelete(id);
  } else if (textGoes || row.dirtyTitle && !titleStays) {
    await db.notesDao.keepUnsentOnly(
      row,
      title: titleStays,
      text: textStays,
      data: paged ? {...data, kNoteDirtyPagesKey: pagesLeft} : data,
    );
  }
}
