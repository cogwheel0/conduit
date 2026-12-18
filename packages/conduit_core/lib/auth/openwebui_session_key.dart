import 'jwt_claims.dart';

/// What stays the same for as long as one Open WebUI session lasts.
///
/// From 0.14.2 Open WebUI renews a session's access token every few minutes
/// (`ACCESS_TOKEN_MAX_AGE`), and every one of them names the session (`sid`)
/// and its user (`id`). Those tokens are one session: whatever asks "is this
/// still the session I began under?" compares this key, never the token. A
/// token that names no session (any server before 0.14.2) is its own key, so
/// it compares exactly as the token does.
///
/// The signature is not checked: the key only tells two tokens Conduit was
/// given apart, it never trusts one.
String? openWebUiSessionKey(String? token) {
  if (token == null || token.isEmpty) return token;
  final claims = jwtClaims(token);
  if (claims == null || claims['typ'] != 'session') return token;
  final userId = claims['id'];
  final sessionId = claims['sid'];
  if (userId is! String ||
      userId.isEmpty ||
      sessionId is! String ||
      sessionId.isEmpty) {
    return token;
  }
  // NUL never occurs in a token, so a key cannot equal one.
  return 'openwebui-session\u0000$userId\u0000$sessionId';
}

/// Whether [next] may take the place of [current]: always, unless both
/// belong to one session and [next] was issued before [current] (`iat`,
/// then `exp`). A holder that read a token, waited, and then hands it on
/// must not undo a renewal that landed while it waited.
bool openWebUiTokenReplaces(String? current, String? next) {
  if (current == null || next == null || current == next) return true;
  if (!sameOpenWebUiSession(current, next)) return true;
  final was = jwtClaims(current);
  final now = jwtClaims(next);
  for (final claim in const ['iat', 'exp']) {
    final before = was?[claim];
    final after = now?[claim];
    if (before is! num || after is! num) continue;
    if (after != before) return after > before;
  }
  return true;
}

/// [current] when it renews [captured]'s session, otherwise [captured]:
/// what a holder that read [captured] earlier sends now. Never another
/// session's token.
String? latestOfSession(String? captured, String? current) =>
    current != null &&
        current.isNotEmpty &&
        sameOpenWebUiSession(captured, current) &&
        openWebUiTokenReplaces(captured, current)
    ? current
    : captured;

/// Whether [a] and [b] belong to the same Open WebUI session
/// ([openWebUiSessionKey]).
bool sameOpenWebUiSession(String? a, String? b) =>
    a == b || openWebUiSessionKey(a) == openWebUiSessionKey(b);
