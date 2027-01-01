part of 'turns_service.dart';

/// The terminal each open chat's turns run on.
extension _TurnTerminals on TurnsService {
  /// Waits for the terminals where [chat], which [scope] opened on, names one,
  /// but not for long: its first turn goes with what its + menu ticks.
  Future<void> _awaitTerminalOf(
    Conversation chat,
    ProviderContainer scope,
  ) async {
    final own = terminalSaidBy(
      _container.read(chatTerminalPicksProvider),
      chat,
    );
    if (own?.id != null) {
      try {
        await scope
            .read(terminalAvailableServersProvider.future)
            .timeout(const Duration(seconds: 3));
      } on Object catch (error) {
        // Not known: it goes without.
        DebugLogger.warning(
          'terminals-unread',
          scope: 'daemon/turns',
          data: {'error': error.runtimeType.toString()},
        );
      }
    }
  }

  /// Tells the windows of each chat they show that was put on another terminal
  /// elsewhere. Nothing else may: the chat list can have heard that the chat changed
  /// before its copy came. One open here tells it itself ([_tellsOfNewTerminal]).
  void _followStoredTerminals() {
    if (_followsAppChat || _disposed) return;
    final from = _container.read(appDatabaseProvider);
    final shown = _events.watchedScopes;
    _storedTerminals.removeWhere((chatId, chat) {
      if (shown.contains(chatId) && identical(chat.from, from)) return false;
      unawaited(chat.watch.cancel());
      return true;
    });
    if (from == null) return;
    for (final chatId in shown.where(isSavedTerminalChatScopeId)) {
      if (_storedTerminals.containsKey(chatId)) continue;
      ({String? terminal})? last;
      _storedTerminals[chatId] = (
        from: from,
        watch: watchStoredChatSettings(from, chatId).listen(
          (stored) {
            if (stored == null) return;
            final before = last;
            last = (terminal: stored.terminal);
            if (before == null || before == last) return;
            if (!(_sessionOf(chatId)?.scope.isDisposed ?? true)) return;
            _container.invalidate(loadConversationProvider(chatId));
            _announce(chatId);
          },
          onError: (Object error, StackTrace stackTrace) => DebugLogger.error(
            'terminal-watch-failed',
            scope: 'daemon/turns',
            error: error,
            stackTrace: stackTrace,
          ),
        ),
      );
    }
  }

  /// Tells the windows when the open chat was put on another terminal elsewhere:
  /// what they tick is asked of this copy, which may have it only now.
  ProviderSubscription<Object?> _tellsOfNewTerminal(ProviderContainer scope) =>
      scope.listen<(String?, Object?)>(
        activeConversationProvider.select(
          (chat) => (chat?.id, chat?.metadata[kChatMachineMetadataKey]),
        ),
        (before, now) {
          final (chatId, _) = now;
          if (chatId == null || before?.$1 != chatId) return;
          _announce(chatId);
        },
      );

  void _sessionsFollowTerminal() {
    for (final session in _sessions) {
      if (!session.scope.isDisposed) {
        _followAccountTerminal(session.scope.container);
      }
    }
  }

  /// Gives [scope] the terminal chats use: the account's (`terminal.select`,
  /// the composer's Terminal section), as on mobile, or a coding agent's own
  /// when the scope's model is one (it runs nowhere else). A chat whose
  /// folder fixes its machine runs on that one (Open WebUI refuses any
  /// other). One a folder only suggests is not applied: the account's
  /// selection is every chat's, so none selected cannot tell "none" from
  /// "not chosen". The one place a scope's terminal is set: when the scope
  /// opens, when a turn chooses its composer or its folder, when the
  /// folder's machine is read, and whenever the account selects another, so
  /// every send reads the selection current when it goes out.
  void _followAccountTerminal(ProviderContainer scope) {
    // The app's own terminal choice is the app's.
    if (identical(scope, _container)) return;
    final agent = terminalAgentTerminalId(scope.read(selectedModelProvider));
    final folder = scope.read(chatFolderMachineProvider);
    final terminal =
        agent ??
        (folder != null && folder.fixed
            ? folder.selectionId
            : switch (chatOwnTerminal(scope.read)) {
                (:final id) => id,
                null => _container.read(selectedTerminalIdProvider),
              });
    if (scope.read(selectedTerminalIdProvider) != terminal) {
      scope.read(selectedTerminalIdProvider.notifier).set(terminal);
    }
  }
}
