import '../models/openwebui_registry.dart';
import '../models/server_config.dart';
import 'token_validator.dart';

/// What checking a new address for a saved Open WebUI server found.
enum OpenWebUiAddressCheck {
  /// A token one of the server's accounts holds names that account's user
  /// there: it is the same server.
  sameServer,

  /// A token is accepted there for someone else's user, or every token was
  /// expired or refused and no account keeps a sign-in to renew one with.
  differentServer,

  /// The server's accounts keep a saved sign-in but no token that proved
  /// the address: none, or only expired or refused ones. Their password would
  /// go to the address unchecked, so sign in first.
  needsSignIn,

  /// None of the server's accounts keeps anything the address could receive.
  nothingToProtect,

  /// The address is on a host none of the server's routes uses, and the user
  /// chose not to send it a session to check it. Nothing was sent.
  declined,
}

/// What [checkOpenWebUiAddress] found, and the account whose token proved
/// the address when it is the same server.
typedef OpenWebUiAddressCheckResult = ({
  OpenWebUiAddressCheck result,
  String? provedBy,
});

/// Checks that [serverId]'s new [address] reaches the same server before it
/// is saved.
///
/// Every session kept for the server's accounts may be sent to whichever of
/// its addresses answers first, the active account's and the others' alike,
/// so the address has to prove itself with one of their tokens: the active
/// account's live one first, else one kept for another account. [userAt]
/// asks the new address whose token it is, and throws when it refuses it;
/// it is told whose token it sends, so it can pass that account's own proxy
/// cookie (see [keptAddressSessionHeaders]).
/// One stale token decides nothing: an expired one is not sent, and a
/// refused one gives way to the next account's. Only a token that names its
/// own user there proves the address.
///
/// Answering a health check only shows that some Open WebUI server is there,
/// and the token is a session. Before the first one goes to a host none of
/// the server's routes already uses, [confirmSendingSession] asks the user.
///
/// Whose the active account is can be known before it is recorded
/// ([liveUserId], of the session of [liveToken]). A session whose user is not
/// known proves nothing, so it is not sent, but it is asked about all the same:
/// the address may receive it once it is saved.
///
/// With [onlyAccountId] -- the account a proxy sign-in was captured for --
/// only that account's token is sent: it alone can prove the address for
/// the cookie, whichever account is active.
Future<OpenWebUiAddressCheckResult> checkOpenWebUiAddress({
  required OpenWebUiRegistry registry,
  required String serverId,
  required String address,
  required String? activeAccountId,
  String? onlyAccountId,
  required String? liveToken,
  required String? liveUserId,
  required Future<String?> Function(String accountId) keptTokenFor,
  required Set<String> accountsWithSession,
  required Future<bool> Function(Uri address) confirmSendingSession,
  required Future<String> Function(String accountId, String token) userAt,
}) async {
  final candidate = Uri.tryParse(address);
  final routes = registry.server(serverId)?.endpoints ?? const [];
  // A host one of the routes uses already receives these sessions.
  var mayReceiveSession =
      candidate != null &&
      routes.any((endpoint) => _sameOrigin(endpoint.url, candidate));
  final accounts = [
    for (final account in registry.accountsOn(serverId))
      if (onlyAccountId == null || account.id == onlyAccountId) account,
  ]..sort(
      (a, b) => (b.id == activeAccountId ? 1 : 0).compareTo(
        a.id == activeAccountId ? 1 : 0,
      ),
    );
  var keptToken = false;
  for (final account in accounts) {
    final active = account.id == activeAccountId;
    final userId = account.userId ?? (active ? liveUserId : null);
    final token = active ? liveToken : await keptTokenFor(account.id);
    if (token == null || token.isEmpty) continue;
    keptToken |= userId != null;
    if (TokenValidator.validateTokenFormat(token).isExpired) continue;
    if (!mayReceiveSession) {
      if (candidate == null || !await confirmSendingSession(candidate)) {
        return _found(OpenWebUiAddressCheck.declined);
      }
      mayReceiveSession = true;
    }
    if (userId == null) continue;
    final String user;
    try {
      user = await userAt(account.id, token);
    } catch (_) {
      // The server may have ended this session; another may still prove it.
      continue;
    }
    return user == userId
        ? _found(OpenWebUiAddressCheck.sameServer, provedBy: account.id)
        : _found(OpenWebUiAddressCheck.differentServer);
  }
  // No token proved the address, so it is not saved either way.
  if (accounts.any((account) => accountsWithSession.contains(account.id))) {
    return _found(OpenWebUiAddressCheck.needsSignIn);
  }
  return _found(
    keptToken
        ? OpenWebUiAddressCheck.differentServer
        : OpenWebUiAddressCheck.nothingToProtect,
  );
}

/// The session headers -- a reverse proxy's cookie -- that the first of
/// [accountIds] on [serverId] keeps for its address [endpointId], so checking
/// an edit of that address passes its proxy as the app already does, rather
/// than signing in to the proxy again.
///
/// Only while [draft] still reaches the address as stored: the same URL and
/// client certificate. Once either changes, the cookie was issued to
/// something else and nothing is returned; so too when [draft] already
/// carries a cookie of its own, from a proxy sign-in just made.
Map<String, String> keptAddressSessionHeaders({
  required OpenWebUiRegistry registry,
  required String serverId,
  required String? endpointId,
  required ServerConfig draft,
  required Iterable<String> accountIds,
}) {
  final stored = endpointId == null
      ? null
      : registry.server(serverId)?.endpoint(endpointId);
  if (stored == null ||
      draft.customHeaders.keys.any(isCapturedSessionHeader) ||
      !stored.sameSessionOwner(OpenWebUiEndpoint.fromConfig(draft))) {
    return const <String, String>{};
  }
  for (final accountId in accountIds) {
    final account = registry.account(accountId);
    if (account == null || account.serverId != serverId) continue;
    final kept = account.capturedHeaders[stored.id];
    if (kept != null && kept.isNotEmpty) return kept;
  }
  return const <String, String>{};
}

/// [draft] with the session headers -- a reverse proxy's cookie -- that
/// [from], a saved account's connection, carries.
///
/// Only while [draft] reaches where they were captured: the same URL and
/// client certificate. A cookie never goes to an address it was not captured
/// for, nor over one [draft] already carries.
ServerConfig withSessionHeadersOf(ServerConfig? from, ServerConfig draft) {
  if (from == null ||
      draft.customHeaders.keys.any(isCapturedSessionHeader) ||
      !OpenWebUiEndpoint.fromConfig(from)
          .sameSessionOwner(OpenWebUiEndpoint.fromConfig(draft))) {
    return draft;
  }
  return draft.copyWith(
    customHeaders: {
      ...draft.customHeaders,
      for (final entry in from.customHeaders.entries)
        if (isCapturedSessionHeader(entry.key)) entry.key: entry.value,
    },
  );
}

OpenWebUiAddressCheckResult _found(
  OpenWebUiAddressCheck result, {
  String? provedBy,
}) => (result: result, provedBy: provedBy);

/// Whether [url] and [other] share a scheme, host and port: a session sent
/// to one already goes to the other.
bool _sameOrigin(String url, Uri other) {
  final parsed = Uri.tryParse(url);
  if (parsed == null || parsed.host.isEmpty || other.host.isEmpty) {
    return false;
  }
  return parsed.scheme.toLowerCase() == other.scheme.toLowerCase() &&
      parsed.host.toLowerCase() == other.host.toLowerCase() &&
      parsed.port == other.port;
}
