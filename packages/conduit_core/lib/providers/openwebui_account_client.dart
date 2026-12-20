import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/openwebui_native_session.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/token_validator.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/debug_logger.dart';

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
  var token = session.token;
  if (TokenValidator.validateTokenFormat(token).isExpired) {
    final renewed = await _renewedOpenWebUiToken(ref, accountId, session);
    if (renewed == null) return null;
    token = renewed;
  }
  final api = ref.read(savedCredentialAuthApiFactoryProvider)(
    serverConfig: session.config,
    workerManager: ref.read(workerManagerProvider),
  );
  api.updateAuthToken(token);
  return api;
}

/// [session]'s expired token renewed, when it names an Open WebUI 0.14.2
/// session this app keeps: through the auth state for the account in use,
/// through its vault for any other. Null when it cannot be renewed.
Future<String?> _renewedOpenWebUiToken(
  Ref ref,
  String accountId,
  ({ServerConfig config, String token}) session,
) async {
  if (openWebUiSessionKey(session.token) == session.token) return null;
  try {
    if (liveOpenWebUiClient(ref, accountId) != null) {
      return await ref
          .read(authStateManagerProvider.notifier)
          .renewOpenWebUiSession(session.token);
    }
    return await renewVaultedOpenWebUiSession(
      ref,
      accountId,
      config: session.config,
    );
  } catch (error) {
    DebugLogger.auth(
      'account-session-renewal-failed',
      scope: 'auth/session',
      data: {'errorType': error.runtimeType.toString()},
    );
    return null;
  }
}

/// Renews the Open WebUI 0.14.2 session kept for [accountId], an account
/// not in use, on [config]'s server: the rotated refresh token goes to its
/// vault with the new access token, before the token is used. Null when it
/// keeps no such session, or its vault changed meanwhile.
Future<String?> renewVaultedOpenWebUiSession(
  Ref ref,
  String accountId, {
  required ServerConfig config,
}) async {
  final storage = ref.read(optimizedStorageServiceProvider);
  final vaulted = await storage.vaultedSignInFor(accountId);
  if (vaulted == null ||
      vaulted.savedSignIn['authType'] != AuthTypes.openWebUiSession) {
    return null;
  }
  final session = OpenWebUiNativeSession.tryDecode(
    vaulted.savedSignIn['password'],
  );
  if (session == null) return null;
  final renewer = ref.read(openWebUiSessionRenewerProvider);
  final api = ref.read(savedCredentialAuthApiFactoryProvider)(
    serverConfig: config,
    workerManager: ref.read(workerManagerProvider),
  );
  try {
    final renewal = await renewer.renew(
      accountId: accountId,
      api: api,
      session: session,
    );
    final saved = await storage.replaceVaultedSessionIfCurrent(
      accountId,
      expectedToken: vaulted.token,
      token: renewal.token,
      savedSignIn: renewal.session.credentials(
        serverId: accountId,
        username: vaulted.savedSignIn['username'] ?? '',
      ),
    );
    if (!saved) return null;
    await renewer.saved(accountId, spent: session.refreshToken);
    return renewal.token;
  } finally {
    api.dispose();
  }
}
