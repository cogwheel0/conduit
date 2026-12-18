import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/conduit_core.dart';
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

  test('within a session a token issued earlier never replaces one issued '
      'later', () {
    final first = sessionToken(user: 'user-1', session: 'session-a', exp: 1);
    final renewed = sessionToken(user: 'user-1', session: 'session-a', exp: 2);
    check(openWebUiTokenReplaces(first, renewed)).isTrue();
    check(openWebUiTokenReplaces(renewed, first)).isFalse();
    // Another session, a sign-out, and tokens naming no session always do.
    check(
      openWebUiTokenReplaces(
        renewed,
        sessionToken(user: 'user-1', session: 'session-b', exp: 1),
      ),
    ).isTrue();
    check(openWebUiTokenReplaces(renewed, null)).isTrue();
    check(
      openWebUiTokenReplaces(
        legacyToken(user: 'user-1', exp: 2),
        legacyToken(user: 'user-1', exp: 1),
      ),
    ).isTrue();

    // What a holder that read the first token uses now: the renewal, never
    // another session's token, and never an earlier one.
    check(latestOfSession(first, renewed)).equals(renewed);
    check(latestOfSession(renewed, first)).equals(renewed);
    check(
      latestOfSession(first, sessionToken(user: 'user-1', session: 'other')),
    ).equals(first);
    check(latestOfSession(first, null)).equals(first);

    // The auth state's every publication goes through this: an earlier
    // token of the session in use keeps the later one, and nothing else of
    // what is published changes.
    const signedIn = AuthState(status: AuthStatus.authenticated);
    final kept = withoutEarlierSessionToken(
      current: signedIn.copyWith(token: renewed),
      next: signedIn.copyWith(token: first, error: 'published'),
    );
    check(kept.token).equals(renewed);
    check(kept.error).equals('published');
    final another = sessionToken(user: 'user-1', session: 'session-b');
    check(
      withoutEarlierSessionToken(
        current: signedIn.copyWith(token: renewed),
        next: signedIn.copyWith(token: another),
      ).token,
    ).equals(another);
    check(
      withoutEarlierSessionToken(
        current: signedIn.copyWith(token: first),
        next: signedIn.copyWith(token: renewed),
      ).token,
    ).equals(renewed);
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
      sessionFingerprint: null,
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

  test('a marker this build writes reads as the same owner to the build '
      'before it, for the same token', () async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    addTearDown(PreferencesStore.debugReset);
    const store = PreferencesOpenWebUiAccountOwnerMarkerStore();
    for (final token in [
      sessionToken(user: 'user-1', session: 'session-a'),
      legacyToken(user: 'user-1'),
    ]) {
      final marker = openWebUiAccountOwnerMarker(
        token: token,
        userId: 'user-1',
      )!;
      // What Hermes keys its saved continuation proof on, and revokes it
      // under: the token's own digest, as before.
      check(
        marker.tokenFingerprint,
      ).equals(sha256.convert(utf8.encode(token)).toString());
      await store.write('server-1', marker);
      final key = PreferencesStore.keys().singleWhere(
        (k) => k.startsWith(PreferenceKeys.openWebUiAccountOwnerPrefix),
      );
      check(
        _baseOwnerMarkerMatches(
          PreferencesStore.getString(key),
          token: token,
          userId: 'user-1',
        ),
      ).isTrue();
    }
  });
}

/// The owner-marker check of the build before this change (6e4ef0df7a,
/// `PreferencesOpenWebUiAccountOwnerMarkerStore.read` and
/// `openWebUiAccountOwnerMarkerMatches`): a mismatch there purges the
/// account's database on a cold start, so a profile this build wrote must
/// still pass it.
bool _baseOwnerMarkerMatches(
  String? encoded, {
  required String token,
  required String userId,
}) {
  if (encoded == null || encoded.isEmpty) return false;
  final decoded = jsonDecode(encoded);
  if (decoded is! Map || decoded['version'] != 1) return false;
  final fingerprint = decoded['tokenFingerprint'];
  final owner = decoded['userId'];
  if (fingerprint is! String || fingerprint.isEmpty) return false;
  if (owner is! String || owner.isEmpty) return false;
  return fingerprint == sha256.convert(utf8.encode(token)).toString() &&
      owner == userId.trim();
}
