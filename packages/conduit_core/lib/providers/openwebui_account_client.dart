import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/token_validator.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';

/// The live client when it is signed in to the Open WebUI account
/// [accountId], or null.
ApiService? liveOpenWebUiClient(Ref ref, String accountId) {
  final live = ref.read(apiServiceProvider);
  final token = live?.authToken;
  if (live == null ||
      live.serverConfig.id != accountId ||
      token == null ||
      token.isEmpty) {
    return null;
  }
  return live;
}

/// The Open WebUI account [accountId]'s token with the server it belongs to:
/// the live client's pair for the active account, the vault's for any other.
Future<({ServerConfig config, String token})?> openWebUiAccountSession(
  Ref ref,
  String accountId,
) async {
  final live = liveOpenWebUiClient(ref, accountId);
  if (live != null) {
    return (config: live.serverConfig, token: live.authToken!);
  }
  final sessions = await ref
      .read(optimizedStorageServiceProvider)
      .vaultedSessions(accountIds: {accountId});
  return sessions.isEmpty ? null : sessions.first;
}

/// A short-lived client of its own for the Open WebUI account [accountId],
/// active or not, so an account switch meanwhile never sends one account's
/// token to another's server: the token and the server it was issued for are
/// read together. Null when the account has no session, or its token has
/// expired. The caller disposes it.
Future<ApiService?> openWebUiClientForAccount(Ref ref, String accountId) async {
  final session = await openWebUiAccountSession(ref, accountId);
  if (session == null) return null;
  final token = session.token;
  if (TokenValidator.validateTokenFormat(token).isExpired) return null;
  final api = ref.read(savedCredentialAuthApiFactoryProvider)(
    serverConfig: session.config,
    workerManager: ref.read(workerManagerProvider),
  );
  api.updateAuthToken(token);
  return api;
}
