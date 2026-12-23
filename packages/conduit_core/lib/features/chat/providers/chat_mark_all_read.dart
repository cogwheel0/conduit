part of 'chat_providers.dart';

/// Mark All as Read for the account in charge, as Open WebUI's chat list
/// menu does: its active chats read, each through its own date. The
/// boundary is taken before the server is asked, so the device's own write
/// does not read news stored meanwhile (whether that news ends read follows
/// the server), and a mark of unread made meanwhile stays
/// ([ChatsDao.markAllRead]).
/// Open WebUI's server reads its own first (`POST /api/v1/chats/read`); a
/// refused one marks nothing here. A LibreChat account's chats and
/// on-device chats keep their read state here alone.
/// The notifications are listed before the boundary: one that arrives
/// between the two is left on a chat that reads as read, never taken from
/// one that doesn't.
Future<void> markAllConversationsRead(dynamic ref) async {
  final accountId = _readProvider(ref, settledActiveAccountIdProvider);
  if (_libreChatInCharge(ref)) {
    final db = _readProvider(ref, libreChatDatabaseProvider);
    if (db == null) throw StateError('No chat database for this account.');
    await db.chatsDao.markAllRead(await db.chatsDao.allReadBoundary());
    return;
  }
  final api = _readProvider(ref, apiServiceProvider);
  if (api == null) {
    final db = _readProvider(ref, directLocalDatabaseProvider);
    final shown = await notificationsDeliveredNow(ref);
    final boundary = await db.chatsDao.allReadBoundary();
    final read = await db.chatsDao.markAllRead(boundary);
    _clearAllRead(ref, read, ChatStorageKind.directLocal, accountId, shown);
    return;
  }
  // Held for the whole request, as for a mark of unread: a late answer
  // settles the account it was asked for.
  final db = _readProvider(ref, appDatabaseProvider);
  if (db == null) throw StateError('No chat database for this account.');
  // The account's own chats only, as the server reads them: with no
  // signed-in user known yet (a session still loading), nothing is asked.
  final ownerId = _readProvider(ref, currentUserProvider2)?.id;
  if (ownerId == null) {
    throw StateError('No signed-in user for this account yet.');
  }
  final lease = _readProvider(ref, databaseManagerProvider).tryAcquireLease(db);
  try {
    final shown = await notificationsDeliveredNow(ref);
    final boundary = await db.chatsDao.allReadBoundary(ownerId: ownerId);
    await _inReadStateOrder(
      ref,
      db,
      api,
      (client) => client.markAllConversationsRead(),
    );
    final read = await db.chatsDao.markAllRead(boundary);
    _clearAllRead(ref, read, ChatStorageKind.openWebUi, accountId, shown);
  } finally {
    await lease?.release();
  }
}

/// Whether Mark All as Read's [error] may pass if asked again: the server
/// could not be reached, did not answer in time, or failed (5xx).
bool markAllConversationsReadRetryable(Object error) {
  if (error is! DioException) return false;
  final status = error.response?.statusCode;
  return status == null || status >= 500;
}

/// Once Mark All as Read is stored, the chats it read lose the notifications
/// they had when it began ([shown]), in the account it was asked for. A chat
/// it skipped keeps them. A LibreChat account's have none to lose.
void _clearAllRead(
  dynamic ref,
  Iterable<String> chatIds,
  ChatStorageKind storage,
  String? accountId,
  List<DeliveredNotification> shown,
) => clearReadChatThreads(
  ref,
  [
    for (final id in chatIds)
      ChatStorageIdentity(rawId: id, storage: storage).scopedId,
  ],
  accountId,
  among: shown,
);
