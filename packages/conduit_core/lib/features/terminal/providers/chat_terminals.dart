import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/server_version_compat.dart';

import '../models/terminal_models.dart';

/// Whether the signed-in server takes no tool servers and terminals from the
/// account's own settings any more (Open WebUI 0.13.4). The settings keep them,
/// and a terminal there still answers the app, but a message that names one fails.
final ownConnectionsRemovedProvider = Provider<bool>((ref) {
  final api = ref.watch(apiServiceProvider);
  // Also while it is read again: a server takes them back only with an older version.
  final config = ref.watch(backendConfigProvider).value;
  return api != null &&
      config != null &&
      config.serverId == api.serverConfig.id &&
      config.enableDirectIntegrations != true &&
      ServerVersionCompat.knownAtLeast(
            config.version,
            ServerVersionCompat.directConnectionsRemovedVersion,
          ) ==
          true;
});

/// Whether [id] names a terminal of the account's own settings: by its address,
/// where the server's have an id.
bool isOwnTerminalId(String? id) => id?.contains('://') ?? false;

/// [id], a terminal chosen for a chat, or none where the server takes none of the
/// account's own.
String? terminalIdForChat(
  T Function<T>(ProviderListenable<T> provider) read,
  String? id,
) =>
    isOwnTerminalId(id) && read(ownConnectionsRemovedProvider) ? null : id;

/// The selected terminal as chats go by it. The Terminal tab may be on another, one
/// of the account's own that the server takes none of ([ownConnectionsRemovedProvider]).
String? selectedTerminalIdForChat(
  T Function<T>(ProviderListenable<T> provider) read,
) => terminalIdForChat(read, read(selectedTerminalIdProvider));

/// Those of [servers] that a chat can be put on.
Iterable<TerminalServerInfo> terminalsForChat(
  T Function<T>(ProviderListenable<T> provider) read,
  Iterable<TerminalServerInfo> servers,
) => read(ownConnectionsRemovedProvider)
    ? servers.where((server) => !server.isDirect)
    : servers;
