part of 'terminals_service.dart';

/// Which terminal is a chat's, and one picked for a saved chat alone.
extension _ChatTerminals on TerminalsService {
  /// The one of [servers] that [chat] runs on: its folder's or its own where it
  /// has one, else the one chosen for all chats.
  Future<TerminalServerInfo?> _selectedIn(
    String chat,
    List<TerminalServerInfo> servers,
  ) async {
    final held = await _fixedMachineOf?.call(chat);
    final fixed = held?.id;
    if (fixed != null) {
      return servers.where((server) => server.isNamed(fixed)).firstOrNull;
    }
    if (held != null && (held.unread || held.own)) return null;
    return pickedTerminalServer(
      servers,
      _container.read(selectedTerminalIdProvider),
      letGo: _container.read(terminalPicksProvider),
    );
  }

  /// Puts the saved [chat] on [serverId], or on none, and no other. Nothing is
  /// stored, here or on the server. Answers for all chats as ever.
  Future<TerminalServers> _selectFor(
    String chat,
    String? serverId,
    Object session,
  ) async {
    final settle = _container
        .read(chatTerminalPicksProvider.notifier)
        .pick(chat, serverId);
    try {
      if (serverId != null) {
        final servers = await TerminalsService._guard(() => _available(chat));
        _requireSession(session);
        if (!servers.any((server) => server.selectionId == serverId)) {
          throw RpcError(
            code: ConduitErrorCodes.notFound,
            debugMessage: 'no terminal server $serverId',
          );
        }
      }
    } catch (_) {
      settle(taken: false);
      rethrow;
    }
    settle(taken: true);
    try {
      return await servers('');
    } on RpcError catch (error) {
      _requireSession(session);
      // For the window, as in [select]: taken, though the list could not be read.
      throw error.copyWith(args: {...error.args, 'selectedId': serverId ?? ''});
    }
  }
}
