part of 'turns_service.dart';

/// Changes to the history of a Hermes chat: a branch, an undo, and going back
/// to a checkpoint.
extension HermesHistoryTurns on TurnsService {
  /// Branch from Here on reply [request.messageId] of Hermes chat
  /// [request.chatId]: a new session with the chat up to the end of that
  /// reply's turn (the phone's `branchHermesChatFromMessage`), told to the
  /// windows and answered with, to open.
  Future<HermesSessionDto> branchHermes(HermesBranch request) async {
    final account = AccountScope.capture(_container);
    final hermes = _hermes;
    final sessionId = hermesSessionOf(request.chatId);
    if (hermes == null || sessionId == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'chatId': request.chatId},
        debugMessage: 'not a Hermes chat',
      );
    }
    final session = await _sessionFor(request.chatId, account: account);
    _Claim? claim;
    try {
      _refuseReadOnlyHermes(hermes, sessionId);
      // Never from a reply still being written.
      claim = await _requireIdle(session);
      account.require('the branch was made');
      final scope = _actOn(session);
      final messages = session.scope.messages;
      final index = messages.indexWhere((m) => m.id == request.messageId);
      if (index < 0) {
        throw const RpcError(
          code: ConduitErrorCodes.notFound,
          debugMessage: 'no such reply in that chat',
        );
      }
      final title = session.scope.conversation?.title ?? '';
      final branch = await scope
          .read(hermesSessionsProvider.notifier)
          .branchFromMessage(
            sessionId: sessionId,
            title: title,
            messages: messages,
            index: index,
          );
      if (branch == null) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          retryable: true,
          debugMessage: 'a branch is already being made, or Hermes changed',
        );
      }
      return await hermes.adopt(branch.session, transcript: branch.transcript);
    } on StateError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        retryable: true,
        debugMessage: error.message,
      );
    } finally {
      claim?.end();
      _release(session);
    }
  }

  /// Undo Last Turn of Hermes chat [request.id] (a Desktop Gateway's): its
  /// last question and everything after go, in the gateway's transcript
  /// and in the chat. `ok` is false when there was nothing to undo.
  /// Another Hermes app's session (read-only here): its history is not
  /// this app's to branch or undo, whoever asks. Read after the session's
  /// scope opened, which is when its owner is known. Nor is a session of
  /// another connection.
  static void _refuseReadOnlyHermes(HermesService hermes, String sessionId) {
    hermes.connection.requireSession(sessionId);
    if (hermes.chatState(sessionId).readOnly) {
      throw RpcError(
        code: ConduitErrorCodes.unsupported,
        args: <String, String>{'sessionId': sessionId},
        debugMessage: 'that Hermes session is read-only',
      );
    }
  }

  Future<OkResult> undoHermes(ChatRef request) async {
    final account = AccountScope.capture(_container);
    final sessionId = hermesSessionOf(request.id);
    if (_hermes == null || sessionId == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'chatId': request.id},
        debugMessage: 'not a Hermes chat',
      );
    }
    final session = await _sessionFor(request.id, account: account);
    var reserved = false;
    _Claim? claim;
    try {
      _refuseReadOnlyHermes(_hermes, sessionId);
      // As for a restore: another request holding the chat (an edit, a
      // regenerate, a send or queued batch still on its way to its turn)
      // would write into a transcript the undo then cuts, or its reload
      // replaces.
      if (isRunning(request.id) ||
          TurnsService._busy(session) ||
          session.claims > 0 ||
          session.admitting != null ||
          session.merge != null ||
          session.saving ||
          session.deleting) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          debugMessage: 'that chat is answering or changing',
        );
      }
      // Reserved, as a restore is, until the chat shows what the undo left:
      // a request admitted while the undo is out, or while the chat is read
      // again after one cut off, would have its turn replaced by that read.
      session.deleting = reserved = true;
      claim = await _requireIdle(session, deleting: true);
      account.require('the last turn was undone');
      final began = _hermes.connection.gateway;
      final bool undone;
      try {
        undone = await undoLastHermesTurn(_actOn(session));
      } on Object catch (error) {
        if (_hermesOutcomeUnknown(error)) {
          final refreshed = await _hermesHistoryMayHaveChanged(
            session,
            chatId: request.id,
            sessionId: sessionId,
            began: began,
          );
          throw _hermesOutcomeUnknownError(error, refreshed: refreshed);
        }
        rethrow;
      }
      if (undone) {
        // The undone answer must not come back as the turn a window that
        // subscribes is caught up on.
        session.ended = null;
        _hermes.forget(sessionId, latest: session.scope.messages);
        _hermes.announceSessions();
        _announce(request.id);
      }
      return OkResult(ok: undone);
    } on StateError catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.conflict,
        retryable: true,
        debugMessage: error.message,
      );
    } finally {
      claim?.end();
      if (reserved) session.deleting = false;
      _release(session);
    }
  }

  /// Whether [error] leaves it unknown if the gateway made the change it
  /// was asked for: the request went out and no answer came back (it timed
  /// out, or the connection dropped or changed meanwhile). A refusal Hermes
  /// sent, or a failure before the request went, changed nothing.
  static bool _hermesOutcomeUnknown(Object error) =>
      error is HermesDesktopRpcException && error.deliveryAmbiguous;

  /// What the window is told of [error], an outcome not known
  /// ([_hermesOutcomeUnknown]): marked so (`reason: outcomeUnknown`), so it
  /// says the change may have been made rather than that it failed.
  /// [refreshed]: whether the chat was then read again from the gateway,
  /// so the window says what it shows now.
  static RpcError _hermesOutcomeUnknownError(
    Object error, {
    required bool refreshed,
  }) => RpcError(
    code: ConduitErrorCodes.connectionFailed,
    args: <String, String>{
      'reason': 'outcomeUnknown',
      'refreshed': '$refreshed',
    },
    debugMessage: error is HermesDesktopRpcException ? error.message : '$error',
  );

  /// A change to the history of Hermes chat [chatId] (session [sessionId]),
  /// asked of connection [began], that the gateway may have made: what the
  /// chat holds is no longer current. The scope is stale, as after a
  /// restore whose reload failed: its next read from [began] installs the
  /// gateway's transcript, and a turn reads it first. Of that connection
  /// still, what was read of the session is forgotten and the chat is read
  /// again from it (the chat still held, so nothing is admitted meanwhile):
  /// whether that read succeeded, so the window can say so. Either way the
  /// windows are told; another connection's is left alone.
  Future<bool> _hermesHistoryMayHaveChanged(
    _ChatSession session, {
    required String chatId,
    required String sessionId,
    required String began,
  }) async {
    final hermes = _hermes;
    if (hermes == null) return false;
    final current = hermes.connection.gateway == began;
    if (current) {
      session.ended = null;
      hermes.forget(
        sessionId,
        latest: session.scope.isDisposed ? null : session.scope.messages,
      );
      List<ChatMessage>? read;
      try {
        read = await hermes.gatewayTranscript(sessionId, reload: true);
      } on Object catch (error) {
        DebugLogger.warning(
          'outcome-unknown-reload-failed',
          scope: 'hermes/history',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      if (read != null &&
          hermes.connection.gateway == began &&
          !session.scope.isDisposed) {
        session.scope.container
            .read(chatMessagesProvider.notifier)
            .setMessages(read);
        session.staleHermes = null;
        hermes.announceSessions();
        _announce(chatId);
        return true;
      }
    }
    if (!session.scope.isDisposed) {
      session.scope.container
          .read(chatMessagesProvider.notifier)
          .setMessages(const <ChatMessage>[]);
      session.staleHermes = (
        sessionId: sessionId,
        connection: began,
        revision: ++_staleRevision,
      );
    }
    if (current) {
      hermes.announceSessions();
      _announce(chatId);
    }
    return false;
  }

  /// Restores a checkpoint of Hermes chat [request.chatId] on the gateway's
  /// machine (`HermesService.restoreCheckpoint`), with the chat idle: Hermes
  /// refuses a whole restore mid-turn, and one that also took the last turn
  /// off the chat would race the answer. When it did take turns off, the
  /// chat shows the gateway's transcript from then on, also while a window
  /// holds its scope.
  Future<HermesCheckpointRestored> restoreHermesCheckpoint(
    HermesCheckpointRef request,
  ) async {
    final account = AccountScope.capture(_container);
    final hermes = _hermes;
    final sessionId = hermesSessionOf(request.chatId);
    if (hermes == null || sessionId == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'chatId': request.chatId},
        debugMessage: 'not a Hermes chat',
      );
    }
    hermes.connection.require(request.connection);
    final session = await _sessionFor(request.chatId, account: account);
    var reserved = false;
    _Claim? claim;
    try {
      // Another request holding the chat (an edit, a regenerate, a send
      // or queued batch still on its way to its turn) would write a
      // transcript the restore's reload then replaces: the restore is
      // refused instead.
      if (isRunning(request.chatId) ||
          TurnsService._busy(session) ||
          session.claims > 0 ||
          session.admitting != null ||
          session.merge != null ||
          session.saving ||
          session.deleting) {
        throw const RpcError(
          code: ConduitErrorCodes.conflict,
          debugMessage: 'that chat is answering or changing',
        );
      }
      // Reserved, as a delete is, in the same moment, until the chat shows
      // the restored transcript: a send meanwhile is refused (and the
      // core's own sends wait), so the reload never replaces a turn started
      // after it.
      session.deleting = reserved = true;
      // Its own reload replaces a stale copy: not read again first.
      claim = await _requireIdle(session, deleting: true, refreshStale: false);
      account.require('the checkpoint was restored');
      // The connection the restore went to: the chat is read again only
      // from it.
      final began = hermes.connection.gateway;
      final HermesCheckpointRestored result;
      try {
        result = await hermes.restoreCheckpoint(request);
      } on Object catch (error) {
        if (_hermesOutcomeUnknown(error)) {
          final refreshed = await _hermesHistoryMayHaveChanged(
            session,
            chatId: request.chatId,
            sessionId: sessionId,
            began: began,
          );
          throw _hermesOutcomeUnknownError(error, refreshed: refreshed);
        }
        rethrow;
      }
      final history = hermesRestoredHistory(
        success: result.success,
        removed: result.historyRemoved,
        sameGateway: hermes.connection.gateway == began,
      );
      if (history == HermesRestoredHistory.stale) {
        // Another connection since: nothing of its is forgotten or
        // announced. This scope's copy is its own connection's, and stale.
        if (!session.scope.isDisposed) {
          session.scope.container
              .read(chatMessagesProvider.notifier)
              .setMessages(const <ChatMessage>[]);
          session.staleHermes = (
            sessionId: sessionId,
            connection: began,
            revision: ++_staleRevision,
          );
        }
        return result.copyWith(refreshed: false);
      }
      if (history == HermesRestoredHistory.reload) {
        // The answer that ended here last is gone on the gateway: never
        // replayed to a window that opens the chat now.
        session.ended = null;
        // Its scope may have closed while the restore was out: the restore
        // stands all the same.
        hermes.forget(
          sessionId,
          latest: session.scope.isDisposed ? null : session.scope.messages,
        );
        var refreshed = false;
        if (hermes.connection.gateway == began) {
          try {
            final read = await hermes.gatewayTranscript(
              sessionId,
              reload: true,
            );
            if (read != null &&
                hermes.connection.gateway == began &&
                !session.scope.isDisposed) {
              session.scope.container
                  .read(chatMessagesProvider.notifier)
                  .setMessages(read);
              // Current again: a read that began before this restore is
              // never installed (only a stale scope adopts a read).
              session.staleHermes = null;
              refreshed = true;
            }
          } on Object catch (error) {
            DebugLogger.warning(
              'restore-reload-failed',
              scope: 'hermes/rollback',
              data: {'errorType': error.runtimeType.toString()},
            );
          }
        }
        // The restore stands; only the reading failed. The copy held here
        // shows turns the gateway took off, so it is not current: the
        // chat's next read from this connection installs the gateway's, and
        // a turn on it reads it first.
        if (!refreshed && !session.scope.isDisposed) {
          session.scope.container
              .read(chatMessagesProvider.notifier)
              .setMessages(const <ChatMessage>[]);
          session.staleHermes = (
            sessionId: sessionId,
            connection: began,
            revision: ++_staleRevision,
          );
        }
        hermes.announceSessions();
        _announce(request.chatId);
        return result.copyWith(refreshed: refreshed);
      }
      return result;
    } finally {
      claim?.end();
      if (reserved) session.deleting = false;
      _release(session);
    }
  }
}
