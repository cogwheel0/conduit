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

/// The shells of the page [sessionScopeId] on [server], then those of the
/// account's other pages, each newest first. The others only from a server
/// that lists them (Open Terminal 0.18.7).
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

  final (own, elsewhere) = await service.runningShellsByPage(
    server,
    sessionScopeId: sessionScopeId,
  );
  final ids = {for (final shell in elsewhere) shell.chatId!}.toList();
  final origins = Map.fromIterables(ids, await ids.map(originOf).wait);
  return <TerminalListedShell>[
    for (final shell in own) TerminalListedShell(shell),
    for (final shell in elsewhere)
      if (origins[shell.chatId] case (final origin, final title)?)
        TerminalListedShell(shell, origin: origin, title: title),
  ];
}
