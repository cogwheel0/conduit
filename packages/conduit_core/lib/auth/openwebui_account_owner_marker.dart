import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:riverpod/riverpod.dart';
import 'package:meta/meta.dart';

import '../persistence/persistence_keys.dart';
import '../persistence/preferences_store.dart';
import 'openwebui_session_key.dart';

/// [tokenFingerprint] is the token's own digest, exactly as builds before
/// 0.14.2's sessions wrote it, so going back to one of them on this profile
/// never reads the marker as another owner's (which purges). A token that
/// names a session also records [sessionFingerprint], its session's digest,
/// which a token renewed for that session still matches. Builds before it
/// ignore the field.
typedef OpenWebUiAccountOwnerMarker = ({
  String tokenFingerprint,
  String? sessionFingerprint,
  String userId,
});

abstract interface class OpenWebUiAccountOwnerMarkerStore {
  OpenWebUiAccountOwnerMarker? read(String serverId);

  Future<void> write(String serverId, OpenWebUiAccountOwnerMarker marker);

  Future<void> remove(String serverId);
}

final class PreferencesOpenWebUiAccountOwnerMarkerStore
    implements OpenWebUiAccountOwnerMarkerStore {
  const PreferencesOpenWebUiAccountOwnerMarkerStore();

  String _key(String serverId) {
    final serverFingerprint = sha256.convert(utf8.encode(serverId)).toString();
    return '${PreferenceKeys.openWebUiAccountOwnerPrefix}:$serverFingerprint';
  }

  @override
  OpenWebUiAccountOwnerMarker? read(String serverId) {
    if (!PreferencesStore.isReady) return null;
    final encoded = PreferencesStore.getString(_key(serverId));
    if (encoded == null || encoded.isEmpty) return null;
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! Map || decoded['version'] != 1) return null;
      final tokenFingerprint = decoded['tokenFingerprint'];
      final sessionFingerprint = decoded['sessionFingerprint'];
      final userId = decoded['userId'];
      if (tokenFingerprint is! String ||
          tokenFingerprint.isEmpty ||
          userId is! String ||
          userId.isEmpty) {
        return null;
      }
      return (
        tokenFingerprint: tokenFingerprint,
        sessionFingerprint:
            sessionFingerprint is String && sessionFingerprint.isNotEmpty
            ? sessionFingerprint
            : null,
        userId: userId,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(
    String serverId,
    OpenWebUiAccountOwnerMarker marker,
  ) async {
    if (!PreferencesStore.isReady) {
      throw StateError('Preferences are unavailable for account ownership');
    }
    await PreferencesStore.put(
      _key(serverId),
      jsonEncode(<String, Object>{
        'version': 1,
        'tokenFingerprint': marker.tokenFingerprint,
        'sessionFingerprint': ?marker.sessionFingerprint,
        'userId': marker.userId,
      }),
    );
  }

  @override
  Future<void> remove(String serverId) async {
    if (!PreferencesStore.isReady) {
      throw StateError('Preferences are unavailable for account ownership');
    }
    await PreferencesStore.remove(_key(serverId));
  }
}

@visibleForTesting
String openWebUiAccountTokenFingerprint(String token) => _digest(token);

/// One-way digest of [token]'s session ([openWebUiSessionKey]), or null for
/// a token that names none: one renewed for the session has the same.
String? _sessionFingerprint(String token) {
  final key = openWebUiSessionKey(token);
  return key == null || key == token ? null : _digest(key);
}

String _digest(String value) => sha256.convert(utf8.encode(value)).toString();

/// Whether [marker] was written for [token]: for the token itself, or for
/// the session a renewed token still names.
bool _fingerprints(OpenWebUiAccountOwnerMarker marker, String token) {
  if (marker.tokenFingerprint == _digest(token)) return true;
  final session = marker.sessionFingerprint;
  return session != null && session == _sessionFingerprint(token);
}

OpenWebUiAccountOwnerMarker? openWebUiAccountOwnerMarker({
  required String token,
  required String? userId,
}) {
  final normalizedUserId = userId?.trim();
  if (token.isEmpty || normalizedUserId == null || normalizedUserId.isEmpty) {
    return null;
  }
  return (
    tokenFingerprint: openWebUiAccountTokenFingerprint(token),
    sessionFingerprint: _sessionFingerprint(token),
    userId: normalizedUserId,
  );
}

bool openWebUiAccountOwnerMarkerMatches({
  required OpenWebUiAccountOwnerMarker? marker,
  required String token,
  required String? userId,
}) {
  final expected = openWebUiAccountOwnerMarker(token: token, userId: userId);
  return expected != null &&
      marker != null &&
      marker.userId == expected.userId &&
      _fingerprints(marker, token);
}

/// What Hermes keeps an account's continuation proof under: the session's
/// digest when the token names one (Open WebUI 0.14.2), which a renewal
/// keeps, else the token's own. A purge revokes both
/// ([openWebUiAccountOwnerProofKeys]).
String openWebUiAccountOwnerProofKey(OpenWebUiAccountOwnerMarker marker) =>
    marker.sessionFingerprint ?? marker.tokenFingerprint;

/// Every key Hermes may have kept [marker]'s owner's proof under.
Set<String> openWebUiAccountOwnerProofKeys(
  OpenWebUiAccountOwnerMarker marker,
) => {openWebUiAccountOwnerProofKey(marker), marker.tokenFingerprint};

/// Whether [marker] holds [token]'s own digest, the one builds before
/// 0.14.2's sessions check; a marker that matches [token] only by its
/// session (a renewal whose marker refresh did not finish) does not.
bool openWebUiAccountOwnerMarkerHoldsToken({
  required OpenWebUiAccountOwnerMarker? marker,
  required String token,
}) => marker != null && marker.tokenFingerprint == _digest(token);

bool openWebUiAccountOwnerMarkerMatchesToken({
  required OpenWebUiAccountOwnerMarker? marker,
  required String token,
}) => marker != null && _fingerprints(marker, token);

final openWebUiAccountOwnerMarkerStoreProvider =
    Provider<OpenWebUiAccountOwnerMarkerStore>(
      (ref) => const PreferencesOpenWebUiAccountOwnerMarkerStore(),
    );

/// Token/user pairs the server itself has accepted during this process.
///
/// An owner marker pins an account's database to a user *and* a token, so a
/// new token for the same user -- a silent re-login after the old one
/// expired, or a sign-in that lands in an existing account -- no longer
/// matches it. Purging the database there would throw away that user's
/// offline history and queued sends for nothing. This ledger is the proof
/// that lets those cases through: a pair is recorded only after a request to
/// the server succeeded with that token and returned that user, never from a
/// cached user, and it lives only in memory.
final class OpenWebUiValidatedIdentityLedger {
  static const int _capacity = 16;
  final List<String> _entries = <String>[];

  void record({required String token, required String userId}) {
    final key = _key(token, userId);
    if (key == null) return;
    _entries
      ..remove(key)
      ..add(key);
    if (_entries.length > _capacity) _entries.removeAt(0);
  }

  bool vouchesFor({required String token, required String? userId}) {
    final key = _key(token, userId);
    return key != null && _entries.contains(key);
  }

  void clear() => _entries.clear();

  static String? _key(String token, String? userId) {
    final normalized = userId?.trim();
    if (token.isEmpty || normalized == null || normalized.isEmpty) return null;
    // In memory only: a session the server accepted vouches for its
    // renewals too.
    final session = _sessionFingerprint(token) ?? _digest(token);
    return '$session:$normalized';
  }
}

final openWebUiValidatedIdentityLedgerProvider =
    Provider<OpenWebUiValidatedIdentityLedger>(
      (ref) => OpenWebUiValidatedIdentityLedger(),
    );

/// Whether [marker] may be carried over to [token]: it names the same user,
/// and the server has accepted [token] for that user in this process.
bool openWebUiAccountOwnerMarkerCarriesOver({
  required OpenWebUiAccountOwnerMarker? marker,
  required String token,
  required String? userId,
  required OpenWebUiValidatedIdentityLedger ledger,
}) {
  final normalized = userId?.trim();
  return marker != null &&
      normalized != null &&
      marker.userId == normalized &&
      ledger.vouchesFor(token: token, userId: normalized);
}

final openWebUiCachedAccountOwnerMismatchProvider =
    NotifierProvider<OpenWebUiCachedAccountOwnerMismatch, bool>(
      OpenWebUiCachedAccountOwnerMismatch.new,
    );

class OpenWebUiCachedAccountOwnerMismatch extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}
