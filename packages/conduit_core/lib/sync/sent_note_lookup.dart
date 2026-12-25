import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_sent_creates.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:drift/drift.dart' show Value;

import 'id_remapper.dart';
import 'note_sync.dart' show kOpenWebUiNoteListPageSize;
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

/// What the creation of [note] sends as it is now.
SentNoteTry noteAsSent(NoteRow note) =>
    _asSent(note.title, decodeNoteData(note.data));

SentNoteTry _asSent(Object? title, Object? data) {
  final all = data is Map
      ? Map<String, dynamic>.from(data)
      : const <String, dynamic>{};
  return (
    title: noteCreateContentHash(
      title: title is String ? title : '',
      data: const {},
    ),
    text: noteCreateContentHash(title: '', data: all),
    data: legacyNoteCreateContentHash(title: '', data: all),
  );
}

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
/// earlier try made it there, else null. A look that could not be finished
/// throws: then nobody knows, and nothing may be sent. A note that an earlier
/// version tried to send has no mark to look for.
Future<Map<String, dynamic>?> findSentNote(
  SyncApiClient client,
  AppDatabase db,
  OutboxOp create, {
  required String? ownerId,
}) async {
  final after = sentNoteOf(create)?.after;
  if (after == null) return null;
  (Object, StackTrace)? unread;
  final seen = <String>{};
  pages:
  for (var page = 1; ; page++) {
    final (items, allowed) = await client.getNoteListRaw(page: page);
    if (!allowed) throw StateError('the notes may not be listed now');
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
      } catch (error, stackTrace) {
        // Not this account's to read, so not its own.
        if (error is SyncTerminalException && error.statusCode == 403) continue;
        // Not terminal for the note here: it waits for the next look.
        unread ??= (StateError('a note could not be read: $error'), stackTrace);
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
}) async => remapper.announce(
  await db.transaction(
    () => _adopt(db, remapper, create: create, raw: raw, readerId: readerId),
  ),
);

Future<RemapEvent?> _adopt(
  AppDatabase db,
  IdRemapper remapper, {
  required OutboxOp create,
  required Map<String, dynamic> raw,
  required String? readerId,
}) async {
  final localId = create.chatId!;
  final serverId = raw['id'] as String;
  final local = await db.notesDao.getNote(localId);
  final here = await db.notesDao.getNote(serverId);
  final createdAt = asNs(raw['created_at']) ?? 0;
  final updatedAt = asNs(raw['updated_at']) ?? createdAt;

  // What the server's note still shows of the try that made it was not changed
  // there, and what differs from that here is still to send.
  final tries = sentNoteOf(create)?.tries.toSet() ?? const <SentNoteTry>{};
  final there = _asSent(raw['title'], raw['data']);
  final made = _madeBy(tries, there);
  final now = local == null ? null : noteAsSent(local);
  final textChanged = made?.text != there.text;
  var title = false;
  var data = false;
  if (made != null && now != null) {
    title = now.title != made.title;
    data = now.data != made.data;
  }

  final moved = await remapper.moveNote(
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
  // Nobody knows which try made it: the note there stays as it is, and what may
  // never have reached it is kept in a copy.
  if (made == null &&
      now != null &&
      (now.title != there.title && tries.any((t) => t.title != now.title) ||
          now.data != there.data && tries.any((t) => t.data != now.data))) {
    await db.notesDao.spawnConflictCopy(local!.copyWith(id: serverId));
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
    // here. Level with it where the text here is the only one that has
    // changed: that needs no copy, and goes out under the title there.
    final level = data && !textChanged;
    final titleThere = raw['title'];
    await (db.update(db.notes)..where((t) => t.id.equals(serverId))).write(
      NotesCompanion(
        serverUpdatedAt: Value(level ? updatedAt : updatedAt - 1),
        title: level && !title && here?.dirtyTitle != true
            ? Value(titleThere is String ? titleThere : '')
            : const Value.absent(),
        // The merge keeps the pin of a note that is here already.
        isPinned: here == null && local?.dirtyPinned == false
            ? Value(raw['is_pinned'] == true)
            : const Value.absent(),
      ),
    );
  }
  if (!newer) {
    await db.notesDao.mergeServerNote(serverRaw: raw, readerId: readerId);
  }
  return moved;
}

/// Which of [tries], every one a create for the same note, made the server's
/// note, which now reads as [there]: the only one, or the only one that reads
/// the same. Pictures tell only where the server gives them back as they were
/// sent. Null when none is certain.
SentNoteTry? _madeBy(Set<SentNoteTry> tries, SentNoteTry there) {
  if (tries.contains(there)) return there;
  final alike = tries.length == 1
      ? tries
      : tries.where((t) => t.title == there.title && t.text == there.text);
  return alike.length == 1 ? alike.single : null;
}
