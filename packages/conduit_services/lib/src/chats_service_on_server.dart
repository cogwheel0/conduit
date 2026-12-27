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

  /// Runs [change], which goes by the session that asked for it, and refuses
  /// as the windows tell the two apart: another account is in charge, whose
  /// it is not to hear of, or this one has no connection. [before] ends the
  /// log line.
  Future<T> _asSession<T>(String before, Future<T> Function() change) async {
    try {
      return await change();
    } on OpenWebUiAccountChangedException {
      throw RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: const <String, String>{'reason': 'account'},
        debugMessage: 'the account changed before $before',
      );
    } on OpenWebUiNotConnectedException {
      throw RpcError(
        code: ConduitErrorCodes.connectionFailed,
        debugMessage: 'the account had no connection before $before',
      );
    } on Object catch (error) {
      if (!gotNoAnswer(error)) rethrow;
      throw RpcError(
        code: ConduitErrorCodes.connectionFailed,
        debugMessage: 'the server gave no answer before $before',
      );
    }
  }
}
