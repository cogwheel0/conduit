import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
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
///
/// The token of the account in use that nothing here can renew is left for
/// its server to judge: the device's clock may be wrong.
///
/// A token of an Open WebUI 0.14.2 session this app keeps is renewed when
/// the device's clock says it ran out, and when the server refuses it: the
/// refused request is then sent once more with the renewal.
Future<ApiService?> openWebUiClientForAccount(Ref ref, String accountId) async {
  final session = await openWebUiAccountSession(ref, accountId);
  if (session == null) return null;
  var token = session.token;
  if (TokenValidator.validateTokenFormat(token).isExpired &&
      !_onlyItsServerCanTell(ref, accountId, token)) {
    final renewed = await _renewedOpenWebUiToken(
      ref,
      accountId,
      session.config,
      token,
    );
    if (renewed == null) return null;
    token = renewed;
  }
  final api = ref.read(savedCredentialAuthApiFactoryProvider)(
    serverConfig: session.config,
    workerManager: ref.read(workerManagerProvider),
  );
  api.updateAuthToken(token);
  if (openWebUiSessionKey(token) != token) {
    api.setAuthCallbacks(
      renewSession: (stale) async {
        final renewed = await _renewedOpenWebUiToken(
          ref,
          accountId,
          session.config,
          stale,
        );
        if (renewed != null && !api.isDisposed) api.updateAuthToken(renewed);
        return renewed;
      },
    );
  }
  return api;
}

/// Whether [token] is the one the live client uses for [accountId] right now,
/// and names no session to renew. Asked with nothing awaited before the token
/// is used: an account removed meanwhile has no live client any more. A
/// renewal that failed is no such answer, since a removal may have ended it.
bool _onlyItsServerCanTell(Ref ref, String accountId, String token) =>
    openWebUiSessionKey(token) == token &&
    liveOpenWebUiClient(ref, accountId)?.authToken == token;

/// [staleToken], [accountId]'s token on [config]'s server, renewed when it
/// names an Open WebUI 0.14.2 session this app keeps: through the auth state
/// for the account in use, through its vault for any other. Null when it
/// cannot be renewed.
Future<String?> _renewedOpenWebUiToken(
  Ref ref,
  String accountId,
  ServerConfig config,
  String staleToken,
) async {
  if (openWebUiSessionKey(staleToken) == staleToken) return null;
  try {
    if (liveOpenWebUiClient(ref, accountId) != null) {
      return await ref
          .read(authStateManagerProvider.notifier)
          .renewOpenWebUiSession(staleToken);
    }
    return await renewVaultedOpenWebUiSession(
      ref,
      accountId,
      config: config,
      staleToken: staleToken,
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

/// Renews the Open WebUI 0.14.2 session of [staleToken], read with [config]
/// for [accountId], an account not in use: the rotated refresh token goes to
/// its vault with the new access token, before the token is used. A token of
/// that session the vault took meanwhile (another renewal's) is answered
/// instead. Null when the vault keeps no such session: its refresh token is
/// only ever sent for the session [staleToken] names, to [config]'s server.
Future<String?> renewVaultedOpenWebUiSession(
  Ref ref,
  String accountId, {
  required ServerConfig config,
  required String staleToken,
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
  if (session == null ||
      jwtClaims(staleToken)?['sid'] != session.sessionId ||
      !sameOpenWebUiSession(vaulted.token, staleToken)) {
    return null;
  }
  if (vaulted.token != staleToken) return vaulted.token;
  final renewer = ref.read(openWebUiSessionRenewerProvider);
  final api = ref.read(savedCredentialAuthApiFactoryProvider)(
    serverConfig: config,
    workerManager: ref.read(workerManagerProvider),
  );
  var renewing = false;
  try {
    final OpenWebUiRenewal renewal;
    try {
      renewal = await renewer.renew(
        accountId: accountId,
        api: api,
        session: session,
        // Still in this account's vault once a removal, a sign-out or a
        // switch it waited for has gone.
        stillOwned: () async {
          final now = await storage.vaultedSignInFor(accountId);
          return now != null &&
              OpenWebUiNativeSession.tryDecode(
                    now.savedSignIn['password'],
                  )?.refreshToken ==
                  session.refreshToken;
        },
      );
    } on OpenWebUiRenewalWithdrawn {
      return null;
    }
    renewing = true;
    final manager = ref.read(authStateManagerProvider.notifier);
    var saved = false;
    var ended = false;
    try {
      saved = await storage.replaceVaultedSessionIfCurrent(
        accountId,
        expectedToken: vaulted.token,
        token: renewal.token,
        savedSignIn: renewal.session.credentials(
          serverId: accountId,
          username: vaulted.savedSignIn['username'] ?? '',
        ),
      );
    } finally {
      ended = manager.settleRenewal(
        accountId,
        config: config,
        token: renewal.token,
        saved: saved,
      );
    }
    if (ended) return null;
    if (!saved) {
      // Another renewal of the session saved this rotation first.
      final now = await storage.vaultedSignInFor(accountId);
      return now != null &&
              now.token != staleToken &&
              sameOpenWebUiSession(now.token, staleToken)
          ? now.token
          : null;
    }
    await renewer.saved(accountId, spent: session.refreshToken);
    return renewal.token;
  } finally {
    if (renewing) renewer.release(session.refreshToken);
    api.dispose();
  }
}
