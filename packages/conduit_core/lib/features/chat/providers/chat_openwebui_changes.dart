part of 'chat_providers.dart';

/// Moves Open WebUI chat [conversationId] into [folderId], or out of its
/// folder when null. Its date stays: Open WebUI leaves it alone from 0.12.5,
/// and a pull brings the one an older server gives it.
Future<void> moveOpenWebUiConversation(
  dynamic ref,
  String conversationId,
  String? folderId,
) async {
  final sync = _readProvider(ref, syncEngineProvider.notifier);
  String? missing;
  await _changeOpenWebUiChat<void>(
    ref,
    conversationId,
    request: (api, rawId) => api.moveConversationToFolder(rawId, folderId),
    store: (db, rawId, _) async {
      db.chatsDao.noteFolderSetHere(rawId, folderId);
      final rows = await db.chatsDao.updateEnvelope(
        rawId,
        folderId: Value(folderId),
      );
      if (rows == 0) missing = rawId;
    },
    show: (chat, _) => chat.copyWith(folderId: folderId),
    // One only the server holds, as its search finds, is fetched to be shown
    // in the folder: no pull looks at it again for a move.
    afterwards: () async {
      final chatId = missing;
      if (chatId == null) return;
      try {
        await sync.pullChatNow(chatId);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'moved-chat-not-fetched',
          scope: 'chat/providers',
          error: error,
          stackTrace: stackTrace,
        );
      }
    },
  );
}

/// Refuses the id of a chat kept on this device: its raw id may name another
/// chat on the server.
void _requireNotOnDevice(String conversationId) {
  final identity = ChatStorageIdentity.parse(conversationId);
  if (identity.storage == ChatStorageKind.directLocal ||
      identity.rawId.startsWith('direct-local:')) {
    throw StateError('A chat kept on this device is not on the server.');
  }
}

/// Makes [change], a change of Open WebUI chat [conversationId] on its server,
/// and notes it, under the chat's lock: a pull that read the server before
/// then writes nothing over the chat. Noted even when the request fails, which
/// may be after the server took it.
///
/// It goes as the account that asked, by its auth session, through the client
/// in use once the chat is free ([sendInOpenWebUiSession]), and waits for one
/// that is on its way. [before] runs first, still under the lock; [taken] then
/// writes what the server took to that account's database, which a lease keeps
/// open through an account switch until it has.
///
/// Gives the server's answer and the id the chat went by.
Future<({String id, T answer})> changeOpenWebUiChatOnServer<T>(
  dynamic ref,
  String conversationId,
  Future<T> Function(ApiService api, String rawId) change, {
  Future<void> Function(String rawId)? before,
  Future<void> Function(AppDatabase database, String rawId)? taken,
}) async {
  var rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final session = _readProvider(ref, openWebUiAuthSessionEpochProvider);
  if (_readProvider(ref, apiServiceProvider) == null) {
    rawId = await untilOpenWebUiClientBack(ref, session, rawId);
  }
  final AppDatabase? database = _readProvider(ref, appDatabaseProvider);
  final lease = database == null
      ? null
      : _readProvider(ref, databaseManagerProvider).tryAcquireLease(database);
  try {
    return await _inLockOfChat(
      _readProvider(ref, chatLocksProvider),
      database,
      rawId,
      (rawId) async {
        await before?.call(rawId);
        final answer = await sendInOpenWebUiSession(ref, session, (api) async {
          try {
            final answer = await change(api, rawId);
            if (database != null) await taken?.call(database, rawId);
            return answer;
          } finally {
            database?.chatsDao.noteEnvelopeChanged(rawId);
          }
        });
        return (id: rawId, answer: answer);
      },
    );
  } finally {
    await lease?.release();
  }
}

/// Runs [action] in the lock of the Open WebUI chat [rawId], with the id the
/// chat has once its turn comes: its creation may have reached the server
/// while it waited. The server's id has a lock of its own, which pulls take, so
/// the action then waits for that one instead.
Future<T> _inLockOfChat<T>(
  ChatLocks locks,
  AppDatabase? database,
  String rawId,
  Future<T> Function(String rawId) action,
) async {
  while (true) {
    String? moved;
    final done = await locks.runExclusive(rawId, () async {
      if (database != null && rawId.startsWith('local:')) {
        moved = await committedChatRemapTarget(database, rawId);
      }
      return moved == null ? (await action(rawId),) : null;
    });
    if (done != null) return done.$1;
    rawId = moved!;
  }
}

/// Makes [request], a change of Open WebUI chat [conversationId] on its
/// server, then stores its answer with [store] and shows it with [show], in
/// the same turn of the chat's lock: what writes the chat next shows its own.
/// A request that throws changes nothing here. The folders' listings are read
/// again last, once [afterwards] has stored what else the change needs.
///
/// The answer is stored whether the chat list holds the chat or not, as no
/// pull reads the chat again for a change that leaves its date alone, and
/// under the chat's lock with the request, so what is stored follows the
/// order the server took them in. It goes to the database of the account
/// that asked, leased through a switch to another account, but not to one
/// another session has taken over. Whose answer it is goes by the auth
/// session, never the client: a new route or new proxy cookies rebuild the
/// client within a session. The server's part comes first: a database that
/// cannot open (which leaves no lock either) or be written is only logged.
Future<T> _changeOpenWebUiChat<T>(
  dynamic ref,
  String conversationId, {
  required Future<T> Function(ApiService api, String rawId) request,
  required Future<void> Function(AppDatabase db, String rawId, T answer) store,
  required Conversation Function(Conversation chat, T answer) show,
  Future<void> Function()? afterwards,
}) async {
  _requireNotLibreChat(conversationId);
  _requireNotOnDevice(conversationId);
  var rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final session = _readProvider(ref, openWebUiAuthSessionEpochProvider);
  if (_readProvider(ref, apiServiceProvider) == null) {
    rawId = await untilOpenWebUiClientBack(ref, session, rawId);
  }
  bool current() =>
      identical(session, _readProvider(ref, openWebUiAuthSessionEpochProvider));
  void notStored(Object error, StackTrace stackTrace) => DebugLogger.error(
    'server-change-not-stored',
    scope: 'chat/providers',
    error: error,
    stackTrace: stackTrace,
  );
  AppDatabase? db;
  DatabaseLifetimeLease? lease;
  ChatLocks? locks;
  try {
    locks = _readProvider(ref, chatLocksProvider);
    db = _readProvider(ref, appDatabaseProvider);
    if (db != null) {
      lease = _readProvider(ref, databaseManagerProvider).tryAcquireLease(db);
    }
  } catch (error, stackTrace) {
    notStored(error, stackTrace);
  }
  bool inUse(AppDatabase database) {
    try {
      return identical(database, _readProvider(ref, appDatabaseProvider));
    } catch (_) {
      // The next account's, which could not open.
      return false;
    }
  }

  Future<T> change(String rawId) async {
    // A chat of another store can have the same id.
    final scopedId = ChatStorageIdentity(
      rawId: rawId,
      storage: ChatStorageKind.openWebUi,
    ).scopedId;
    final answer = await sendInOpenWebUiSession(
      ref,
      session,
      (api) => request(api, rawId),
    );
    try {
      if (db != null && (current() || !inUse(db))) {
        await store(db, rawId, answer);
      }
    } catch (error, stackTrace) {
      notStored(error, stackTrace);
    }
    if (!current()) return answer;
    _readProvider(ref, conversationsProvider.notifier).updateConversation(
      scopedId,
      (conversation) => show(conversation, answer),
      alreadyStored: true,
    );
    final active = _readProvider(ref, activeConversationProvider);
    if (_activeConversationMatchesSelection(active, scopedId)) {
      _readProvider(
        ref,
        activeConversationProvider.notifier,
      ).set(show(active!, answer));
    }
    return answer;
  }

  final T answer;
  try {
    answer = locks == null
        ? await change(rawId)
        : await _inLockOfChat(locks, db, rawId, change);
  } catch (error) {
    DebugLogger.log(
      'Error changing a chat on its server: $error',
      scope: 'chat/providers',
    );
    rethrow;
  } finally {
    await lease?.release();
  }
  if (current()) await afterwards?.call();
  if (!current()) return answer;
  _readProvider(
    ref,
    conversationsProvider.notifier,
  ).refreshFolderConversations();
  refreshConversationsCache(ref);
  return answer;
}

Future<String?> _changeOpenWebUiShareLink(
  dynamic ref,
  String conversationId,
  Future<String?> Function(ApiService api, String rawId) request,
) => _changeOpenWebUiChat(
  ref,
  conversationId,
  request: request,
  store: (db, rawId, link) =>
      db.chatsDao.updateEnvelope(rawId, shareId: Value(link)),
  show: (chat, link) => chat.copyWith(shareId: link),
);

/// Shares Open WebUI chat [conversationId], or updates the link it has.
/// Open WebUI answers with the chat, link and all, or refuses, so an answer
/// without a link is a failure and never means the chat has none. The link's
/// address is that of the client that published it.
Future<ChatShareLink> shareConversation(
  dynamic ref,
  String conversationId,
) async {
  late final String serverUrl;
  final shareId = await _changeOpenWebUiShareLink(ref, conversationId, (
    api,
    rawId,
  ) async {
    final shareId = await api.shareConversation(rawId);
    if (shareId == null || shareId.isEmpty) {
      throw StateError('Server did not return a share ID');
    }
    serverUrl = api.baseUrl;
    return shareId;
  });
  return (
    shareId: shareId!,
    url: buildChatShareUrl(serverUrl: serverUrl, shareId: shareId),
  );
}

Future<void> deleteSharedConversation(dynamic ref, String conversationId) =>
    _changeOpenWebUiShareLink(ref, conversationId, (api, rawId) async {
      await api.deleteSharedConversation(rawId);
      return null;
    });
