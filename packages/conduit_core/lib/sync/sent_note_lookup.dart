import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_sent_creates.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:drift/drift.dart' show Value;

import 'id_remapper.dart';
import 'note_sync.dart' show kNotePullOverlapNs, kOpenWebUiNoteListPageSize;
import 'sync_api_client.dart';

/// The key in a server note's `meta` that names the note as it was created on
/// this device. Open WebUI keeps what it doesn't know there, and shows it to
/// nobody.
const kNoteCreatedAsKey = 'conduit_id';

/// The id server note [raw] was created under on some device, if it says.
String? noteCreatedAs(Map<String, dynamic> raw) => switch (raw['meta']) {
  {kNoteCreatedAsKey: final String id} => id,
  _ => null,
};

/// Fingerprints of the title and of all else, pictures too, that [note]'s
/// creation sends.
String noteTitleHash(NoteRow note) =>
    legacyNoteCreateContentHash(title: note.title, data: const {});
String noteDataHash(NoteRow note) =>
    legacyNoteCreateContentHash(title: '', data: decodeNoteData(note.data));

/// Whether server note [raw] is the one that [create] made: by its mark or,
/// without one, by what it says, if an earlier version tried to send it. That
/// left no mark, and this one always does.
bool isSentNote(Map<String, dynamic> raw, OutboxOp create) =>
    switch (noteCreatedAs(raw)) {
      final createdAs? => createdAs == create.chatId,
      null =>
        create.attempts > 0 &&
            sentNoteOf(create) == null &&
            noteCreateContentHashesFromServer(raw).contains(create.contentHash),
    };

/// The server's copy of the note that [create] is about to send, when an
/// earlier try made it there, else null. A failed read throws: then nobody
/// knows, and nothing may be sent.
Future<Map<String, dynamic>?> findSentNote(
  SyncApiClient client,
  AppDatabase db,
  OutboxOp create,
  NoteRow local, {
  required String? ownerId,
}) async {
  final sent = sentNoteOf(create);
  if (sent == null && create.attempts == 0) return null;
  // An earlier version left only this device's date, a day of doubt between
  // the two clocks.
  final after = sent?.after ?? local.createdAt - 24 * 3600 * 1000000000;
  (Object, StackTrace)? unread;
  final seen = <String>{};
  pages:
  for (var page = 1; ; page++) {
    final (items, _) = await client.getNoteListRaw(page: page);
    final before = seen.length;
    for (final item in items) {
      final id = item['id'];
      if (id is! String || !seen.add(id)) continue;
      if ((asNs(item['updated_at']) ?? after) < after) break pages;
      if ((asNs(item['created_at']) ?? after) < after) continue;
      final here = await db.notesDao.getNote(id);
      if (here != null && !isSentNote(noteRowToServer(here), create)) continue;
      final Map<String, dynamic>? raw;
      try {
        raw = await client.getNoteRaw(id);
      } on SyncTerminalException {
        // Not this account's to read, so not its own.
        continue;
      } catch (error, stackTrace) {
        unread ??= (error, stackTrace);
        continue;
      }
      if (raw != null &&
          noteOwnerId(raw) == ownerId &&
          isSentNote(raw, create)) {
        return raw;
      }
    }
    if (items.length < kOpenWebUiNoteListPageSize || seen.length == before) {
      break;
    }
  }
  if (unread case (final error, final stackTrace)?) {
    Error.throwWithStackTrace(error, stackTrace);
  }
  return null;
}

/// Gives the note here the id of server note [raw], which [create] made. What
/// was changed here since it was sent is still to send, and the usual merge
/// settles it with what was changed there. A pull may have stored the server's
/// copy already, which may have been edited here too. Caller holds both ids'
/// locks.
Future<void> adoptSentNote(
  AppDatabase db,
  IdRemapper remapper, {
  required OutboxOp create,
  required Map<String, dynamic> raw,
  String? readerId,
}) => db.transaction(() async {
  final localId = create.chatId!;
  final serverId = raw['id'] as String;
  final local = await db.notesDao.getNote(localId);
  final here = await db.notesDao.getNote(serverId);
  final createdAt = asNs(raw['created_at']) ?? 0;
  final updatedAt = asNs(raw['updated_at']) ?? createdAt;
  // The server stamps the two one after the other as it creates a note.
  final changedThere = updatedAt - createdAt > kNotePullOverlapNs;

  // One known by its fingerprint reads as the server's copy does. One that
  // arrived late can be an earlier try than the last one noted.
  final sent = sentNoteOf(create);
  var title = false;
  var data = false;
  if (local != null && sent != null) {
    title =
        noteTitleHash(local) != sent.title ||
        !changedThere && local.title != raw['title'];
    data =
        noteDataHash(local) != sent.data ||
        !changedThere && !_readsTheSame(local, raw);
  }

  await remapper.remapNote(
    localId: localId,
    serverId: serverId,
    serverCreatedAt: createdAt,
    serverUpdatedAt: updatedAt,
  );
  final newer = (here?.serverUpdatedAt ?? 0) > updatedAt;
  // The copy here has a text of its own to keep.
  final held = here != null && (here.dirtyData || here.deleted || newer);
  if (data && held) {
    await db.notesDao.spawnConflictCopy(
      here.copyWith(title: local!.title, data: local.data),
    );
  }
  title = title && !(here != null && (here.dirtyTitle || here.deleted));
  data = data && !held;
  if (title || data) {
    await db.notesDao.updateNoteWithOutbox(
      serverId,
      title: title ? Value(local!.title) : const Value.absent(),
      data: data ? Value(local!.data) : const Value.absent(),
      localUpdatedAtNs: local!.updatedAt,
      enqueue: true,
    );
  }
  if (!held) {
    // Just behind the server's note, so that all is taken but what was changed
    // here; level with it where only the text here has changed.
    await (db.update(db.notes)..where((t) => t.id.equals(serverId))).write(
      NotesCompanion(
        serverUpdatedAt: Value(
          data && !changedThere ? updatedAt : updatedAt - 1,
        ),
      ),
    );
  }
  if (!newer) {
    await db.notesDao.mergeServerNote(serverRaw: raw, readerId: readerId);
  }
});

bool _readsTheSame(NoteRow note, Map<String, dynamic> raw) {
  String hash(Map<String, dynamic> data) =>
      noteCreateContentHash(title: '', data: data);
  final there = raw['data'];
  return hash(decodeNoteData(note.data)) ==
      hash(there is Map ? Map<String, dynamic>.from(there) : const {});
}
