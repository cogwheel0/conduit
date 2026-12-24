import 'package:conduit_core/services/structured_output.dart'
    show ShownTerminalFile;

import '../models/terminal_models.dart';
import 'terminal_service.dart';

/// The account's own terminal [file] names, for a reply of [modelId] in the
/// open chat [sessionScopeId]; null when the account has none by that name,
/// or the chat cannot use it. Whether it is the selected terminal does not
/// matter, and the selection stays as it is.
///
/// The name is a tool's word, so it only picks from the account's list: the
/// address and the credentials are always the listed terminal's.
Future<TerminalServerInfo?> terminalOfShownFile(
  TerminalService service,
  ShownTerminalFile file, {
  required String sessionScopeId,
  String? modelId,
}) async {
  final servers = await service.getAvailableServers();
  final server = servers
      .where(
        (server) =>
            server.selectionId == file.serverId &&
            server.isAvailableForChatScope(sessionScopeId),
      )
      .firstOrNull
      ?.forModel(modelId);
  return server == null || server.needsModel ? null : server;
}
