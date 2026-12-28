import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/providers/app_providers.dart';

import 'notes_providers.dart';

/// Whether note [id] holds words that its server doesn't take
/// ([noteRowHoldsUnsentDraft]), as that changes.
final noteHoldsUnsentDraftProvider = StreamProvider.autoDispose
    .family<bool, String>((ref, id) {
      final db = ref.watch(appDatabaseProvider);
      final accountId = ref.watch(
        currentUserProvider2.select((user) => user?.id),
      );
      return db == null
          ? Stream.value(false)
          : db.notesDao
                .watchNote(id)
                .map(
                  (row) =>
                      row != null &&
                      noteRowHoldsUnsentDraft(row, accountId: accountId),
                )
                .distinct();
    });

/// Gives up the words in note [id] that its server doesn't take, once the server
/// has answered: false, with nothing given up, where it can't be asked. A note
/// that is gone there, or that the account may no longer read, leaves nothing.
Future<bool> discardUnsentNoteDraft(
  dynamic ref,
  AppDatabase db, {
  required String id,
  required String? accountId,
}) async {
  final owner = NoteMutationOwner.capture(ref);
  final api = owner.api;
  if (api == null || !identical(owner.db, db)) return false;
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
  await dropUnsentNoteDraft(
    ref,
    db,
    id: id,
    accountId: accountId,
    there: there,
  );
  return true;
}

/// Page [pageId] of note [id] was kept as a note of its own: its unsent words
/// are let go of here. While other pages hold some too, all of them stay.
Future<void> dropKeptNoteDraft(
  dynamic ref,
  AppDatabase db,
  String id,
  String pageId,
  String? accountId,
) async {
  final row = await db.notesDao.getNote(id);
  if (row == null) return;
  final data = decodeNoteData(row.data);
  // A new title alone went into the kept note.
  if (row.dirtyData && noteDataIsMultiPage(data)) {
    final pages = noteDirtyPageIds(data);
    // With none marked, an earlier build edited all of them as one text.
    if (pages.isEmpty || pages.any((page) => page != pageId)) return;
  }
  await dropUnsentNoteDraft(ref, db, id: id, accountId: accountId);
}
