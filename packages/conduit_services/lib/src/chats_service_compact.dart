part of 'chats_service.dart';

extension ChatsServiceCompact on ChatsService {
  /// Compact, as Open WebUI's web client runs `/compact`: the server
  /// summarizes the chat's messages before its last one and stores the
  /// summary on it, and the next request sends it in their place.
  ///
  /// The order, for the account that asked:
  /// 1. Refused while the chat answers, or where it no longer offers
  ///    Compact. This device's changes to the chat are sent.
  /// 2. Under the chat's lock, briefly: refused once another account is in
  ///    charge, while the chat answers, or while a change of this device's
  ///    has not reached the server (`reason: unsavedChanges`), as the server
  ///    would summarize a chat other than the one shown. The client is
  ///    taken there.
  /// 3. The call, with no lock held: the chat stays open to sends and saves,
  ///    as on the web, and a message sent meanwhile gets its answer at once.
  ///    It waits as long as the model takes (the web sets no limit; this
  ///    one stops at [_compactWait]). A 409 (an answer runs) is
  ///    `responseRunning`; a reply that never comes is settled by what the
  ///    server holds: a summary that appeared counts as compacted.
  /// 4. The summaries the server holds are read, and under the lock, for the
  ///    same account only, put on the stored rows by message id: every save
  ///    after carries them. The chat is then read again for the rest.
  ///
  /// On Open WebUI 0.13.4, which replaces a message whole on a save, a save
  /// of this device's that lands between the server writing the summary and
  /// step 4 can drop it, as one from the web client can; a failed read in
  /// step 4 leaves that window open until the next pull. 0.13.5 keeps the
  /// summary through any save.
  Future<ChatCompacted> compact(CompactChat request) async {
    final account = AccountScope.capture(_container);
    final own = _container.read(appDatabaseProvider);
    if (_moved(request.chatId) case final moved?) {
      request = request.copyWith(chatId: await moved);
    }
    final chatId = request.chatId;
    if (!_compacting.add(chatId)) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: 'that chat is already being compacted',
      );
    }
    try {
      _refuseWhileAnswering(chatId);
      await turns?.settled(chatId);
      account.require('compacting the chat');
      final conversation = await _loadFor(account, chatId);
      final offered = await chatActionAvailability(_container, conversation);
      if (!offered.compact) {
        throw const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'that chat cannot be compacted',
        );
      }
      // The server compacts its own copy. A save of that may not come after.
      final putBack = await _current(chatId);
      account.require('compacting the chat');
      await sendQuestionsPutBack(_container, own, putBack, untilOver: true);
      await _drain();
      account.require('compacting the chat');
      _refuseWhileAnswering(chatId);
      final current = await _current(chatId);
      final database = _container.read(appDatabaseProvider);
      if (database == null) {
        throw const RpcError(
          code: ConduitErrorCodes.daemonUnavailable,
          debugMessage: 'no database for the account',
        );
      }
      final locks = _container.read(chatLocksProvider);
      // Under the lock, so a write of the chat that holds it has finished
      // and queued what it changed: nothing of this device's may still be on
      // its way, and the account is the one that asked. The client and the
      // session are taken here, with no wait after the check.
      late final ApiService api;
      late final Object? session;
      await locks.runExclusive(current, () async {
        account.require('compacting the chat');
        _refuseWhileAnswering(chatId);
        final pending = await database.outboxDao.pendingForChat(current);
        // One the server has accepted waits only for its answer, unless a Stop
        // reached it: that one is only still to be settled here.
        if (pending.any(
          (op) => requestCompletionSubmitted(op.payload, unstopped: true),
        )) {
          throw ChatsService._responseRunning;
        }
        if (pending.isNotEmpty ||
            await database.outboxDao.hasUnconfirmedUpdate(current)) {
          throw const RpcError(
            code: ConduitErrorCodes.conflict,
            args: <String, String>{'reason': 'unsavedChanges'},
            debugMessage: 'changes to the chat have not reached the server',
          );
        }
        account.require('compacting the chat');
        api = _api;
        session = _container.read(openWebUiAuthSessionEpochProvider);
      });
      bool sameAccount() => identical(
        session,
        _container.read(openWebUiAuthSessionEpochProvider),
      );
      // The call, with no lock held: the chat stays open to sends and saves.
      final before = contextSummariesOfBlob(
        (await api.getChatRaw(current))?['chat'],
      );
      late final OpenWebUiCompaction result;
      try {
        result = await api.compactConversation(
          current,
          model: request.modelId,
          wait: ChatsService._compactWait,
        );
      } on DioException catch (error) {
        if (error.response?.statusCode == 409) {
          throw ChatsService._responseRunning;
        }
        if (error.response != null || !sameAccount()) {
          throw RpcError(
            code: failedOrNotReachedCode(error),
            args: saidArgs(serverSaid(error)),
            debugMessage: 'the chat could not be compacted: ${error.message}',
          );
        }
        // No reply: what the server holds now says how it went.
        final after = contextSummariesOfBlob(
          (await api.getChatRaw(current))?['chat'],
        );
        if (!after.entries.any((e) => before[e.key] != e.value)) {
          throw RpcError(
            code: failedOrNotReachedCode(error),
            debugMessage: 'no reply to the compaction: ${error.message}',
          );
        }
        result = const OpenWebUiCompaction(compacted: true);
      }
      // The summaries the server holds, by message id, are put on the stored
      // rows under the lock, so every save after carries them. Another
      // account in charge by now: its client is closed and this chat is not
      // one of its chats, so nothing is stored.
      if (result.compacted && sameAccount()) {
        try {
          final summaries = contextSummariesOfBlob(
            (await api.getChatRaw(current))?['chat'],
          );
          await locks.runExclusive(current, () async {
            if (!sameAccount()) return;
            await database.chatsDao.adoptContextSummaries(current, summaries);
          });
        } on Object catch (error) {
          // The read below brings the summary in when it can.
          DebugLogger.error(
            'summary-read-failed',
            scope: 'daemon/chats',
            error: error,
          );
        }
      }
      final skipped = result.compacted
          ? null
          : switch (result.reason) {
              'too_short' => ChatCompactSkip.tooShort,
              'empty' => ChatCompactSkip.empty,
              'disabled' => ChatCompactSkip.disabled,
              _ => ChatCompactSkip.other,
            };
      if (!account.isCurrent) {
        return ChatCompacted(compacted: result.compacted, skipped: skipped);
      }
      if (result.compacted) {
        // The summary is stored already; this brings in the rest.
        try {
          await _container
              .read(syncEngineProvider.notifier)
              .pullChatNow(current);
        } on Object catch (error) {
          DebugLogger.error('pull-failed', scope: 'daemon/chats', error: error);
        }
        if (account.isCurrent) {
          turns?.forgetIdle(current);
          _container.invalidate(loadConversationProvider(current));
          _announceChange(ChatsChanged(chatId: current));
        }
      }
      final chat = account.isCurrent ? await get(current) : null;
      return ChatCompacted(
        compacted: result.compacted,
        skipped: skipped,
        chat: account.isCurrent ? chat : null,
      );
    } finally {
      _compacting.remove(chatId);
    }
  }
}
