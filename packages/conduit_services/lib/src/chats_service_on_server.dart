part of 'chats_service.dart';

/// Changes of an Open WebUI chat made on its server.
extension _ChatsServiceOnServer on ChatsService {
  /// Refuses while signed out. An account that is only without a client goes
  /// on: the core waits for that one, or says there is no connection.
  void _refuseSignedOut() {
    if (openWebUiAccountGone(_container)) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'sign in before changing a conversation',
      );
    }
  }

  /// Makes sure the server kept [leaf] as [chatId]'s current message.
  ///
  /// Open WebUI finishes writing an answer a moment after its stream ends,
  /// and that write can put the branch back to the answer just written; a
  /// pull that read the server before the switch can do the same here. So
  /// the server is asked, and the switch made again from what it now has,
  /// a few times at most.
  ///
  /// Asked of the account that chose ([account]) only: once another is in
  /// charge, the server is not asked through its client.
  Future<void> _confirmBranch(
    String chatId,
    String leaf,
    Future<String> Function() select,
    AccountScope account,
  ) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      await _pause(const Duration(milliseconds: 300));
      if (!account.isCurrent) return;
      final current = await _current(chatId);
      // Again after that lookup: the read below goes through whichever
      // account's client is in charge by then.
      if (!account.isCurrent) return;
      try {
        final raw = await _api.getChatRaw(current);
        final chat = raw?['chat'];
        final history = chat is Map ? chat['history'] : null;
        if (history is! Map || history['currentId'] == leaf) return;
      } on Object catch (error) {
        DebugLogger.error(
          'branch-check-failed',
          scope: 'daemon/chats',
          error: error,
        );
        return;
      }
      if (!account.isCurrent) return;
      try {
        await _container.read(syncEngineProvider.notifier).pullChatNow(current);
      } on Object catch (error) {
        DebugLogger.error('pull-failed', scope: 'daemon/chats', error: error);
      }
      // The choice is made again only for the account that made it: under
      // another, the chat is not there to choose in.
      if (!account.isCurrent) return;
      try {
        await select();
      } on Object {
        // The choice landed before this. Under another account the core
        // refuses to make it again, which is no failure of the choice.
        if (!account.isCurrent) return;
        rethrow;
      }
      await _drain();
    }
  }

  /// Chat [id] of somebody else, once it takes no replies any more. Open WebUI has
  /// no chat under its id then for who isn't its owner, but still shows it at its
  /// share address, to be read. Null where it isn't shared any more either.
  Future<Conversation?> _stillShared(String id) async {
    final was = _tookReplies[id];
    if (was == null || !was.account.isCurrent) return null;
    try {
      final raw = await _api.getSharedChatRaw(was.shareId);
      return parseFullConversationModel(raw).copyWith(id: id);
    } on Object catch (error) {
      if (ChatsService._notRead(error) case final notRead?) throw notRead;
      return null;
    }
  }

  /// The account's client, for a request that does not wait for one.
  ApiService get _api {
    _refuseSignedOut();
    return _container.read(apiServiceProvider) ??
        (throw const RpcError(
          code: ConduitErrorCodes.connectionFailed,
          debugMessage: 'the account has no connection',
        ));
  }

  /// The account in charge as a request comes in that reads its folders
  /// first. They are away with its client, so it waits for one on its way:
  /// the server's address is that one's then. [before] ends the log line of
  /// one refused.
  Future<AccountScope> _connectedAccount(String before) async {
    if (_container.read(apiServiceProvider) == null) {
      _refuseSignedOut();
      final session = _container.read(openWebUiAuthSessionEpochProvider);
      await _asSession(before, () async {
        await sendInOpenWebUiSession(_container, session, (_) async {});
      });
      if (!identical(
        session,
        _container.read(openWebUiAuthSessionEpochProvider),
      )) {
        await _asSession(
          before,
          () => throw const OpenWebUiAccountChangedException(),
        );
      }
    }
    return AccountScope.capture(_container);
  }

  /// Archives, or brings back, a chat the server does not have yet.
  Future<void> _archiveUnsent(AppDatabase database, String id, bool archived) =>
      database.chatsDao.updateEnvelopeWithOutbox(
        id,
        archived: Value(archived),
        enqueue: true,
      );

  /// [changeOpenWebUiChatOnServer], with its refusals as the windows read
  /// them. [before] ends the log line of one refused; [store] writes what the
  /// server took to the account's database; [unsent] changes a chat the server
  /// does not have yet there alone.
  Future<({String id, T answer})> _onServer<T>(
    String id,
    String before,
    Future<T> Function(ApiService api, String id) change, {
    Future<void> Function(AppDatabase database, String id)? store,
    Future<T> Function(AppDatabase database, String id)? unsent,
  }) async {
    if (ChatsService._isDirectLocal(id)) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'a chat kept on this device is not on the server',
      );
    }
    _refuseSignedOut();
    return _asSession(
      before,
      () => changeOpenWebUiChatOnServer(
        _container,
        id,
        change,
        store: store == null ? null : (database, id, _) => store(database, id),
        unsent: unsent,
      ),
    );
  }

  /// Pins Open WebUI chat [id], or unpins it, and gives the id it went by.
  /// The pin a queued update would put back (after a folder move cleared it)
  /// is the one the server took last, so one that cannot be stored here is not
  /// done.
  Future<String> _pinOnServer(String id, bool pinned) async {
    Object? notStored;
    final sent = await _onServer(
      id,
      'the chat was pinned',
      (api, id) => api.pinConversation(id, pinned),
      store: (database, id) async {
        try {
          await database.chatsDao.updateEnvelope(id, pinned: Value(pinned));
        } catch (error) {
          notStored = error;
          rethrow;
        }
      },
      unsent: (database, id) => database.chatsDao.updateEnvelopeWithOutbox(
        id,
        pinned: Value(pinned),
        enqueue: true,
      ),
    );
    if (notStored case final error?) throw error;
    return sent.id;
  }

  /// Makes [change] to the tags of Open WebUI chat [id], which answers with
  /// the chat's tags after it.
  Future<TagList> _changeTags(
    String id,
    Future<List<Map<String, dynamic>>> Function(ApiService api, String id)
    change,
  ) async {
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    final sent = await _onServer(id, 'the tags were changed', change);
    await _afterEnvelopeChange(sent.id, madeIn: session);
    return TagList(tags: ChatsService._tagsFrom(sent.answer));
  }

  /// The tags [read] gives of chat [chatId], or of the account when null, once
  /// the account has a client. Refused once another account or connection is
  /// in charge ([_stillThe]).
  Future<TagList> _readTags(
    String? chatId,
    Future<List<Map<String, dynamic>>> Function(ApiService api, String id) read,
  ) async {
    final session = _container.read(openWebUiAuthSessionEpochProvider);
    var id = chatId ?? '';
    if (_moved(id) case final moved?) id = await moved;
    _refuseSignedOut();
    return _asSession('the tags were read', () async {
      if (_container.read(apiServiceProvider) == null) {
        id = await untilOpenWebUiClientBack(_container, session, id);
      }
      return sendInOpenWebUiSession(_container, session, (api) async {
        final rows = await read(api, id);
        _stillThe(session, api);
        return TagList(tags: ChatsService._tagsFrom(rows));
      });
    });
  }

  /// [asOpenWebUiSession].
  Future<T> _asSession<T>(String before, Future<T> Function() change) =>
      asOpenWebUiSession(before, change);
}

/// [title]'s name as it is stored, or null where it is drawn the same.
String? _storedTitleOf(String title) {
  final name = chatNameOf(title);
  return shownChatNameOf(title) == name ? null : name;
}
