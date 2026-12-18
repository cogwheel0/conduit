import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';

void main() {
  test('tokens renewed for one session share its key', () {
    final first = sessionToken(user: 'user-1', session: 'session-a', exp: 1);
    final renewed = sessionToken(user: 'user-1', session: 'session-a', exp: 2);
    check(first).not((it) => it.equals(renewed));
    check(openWebUiSessionKey(first)).equals(openWebUiSessionKey(renewed));
    check(sameOpenWebUiSession(first, renewed)).isTrue();
  });

  test('another session or another user is another key', () {
    final base = sessionToken(user: 'user-1', session: 'session-a');
    check(
      sameOpenWebUiSession(
        base,
        sessionToken(user: 'user-1', session: 'session-b'),
      ),
    ).isFalse();
    check(
      sameOpenWebUiSession(
        base,
        sessionToken(user: 'user-2', session: 'session-a'),
      ),
    ).isFalse();
  });

  test('a token naming no session is its own key', () {
    final legacy = legacyToken(user: 'user-1', exp: 1);
    check(openWebUiSessionKey(legacy)).equals(legacy);
    check(
      sameOpenWebUiSession(legacy, legacyToken(user: 'user-1', exp: 2)),
    ).isFalse();
    for (final other in [
      'opaque-token',
      // A refresh token names the session too, but never stands for it.
      sessionToken(user: 'user-1', session: 'session-a', typ: 'refresh'),
      sessionToken(user: '', session: 'session-a'),
      sessionToken(user: 'user-1', session: ''),
    ]) {
      check(openWebUiSessionKey(other)).equals(other);
    }
    check(openWebUiSessionKey(null)).isNull();
    check(openWebUiSessionKey('')).equals('');
    check(sameOpenWebUiSession(null, null)).isTrue();
    check(sameOpenWebUiSession(null, legacy)).isFalse();
  });

  test('an owner marker written before a renewal matches after it, and one '
      'written by a build before sessions still matches its token', () {
    final first = sessionToken(user: 'user-1', session: 'session-a', exp: 1);
    final renewed = sessionToken(user: 'user-1', session: 'session-a', exp: 2);
    final marker = openWebUiAccountOwnerMarker(token: first, userId: 'user-1');
    check(
      openWebUiAccountOwnerMarkerMatches(
        marker: marker,
        token: renewed,
        userId: 'user-1',
      ),
    ).isTrue();
    check(
      openWebUiAccountOwnerMarkerMatches(
        marker: marker,
        token: sessionToken(user: 'user-1', session: 'session-b'),
        userId: 'user-1',
      ),
    ).isFalse();

    final older = (
      tokenFingerprint: sha256.convert(utf8.encode(renewed)).toString(),
      userId: 'user-1',
    );
    check(
      openWebUiAccountOwnerMarkerMatches(
        marker: older,
        token: renewed,
        userId: 'user-1',
      ),
    ).isTrue();
    check(
      openWebUiAccountOwnerMarkerMatchesToken(marker: older, token: renewed),
    ).isTrue();
  });
}
