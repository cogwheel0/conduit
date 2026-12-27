import 'package:conduit_core/database/app_database.dart';
import 'package:drift/drift.dart';

import 'chats_dao.dart';

/// A chat as the server lists it, without its messages.
typedef ListedChat = ({
  String id,
  String title,
  int createdAt,
  int updatedAt,
  int? lastReadAt,
  bool pinned,
  bool archived,
});

/// Chats the server has and this device lacks: stored as listed, their bodies
/// read later. The row is the note that its body is still to be read, so it
/// outlasts the app.
extension MissingChats on ChatsDao {
  /// Every chat held here, one deleted here whose delete the server has not
  /// taken yet included.
  Future<Set<String>> heldChatIds() async {
    final query = selectOnly(chats)..addColumns([chats.id]);
    return {for (final row in await query.get()) row.read(chats.id)!};
  }

  /// Those of [ids] that are not held here, nor deleted here since the server
  /// was asked for them at [readAt].
  Future<Set<String>> notHeld(Set<String> ids, {required int readAt}) async {
    if (ids.isEmpty) return const {};
    final query = selectOnly(chats)
      ..addColumns([chats.id])
      ..where(chats.id.isIn(ids));
    final held = {for (final row in await query.get()) row.read(chats.id)!};
    return {
      for (final id in ids)
        if (!held.contains(id) && !deletedAfterRead(id, readAt)) id,
    };
  }

  /// How many chats the server lists of those held here: [accountId]'s own that
  /// are not archived, one it was not told is deleted included.
  Future<int> listedChatCount(String accountId) async {
    final count = chats.id.count();
    final query = selectOnly(chats)
      ..addColumns([count])
      ..where(
        chats.archived.equals(false) &
            chats.id.like('local:%').not() &
            (chats.userId.isNull() | chats.userId.equals(accountId)),
      );
    return (await query.getSingle()).read(count) ?? 0;
  }

  /// Stores [listed], in one transaction, and returns how many were new. Left
  /// out are those stored meanwhile, and those deleted here since the list was
  /// read at [readAt] ([ChatEnvelopeChanges.beginServerRead]). Nothing is
  /// stored once [outdated].
  Future<int> storeListedChats(
    List<ListedChat> listed, {
    required int readAt,
    required bool Function() outdated,
  }) => transaction(() async {
    final held = await heldChatIds();
    if (outdated()) return 0;
    final missing = [
      for (final chat in listed)
        if (!held.contains(chat.id) && !deletedAfterRead(chat.id, readAt)) chat,
    ];
    await batch((batch) {
      batch.insertAll(chats, [
        for (final chat in missing)
          ChatsCompanion.insert(
            id: chat.id,
            title: chat.title,
            createdAt: chat.createdAt,
            updatedAt: chat.updatedAt,
            pinned: Value(chat.pinned),
            archived: Value(chat.archived),
            lastReadAt: Value(chat.lastReadAt),
            bodySynced: const Value(false),
            blobMeta: const Value('{}'),
          ),
      ]);
    });
    return missing.length;
  });

  /// The server's chats whose body was never read, newest first. An archived
  /// one is not among them: it is read when it is opened.
  Future<List<String>> chatIdsWithoutBody() async {
    final query = selectOnly(chats)
      ..addColumns([chats.id])
      ..where(
        chats.bodySynced.equals(false) &
            chats.archived.equals(false) &
            chats.deleted.equals(false) &
            chats.dirty.equals(false) &
            chats.id.like('local:%').not(),
      )
      ..orderBy([
        OrderingTerm.desc(chats.updatedAt),
        OrderingTerm(expression: chats.id),
      ]);
    return [for (final row in await query.get()) row.read(chats.id)!];
  }
}
