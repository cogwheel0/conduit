part of 'terminal_service.dart';

/// The shells that run on a terminal server.
mixin _TerminalShellsApi {
  Future<Response<dynamic>> _shellRequest(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
    String method,
  });

  /// What this account began on its direct terminals.
  BegunShells get begun;

  /// Those of [listed], a server's entries, that are the account's: all of its
  /// own server's, and of a direct terminal's the ones it began itself.
  List<Map<dynamic, dynamic>> _ours(TerminalServerInfo server, Object? listed) {
    final entries = listed is List
        ? listed.whereType<Map<dynamic, dynamic>>().toList()
        : const <Map<dynamic, dynamic>>[];
    if (!server.isDirect) return entries;
    final ours = begun.on(server).toSet();
    return entries.where((entry) => ours.contains(_named(entry))).toList();
  }

  static (String, String) _named(Map<dynamic, dynamic> entry) =>
      (_stringValue(entry['id']), _stringValue(entry['created_at']));

  /// The shells that are live for this account and [sessionScopeId], newest
  /// first ([_ours]).
  ///
  /// Only for a server that [TerminalServerInfo.listsOwnShells].
  Future<List<TerminalLiveShell>> liveShells(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    final listed = (await _shellRequest(
      server,
      'api/terminals',
      sessionScopeId: sessionScopeId,
    )).data;
    final shells = <TerminalLiveShell>[
      for (final shell in _ours(server, listed))
        if (_stringValue(shell['id']) case final id when id.isNotEmpty)
          TerminalLiveShell(
            id: id,
            startedAt: DateTime.tryParse(_stringValue(shell['created_at'])),
          ),
    ];
    return _newestFirst(shells);
  }

  /// [liveShells], each with what runs in it where the server says.
  Future<List<TerminalLiveShell>> runningShells(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async =>
      (await runningShellsByPage(server, sessionScopeId: sessionScopeId)).$1;

  /// [runningShells], and the account's shells in every other session, newest
  /// first: none where the server doesn't list those.
  Future<(List<TerminalLiveShell>, List<TerminalLiveShell>)>
  runningShellsByPage(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    final (live, all) = await (
      liveShells(server, sessionScopeId: sessionScopeId),
      _accountShells(server, sessionScopeId: sessionScopeId).onError(
        (Object _, _) => const <TerminalLiveShell>[],
      ),
    ).wait.orFirstFailure;
    final page = terminalRequestSessionId(server, sessionScopeId);
    final programs = {for (final shell in all) shell.id: shell.program};
    return (
      <TerminalLiveShell>[
        for (final shell in live)
          TerminalLiveShell(
            id: shell.id,
            startedAt: shell.startedAt,
            program: programs[shell.id],
          ),
      ],
      <TerminalLiveShell>[
        for (final shell in all)
          if (shell.chatId case final chat? when chat != page) shell,
      ],
    );
  }

  /// The account's shells in every session, with what runs in each: none
  /// where the server doesn't list them (Open Terminal before 0.18.7).
  Future<List<TerminalLiveShell>> _accountShells(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    final before = server.isDirect ? begun.on(server) : null;
    final Object? listed;
    try {
      listed = (await _shellRequest(
        server,
        'sessions',
        sessionScopeId: sessionScopeId,
      )).data;
    } on DioException catch (error) {
      if (error.response?.statusCode != 404) rethrow;
      return const <TerminalLiveShell>[];
    }
    final ours = _ours(server, listed);
    if (before != null && listed is List) {
      begun.ended(server, before: before, listed: ours.map(_named).toSet());
    }
    return _newestFirst(<TerminalLiveShell>[
      for (final entry in ours)
        if (entry['kind'] == 'shell')
          if (_stringValue(entry['id']) case final id when id.isNotEmpty)
            TerminalLiveShell(
              id: id,
              startedAt: DateTime.tryParse(_stringValue(entry['created_at'])),
              program: switch (_stringValue(entry['command'])) {
                '' => null,
                final program => program,
              },
              chatId: switch (entry['chat_id']) {
                final String chat => chat,
                _ => null,
              },
            ),
    ]);
  }

  static List<TerminalLiveShell> _newestFirst(List<TerminalLiveShell> shells) {
    final first = DateTime.fromMillisecondsSinceEpoch(0);
    return shells
      ..sort(
        (a, b) => (b.startedAt ?? first).compareTo(a.startedAt ?? first),
      );
  }

  /// The session the live shell [id] is of: the page's own, [sessionScopeId],
  /// or another of the account's. Null when the server lists it in none.
  Future<String?> scopeOfShell(
    TerminalServerInfo server,
    String id, {
    required String sessionScopeId,
  }) async {
    final live = await liveShells(server, sessionScopeId: sessionScopeId);
    if (live.any((shell) => shell.id == id)) return sessionScopeId;
    final all = await _accountShells(server, sessionScopeId: sessionScopeId);
    return all.where((shell) => shell.id == id).firstOrNull?.chatId;
  }

  /// Ends the live shell [id] of this account, with whatever runs in it: one of
  /// the page [sessionScopeId], or with [elsewhere] of another. That goes by
  /// the account alone: Open WebUI refuses to name a chat that is gone.
  Future<void> endShell(
    TerminalServerInfo server,
    String id, {
    required String sessionScopeId,
    bool elsewhere = false,
  }) => _shellRequest(
    server,
    '${elsewhere ? 'sessions/shell' : 'api/terminals'}/'
    '${Uri.encodeComponent(id)}',
    sessionScopeId: sessionScopeId,
    method: 'DELETE',
  );
}
