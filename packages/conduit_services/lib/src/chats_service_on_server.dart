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

  /// What a failed run says. The server refusing because its settings
  /// changed (code execution off, another engine) reads them again, so the
  /// offer follows.
  RpcError _runCodeError(DioException error) {
    final status = error.response?.statusCode;
    // A proxy in front of the server gave up waiting: the code may still
    // run there, so this is no refusal.
    if (status == 502 || status == 503 || status == 504) {
      return RpcError(
        code: ConduitErrorCodes.connectionFailed,
        args: <String, String>{'status': '$status', 'outcome': 'unknown'},
        debugMessage: error.message,
      );
    }
    if (status == 400 || status == 403) {
      unawaited(
        _container
            .read(backendConfigProvider.notifier)
            .refresh()
            .catchError((Object _) {}),
      );
    }
    if (status != null) {
      return RpcError(
        code: status == 401
            ? ConduitErrorCodes.sessionExpired
            : ConduitErrorCodes.serverError,
        args: <String, String>{'status': '$status'},
        debugMessage: error.message,
      );
    }
    return switch (error.type) {
      // A request held back for another sign-in never went out.
      DioExceptionType.cancel => const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'account'},
        debugMessage: 'the sign-in changed before the code was sent',
      ),
      // No answer came back. A connection reset after the code went out
      // reads as a connection error too, so it may have run.
      _ => RpcError(
        code: ConduitErrorCodes.connectionFailed,
        args: const <String, String>{'outcome': 'unknown'},
        debugMessage: error.message,
      ),
    };
  }
}

/// [title]'s name as it is stored, or null where it is drawn the same.
String? _storedTitleOf(String title) {
  final name = chatNameOf(title);
  return shownChatNameOf(title) == name ? null : name;
}
