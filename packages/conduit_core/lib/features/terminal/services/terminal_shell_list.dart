import 'dart:async';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix;
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;

import '../models/terminal_models.dart';
import 'terminal_service.dart';

/// The chat a shell of another page is of.
enum TerminalShellOrigin {
  /// A saved chat, with its title where this device has it.
  chat,

  /// A chat the server has no longer. Open WebUI (0.13.4 and later) lets
  /// nobody join its shells: they can only be ended.
  deletedChat,
  temporaryChat,

  /// A terminal page beside no chat.
  noChat,

  /// A channel, a folder, or a chat of another backend.
  other,
}

/// A shell that runs on a page's server: of that page, or with [origin] of
/// another of the account's.
final class TerminalListedShell {
  const TerminalListedShell(this.shell, {this.origin, this.title});

  final TerminalLiveShell shell;
  final TerminalShellOrigin? origin;
  final String? title;

  /// Whether a page can show it.
  bool get opens => origin != TerminalShellOrigin.deletedChat;
}

/// The shells ended through one account's service.
final class _Endings {
  int _steps = 0;
  final _ended = <(String, String), int?>{};
  final _refused = StreamController<void>.broadcast();

  /// A list asked for now: what it leaves out is what was ended since, or is
  /// being ended.
  bool Function(String id) leavesOut(TerminalServerInfo server) {
    final asked = ++_steps;
    return (id) {
      final key = (server.selectionId, id);
      return _ended.containsKey(key) && (_ended[key] ?? asked) >= asked;
    };
  }
}

final _endings = Expando<_Endings>();

/// Tells of each shell of the account that the server refused to end. A list read
/// meanwhile left it out, and has to be read again.
Stream<void> refusedShellEndings(TerminalService service) =>
    (_endings[service] ??= _Endings())._refused.stream;

/// Ends the shell [id] of the account, with whatever runs in it, if the server
/// still lists it: of the page [sessionScopeId] or another. [listTerminalShells]
/// leaves it out from now on, or until this throws as the server refused. One that
/// ended by itself meanwhile is no refusal.
///
/// Nothing is ended once [isCurrent] says that the account is another.
Future<void> endTerminalShell(
  TerminalService service,
  TerminalServerInfo server,
  String id, {
  required String sessionScopeId,
  required bool Function() isCurrent,
}) async {
  final endings = _endings[service] ??= _Endings();
  final key = (server.selectionId, id);
  if (endings._ended.containsKey(key) && endings._ended[key] == null) return;
  endings._ended[key] = null;
  Future<String?> scope() =>
      service.scopeOfShell(server, id, sessionScopeId: sessionScopeId);
  try {
    final of = await scope();
    if (!isCurrent()) {
      endings._ended.remove(key);
      return;
    }
    if (of != null) {
      try {
        await service.endShell(
          server,
          id,
          sessionScopeId: sessionScopeId,
          elsewhere: of != sessionScopeId,
        );
      } catch (_) {
        if (await scope().onError((_, _) => of) != null) rethrow;
      }
    }
    endings._ended[key] = ++endings._steps;
  } catch (_) {
    endings._ended.remove(key);
    endings._refused.add(null);
    rethrow;
  }
}

/// The shells of the page [sessionScopeId] on [server], then those of the
/// account's other pages, each newest first, without those being ended
/// ([endTerminalShell]). The others only from a server that lists them (Open
/// Terminal 0.18.7).
///
/// Only for a server that [TerminalServerInfo.listsOwnShells].
Future<List<TerminalListedShell>> listTerminalShells(
  T Function<T>(ProviderListenable<T> provider) read,
  TerminalService service,
  TerminalServerInfo server, {
  required String sessionScopeId,
}) async {
  final database = read(appDatabaseProvider);
  final client = read(syncApiClientProvider);
  final page = terminalRequestSessionId(server, terminalPageScopeId);

  Future<(TerminalShellOrigin, String?)> originOf(String id) async {
    if (id.isEmpty || id == page) {
      return (TerminalShellOrigin.noChat, null);
    }
    if (id.startsWith('channel:') ||
        id.startsWith('folder:') ||
        id.startsWith(kHermesSessionConversationIdPrefix)) {
      return (TerminalShellOrigin.other, null);
    }
    if (!isSavedTerminalChatScopeId(id)) {
      return (TerminalShellOrigin.temporaryChat, null);
    }
    try {
      final row = await database?.chatsDao.getChat(id);
      if (server.isDirect) {
        // Open WebUI stands not in between: a gone chat's shell can be joined.
        return (
          TerminalShellOrigin.chat,
          row == null || row.deleted ? null : row.title,
        );
      }
      if (row != null) {
        return row.deleted
            ? (TerminalShellOrigin.deletedChat, null)
            : (TerminalShellOrigin.chat, row.title);
      }
      if (await client?.probeChatExists(id) == false) {
        return (TerminalShellOrigin.deletedChat, null);
      }
    } on Object {
      // Not known to be gone.
    }
    return (TerminalShellOrigin.chat, null);
  }

  final leftOut = (_endings[service] ??= _Endings()).leavesOut(server);
  final (own, elsewhere) = await service.runningShellsByPage(
    server,
    sessionScopeId: sessionScopeId,
  );
  final ids = {for (final shell in elsewhere) shell.chatId!}.toList();
  final origins = Map.fromIterables(ids, await ids.map(originOf).wait);
  return <TerminalListedShell>[
    for (final shell in own)
      if (!leftOut(shell.id)) TerminalListedShell(shell),
    for (final shell in elsewhere)
      if (!leftOut(shell.id))
        if (origins[shell.chatId] case (final origin, final title)?)
        TerminalListedShell(shell, origin: origin, title: title),
  ];
}
