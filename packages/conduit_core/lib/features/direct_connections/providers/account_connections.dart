import 'package:conduit_core/features/direct_connections/models/openwebui_direct_connection.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;

/// The Direct connections kept in the Open WebUI account in use, as last
/// read, also where reading them again failed. Whose they are is asked of the
/// connections themselves: with their keys, they are for nobody else.
OpenWebUiDirectConnectionsSnapshot? ownOpenWebUiDirectConnections(
  T Function<T>(ProviderListenable<T> provider) read,
) {
  final account = read(openWebUiDirectConnectionStoreProvider);
  final held = read(openWebUiDirectConnectionsProvider).value;
  return account != null &&
          held != null &&
          held.serverId == account.serverId &&
          held.accountId == account.accountId
      ? held
      : null;
}
