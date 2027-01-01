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
  var stored = folderId;
  final here = await _changeOpenWebUiChatHere(
    ref,
    conversationId,
    write: (db, rawId) async {
      stored = await db.chatsDao.moveWithOutbox(rawId, folderId);
    },
    show: (chat) => chat.copyWith(
      folderId: stored,
      archived: chat.archived && stored == null,
    ),
  );
  if (here != null) return;
  await _changeOpenWebUiChat<void>(
    ref,
    conversationId,
    request: (api, rawId) => api.moveConversationToFolder(rawId, folderId),
    store: (db, rawId, _) async {
      // The folder may have been deleted here while the move was out.
      stored = db.foldersDao.folderToStore(folderId);
      db.chatsDao.noteFolderSetHere(rawId, stored);
      final rows = await db.chatsDao.updateEnvelope(
        rawId,
        folderId: Value(stored),
      );
      if (rows == 0) missing = rawId;
    },
    show: (chat, _) => chat.copyWith(folderId: stored),
    afterwards: () => _fetchMissingChat(sync, missing),
  );
}

/// Fetches [chatId], which only the server holds, as its search finds, to be
/// listed as it was changed there: no pull looks at it for a change that leaves
/// its date alone.
Future<void> _fetchMissingChat(SyncEngine sync, String? chatId) async {
  if (chatId == null) return;
  try {
    await sync.pullChatNow(chatId);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'changed-chat-not-fetched',
      scope: 'chat/providers',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// [send], and the chat fetched after it when it is not on this device.
Future<String> _archiveThere(dynamic ref, Future<String> Function() send) {
  final sync = _readProvider(ref, syncEngineProvider.notifier);
  return OpenWebUiAccountHold.during(ref, (account) async {
    final id = await send();
    if (account.isCurrent &&
        await account.database?.chatsDao.getChat(id) == null) {
      await _fetchMissingChat(sync, id);
    }
    return id;
  });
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

/// Makes [request], a change of Open WebUI chat [conversationId] on its
/// server, under the chat's lock: what is stored follows the order the server
/// took the changes in, and what writes the chat next shows its own. A pull
/// that read the server before then writes nothing over the chat; that is
/// noted even when the request fails, which may be after the server took it.
///
/// Everything after the first wait goes by the account that asked
/// ([OpenWebUiAccountHold]). [before] runs once the chat is free, for that
/// account only; [store] writes the answer to its database; [show] then shows
/// it, while the account is in charge. A request that throws stores and shows
/// nothing.
///
/// A stored chat the server does not have yet is changed by [unsent] instead,
/// when given, and nothing is requested.
///
/// Gives the server's answer and the id the chat went by.
Future<({String id, T answer})> changeOpenWebUiChatOnServer<T>(
  dynamic ref,
  String conversationId,
  Future<T> Function(ApiService api, String rawId) request, {
  Future<void> Function(String rawId)? before,
  Future<void> Function(AppDatabase database, String rawId, T answer)? store,
  void Function(String rawId, T answer)? show,
  Future<T> Function(AppDatabase database, String rawId)? unsent,
}) async {
  _requireNotLibreChat(conversationId);
  _requireNotOnDevice(conversationId);
  return OpenWebUiAccountHold.during(ref, (account) {
    Future<({String id, T answer})> change(String rawId) async {
      if (before != null) {
        // The client can have gone while the chat was waited for, and the
        // account's database with it.
        await account.send((_) async {});
        account.require();
        await before(rawId);
      }
      final database = account.database;
      if (unsent != null &&
          database != null &&
          rawId.startsWith('local:') &&
          await database.chatsDao.getChat(rawId) != null) {
        account.require();
        final answer = await unsent(database, rawId);
        if (account.isCurrent) show?.call(rawId, answer);
        return (id: rawId, answer: answer);
      }
      final answer = await account.send((api) async {
        try {
          return await request(api, rawId);
        } finally {
          account.database?.chatsDao.noteEnvelopeChanged(rawId);
        }
      });
      if (store != null) {
        await account.store((database) => store(database, rawId, answer));
      }
      if (account.isCurrent) show?.call(rawId, answer);
      return (id: rawId, answer: answer);
    }

    final rawId = ChatStorageIdentity.parse(conversationId).rawId;
    final ChatLocks locks;
    try {
      locks = _readProvider(ref, chatLocksProvider);
    } catch (_) {
      // A database that cannot open leaves no locks either.
      return change(rawId);
    }
    return _inLockOfChat(locks, account.database, rawId, change);
  });
}

/// Deletes [messageIds] of Open WebUI chat [conversationId], and all that is
/// [shown] as deleted, from this device, and has the outbox tell the server
/// ([UnsentChatDeletes.deleteMessagesHere]). Gives the id the chat went by.
/// Null, and nothing done, for a chat that is not whole on this device or not
/// the account's own: only the server can say whether that may be.
Future<String?> deleteOpenWebUiMessagesHere(
  dynamic ref,
  String conversationId,
  List<String> messageIds, {
  required Set<String> shown,
}) => OpenWebUiAccountHold.during(ref, (account) async {
  final database = account.database;
  if (database == null) return null;
  final chats = database.chatsDao;
  String? title;
  final id = await _inLockOfChat(
    _readProvider(ref, chatLocksProvider),
    database,
    ChatStorageIdentity.parse(conversationId).rawId,
    (rawId) async {
      account.require();
      final chat = await chats.getChat(rawId);
      if (chat == null ||
          !chat.bodySynced ||
          isReadOnlySharedOwner(
            chat.userId,
            _readProvider(ref, currentUserProvider2)?.id,
          )) {
        return null;
      }
      await chats.deleteMessagesHere(rawId, messageIds, shown: shown);
      title = (await chats.getChat(rawId))?.title;
      return rawId;
    },
  );
  if (id == null || !account.isCurrent) return id;
  // Its first question names a chat not sent yet, and may be gone.
  if (title case final title?) {
    _readProvider(ref, conversationsProvider.notifier).showTitle(id, title);
  }
  if (!id.startsWith('local:')) {
    final sync = _readProvider(ref, syncEngineProvider.notifier);
    // The account may leave, and its database close, while this runs.
    sync.drainNowForDatabase(database).ignore();
  }
  return id;
});

/// Changes Open WebUI chat [conversationId] here, at once, and has the outbox
/// tell the server: now, or once it can be reached. What the server refuses
/// goes back ([RefusedChatChanges]).
///
/// [write] stores the change and queues it, in one transaction and without the
/// chat's lock, which whatever is being sent of the chat holds until the server
/// has answered. [show] is the chat with the change, for the list and the open
/// chat.
///
/// Gives the id the chat went by; null, with nothing done, for a chat that is
/// not on this device or is somebody else's: only the server can say whether
/// that one may be changed. The account that asked is still in charge then:
/// throws [OpenWebUiAccountChangedException] when it isn't.
Future<String?> _changeOpenWebUiChatHere(
  dynamic ref,
  String conversationId, {
  required Future<void> Function(AppDatabase database, String rawId) write,
  required Conversation Function(Conversation chat) show,
}) async {
  _requireNotLibreChat(conversationId);
  _requireNotOnDevice(conversationId);
  return _hereOrAsSameAccount(ref, (account, database) async {
    Future<String?> change(String asked) => database.transaction(() async {
      account.require();
      final rawId = await committedChatRemapTarget(database, asked) ?? asked;
      if (!_isOwnChat(ref, await database.chatsDao.getChat(rawId))) return null;
      await write(database, rawId);
      return rawId;
    });
    final asked = ChatStorageIdentity.parse(conversationId).rawId;
    // One being made on the server takes its new id, and what was changed, in
    // that lock.
    final rawId = asked.startsWith('local:')
        ? await _inLockOfChat(
            _readProvider(ref, chatLocksProvider),
            database,
            asked,
            change,
          )
        : await change(asked);
    if (rawId == null || !account.isCurrent) return rawId;
    final conversations = _readProvider(ref, conversationsProvider.notifier);
    final scopedId = ChatStorageIdentity(
      rawId: rawId,
      storage: ChatStorageKind.openWebUi,
    ).scopedId;
    conversations.updateConversation(scopedId, show, alreadyStored: true);
    final active = _readProvider(ref, activeConversationProvider);
    if (_activeConversationMatchesSelection(active, scopedId)) {
      _readProvider(
        ref,
        activeConversationProvider.notifier,
      ).set(show(active!));
    }
    conversations.refreshFolderConversations();
    // One the server doesn't have yet goes along as it is made there.
    if (!rawId.startsWith('local:')) {
      // The account may leave, and its database close, while this runs.
      _readProvider(
        ref,
        syncEngineProvider.notifier,
      ).drainNowForDatabase(database).ignore();
    }
    return rawId;
  });
}

bool _isOwnChat(dynamic ref, ChatRow? chat) =>
    chat != null &&
    !chat.deleted &&
    !isReadOnlySharedOwner(
      chat.userId,
      _readProvider(ref, currentUserProvider2)?.id,
    );

/// [change] in the database of the account in charge. When that gives null,
/// also for an account without one, the caller asks the server: that account is
/// still in charge then, or this throws [OpenWebUiAccountChangedException].
Future<T?> _hereOrAsSameAccount<T extends Object>(
  dynamic ref,
  Future<T?> Function(OpenWebUiAccountHold account, AppDatabase database)
  change,
) async {
  final session = _readProvider(ref, openWebUiAuthSessionEpochProvider);
  final here = await OpenWebUiAccountHold.during(ref, (account) async {
    final database = account.database;
    if (database == null) return null;
    if (account.leaving) throw const OpenWebUiAccountChangedException();
    return change(account, database);
  });
  if (here == null &&
      !identical(
        session,
        _readProvider(ref, openWebUiAuthSessionEpochProvider),
      )) {
    throw const OpenWebUiAccountChangedException();
  }
  return here;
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

/// [changeOpenWebUiChatOnServer], with the answer shown by [show] in the chat
/// list and on the open chat. The answer is stored whether the list holds the
/// chat or not, as no pull reads the chat again for a change that leaves its
/// date alone. The folders' listings are read again last, once [afterwards]
/// has stored what else the change needs.
Future<T> _changeOpenWebUiChat<T>(
  dynamic ref,
  String conversationId, {
  required Future<T> Function(ApiService api, String rawId) request,
  required Future<void> Function(AppDatabase db, String rawId, T answer) store,
  required Conversation Function(Conversation chat, T answer) show,
  Future<T> Function(AppDatabase db, String rawId)? unsent,
  Future<void> Function()? afterwards,
}) async {
  final session = _readProvider(ref, openWebUiAuthSessionEpochProvider);
  bool current() =>
      identical(session, _readProvider(ref, openWebUiAuthSessionEpochProvider));
  final T answer;
  try {
    (id: _, :answer) = await changeOpenWebUiChatOnServer<T>(
      ref,
      conversationId,
      request,
      store: store,
      unsent: unsent,
      show: (rawId, answer) {
        // A chat of another store can have the same id.
        final scopedId = ChatStorageIdentity(
          rawId: rawId,
          storage: ChatStorageKind.openWebUi,
        ).scopedId;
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
      },
    );
  } catch (error) {
    DebugLogger.log(
      'Error changing a chat on its server: $error',
      scope: 'chat/providers',
    );
    rethrow;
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
  _requireNotLibreChat(conversationId);
  _requireNotOnDevice(conversationId);
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  await OpenWebUiAccountHold.during(ref, (account) async {
    await sendQuestionsPutBack(ref, account.database, rawId);
    account.require();
  });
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
