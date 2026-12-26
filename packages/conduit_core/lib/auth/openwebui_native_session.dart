import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/auth/sign_in_failure.dart' show isOpenWebUiError;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// An Open WebUI 0.14.2 session this app renews: what the account's saved
/// sign-in ([AuthTypes.openWebUiSession]) keeps, as JSON in its `password`
/// field, so every path that moves, vaults or deletes a saved sign-in moves,
/// vaults or deletes it too. It never holds a password.
@immutable
final class OpenWebUiNativeSession {
  const OpenWebUiNativeSession({
    required this.refreshToken,
    required this.sessionId,
    required this.userId,
    this.refreshExpiresAt,
  });

  final String refreshToken;
  final String sessionId;
  final String userId;

  /// When the session ends, in the server's epoch seconds.
  final int? refreshExpiresAt;

  String encode() => jsonEncode(<String, Object>{
    'v': 1,
    'refresh_token': refreshToken,
    'session_id': sessionId,
    'user_id': userId,
    'refresh_expires_at': ?refreshExpiresAt,
  });

  /// Null for anything that is not one this build wrote.
  static OpenWebUiNativeSession? tryDecode(String? payload) {
    if (payload == null || payload.isEmpty) return null;
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map || decoded['v'] != 1) return null;
      final refresh = decoded['refresh_token'];
      final session = decoded['session_id'];
      final user = decoded['user_id'];
      final expires = decoded['refresh_expires_at'];
      if (refresh is! String || refresh.isEmpty) return null;
      if (session is! String || session.isEmpty) return null;
      if (user is! String || user.isEmpty) return null;
      return OpenWebUiNativeSession(
        refreshToken: refresh,
        sessionId: session,
        userId: user,
        refreshExpiresAt: expires is int ? expires : null,
      );
    } on FormatException {
      return null;
    }
  }

  /// The saved sign-in that keeps this session, for [serverId]'s account
  /// signed in as [username].
  Map<String, String> credentials({
    required String serverId,
    required String username,
  }) => <String, String>{
    'serverId': serverId,
    'username': username,
    'password': encode(),
    'authType': AuthTypes.openWebUiSession,
  };

  @override
  bool operator ==(Object other) =>
      other is OpenWebUiNativeSession &&
      other.refreshToken == refreshToken &&
      other.sessionId == sessionId &&
      other.userId == userId &&
      other.refreshExpiresAt == refreshExpiresAt;

  @override
  int get hashCode =>
      Object.hash(refreshToken, sessionId, userId, refreshExpiresAt);

  @override
  String toString() => 'OpenWebUiNativeSession(<redacted>)';
}

/// Why Open WebUI refused to renew a session, for good.
enum OpenWebUiSessionEndReason {
  /// It expired, was revoked (here, on the web, by an administrator, by a
  /// password change), or its refresh token was spent twice.
  ended,

  /// The server no longer lets apps keep sessions
  /// (`ENABLE_BEARER_SESSIONS=false`).
  disabled,

  /// The server took this app for a browser: a cookie of its own went with
  /// the request. A bug here, never the user's.
  takenForBrowser,

  /// The server has no session routes any more (an older version).
  unsupported,
}

/// Open WebUI refused to renew a session for good. Carries no token, and no
/// text from the server, so it is safe to log.
final class OpenWebUiSessionEnded implements Exception {
  const OpenWebUiSessionEnded(this.reason);

  final OpenWebUiSessionEndReason reason;

  @override
  String toString() => 'OpenWebUiSessionEnded(${reason.name})';
}

/// Whether [error], from a session route, refuses the session for good:
/// null for anything a later try may answer (no answer, a timeout, 429, a
/// server error, a sign-in proxy's answer).
OpenWebUiSessionEnded? openWebUiSessionEndedBy(Object error) {
  if (error is! DioException) return null;
  final response = error.response;
  final status = response?.statusCode;
  if (response == null || status == null) return null;
  if (!isOpenWebUiError(response)) return null;
  final detail = (response.data as Map)['detail'];
  return switch (status) {
    403 when detail == 'Bearer sessions are disabled.' =>
      const OpenWebUiSessionEnded(OpenWebUiSessionEndReason.disabled),
    403 when detail == 'Use the browser session endpoints.' =>
      const OpenWebUiSessionEnded(OpenWebUiSessionEndReason.takenForBrowser),
    401 || 403 => const OpenWebUiSessionEnded(OpenWebUiSessionEndReason.ended),
    404 || 405 => const OpenWebUiSessionEnded(
      OpenWebUiSessionEndReason.unsupported,
    ),
    _ => null,
  };
}

/// A renewal that sent nothing: the session it was for stopped being its
/// asker's while it waited out a hold ([OpenWebUiSessionRenewer.renew]).
final class OpenWebUiRenewalWithdrawn implements Exception {
  const OpenWebUiRenewalWithdrawn();
}

/// A session's access token, and the session to renew it with next.
typedef OpenWebUiRenewal = ({String token, OpenWebUiNativeSession session});

/// What the server lists this app's sessions as: the kind of device, never
/// the device's own name. A host that can tell an iPad overrides it.
final openWebUiSessionNameProvider = Provider<String>(
  (ref) => openWebUiSessionNameFor(Platform.operatingSystem),
);

/// The session name for [operatingSystem] (`Platform.operatingSystem`), an
/// iPad when [tablet] on iOS. Fixed English, as the server lists it.
String openWebUiSessionNameFor(String operatingSystem, {bool tablet = false}) =>
    switch (operatingSystem) {
      'ios' when tablet => 'Conduit on iPad',
      'ios' => 'Conduit on iPhone',
      'android' => 'Conduit on Android',
      'macos' => 'Conduit on Mac',
      _ => 'Conduit',
    };

/// The session [answer] (a `credentials()` answer of Open WebUI 0.14.2)
/// carries, or null when it carries none.
OpenWebUiRenewal? openWebUiRenewalFrom(Map<String, dynamic> answer) {
  final token = answer['token'];
  final refresh = answer['refresh_token'];
  final session = answer['session_id'];
  if (token is! String || refresh is! String || session is! String) {
    return null;
  }
  final user = jwtClaims(token)?['id'];
  if (user is! String || user.isEmpty) return null;
  final expires = answer['refresh_expires_at'];
  return (
    token: token,
    session: OpenWebUiNativeSession(
      refreshToken: refresh,
      sessionId: session,
      userId: user,
      refreshExpiresAt: expires is int ? expires : null,
    ),
  );
}

/// Turns [signInToken], what a password, LDAP or two-step sign-in just
/// returned, into a session this app renews: null when the token names no
/// session (a server before 0.14.2), which keeps the sign-in as it is.
///
/// The sign-in's own session, kept with a refresh token nobody has, is
/// ended once the new one exists when [endSignInSession] (Open WebUI 0.14.2
/// keeps it 90 days). From 0.14.3 it ends with its token, and ending it
/// would drop every live connection of the user's.
Future<OpenWebUiRenewal?> openOpenWebUiNativeSession(
  ApiService api,
  String signInToken, {
  required String name,
  bool endSignInSession = false,
}) async {
  if (openWebUiSessionKey(signInToken) == signInToken) return null;
  final opened = openWebUiRenewalFrom(
    await api.createAuthSession(name: name, signInToken: signInToken),
  );
  if (opened == null) {
    throw StateError('Open WebUI answered a session request without one');
  }
  final signInSession = jwtClaims(signInToken)?['sid'];
  if (endSignInSession &&
      signInSession is String &&
      signInSession != opened.session.sessionId) {
    try {
      // Best effort, and never what a sign-in waits long for.
      await api
          .revokeAuthSession(signInSession, bearer: opened.token)
          .timeout(const Duration(seconds: 5));
    } catch (error) {
      // It ends on its own, unused, when its time runs out.
      DebugLogger.warning(
        'sign-in-session-left',
        scope: 'auth/session',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
  DebugLogger.auth('native-session-opened', scope: 'auth/session');
  return opened;
}

/// The key [refreshToken]'s request record is kept under: its digest.
String openWebUiSessionRequestKey(String refreshToken) =>
    sha256.convert(utf8.encode(refreshToken)).toString();

/// The refresh in flight for a refresh token: its request id, kept under a
/// digest of that token through [SecureCredentialStorage]. Keyed by the
/// token, not the account: a merge moves the token to another account, and
/// a refresh of one token never touches another's record.
final class OpenWebUiSessionRequests {
  OpenWebUiSessionRequests(this._storage);

  final SecureCredentialStorage _storage;

  static String _digest(String refreshToken) =>
      openWebUiSessionRequestKey(refreshToken);

  /// The request id a refresh of [refreshToken] went with and never heard
  /// back from, or null.
  Future<String?> pendingFor(String refreshToken) =>
      _storage.getOpenWebUiSessionRequest(_digest(refreshToken));

  Future<void> save(String refreshToken, String requestId) =>
      _storage.saveOpenWebUiSessionRequest(_digest(refreshToken), requestId);

  Future<void> clear(String refreshToken) =>
      _storage.deleteOpenWebUiSessionRequest(_digest(refreshToken));
}

/// Renews Open WebUI 0.14.2 sessions: once at a time per refresh token, with
/// a request id saved before each refresh is sent, so a retry after a lost
/// answer (the process killed included) gets the same rotation back instead
/// of reading as a replay, which ends the session.
///
/// The rotated refresh token must be saved (with the account's saved
/// sign-in) before its access token is used, and [saved] called after: until
/// then a renewal of the spent token is sent with the same request, and Open
/// WebUI answers it with the same rotation and an access token of its own
/// time (`rotate_session`'s retry).
class OpenWebUiSessionRenewer {
  OpenWebUiSessionRenewer(this._requests, {String Function()? newRequestId})
    : _newRequestId = newRequestId ?? (() => const Uuid().v4());

  final OpenWebUiSessionRequests _requests;
  final String Function() _newRequestId;

  /// Renewals by the refresh token they spend: in flight, or answered and
  /// not yet released by every caller ([release]). Until then an asker of
  /// that token gets this renewal, never a second spend of it.
  final Map<String, Future<OpenWebUiRenewal>> _running = {};

  /// Callers of each renewal in [_running] that have not released it.
  final Map<String, int> _holders = {};

  /// Sessions the server ended, by the refresh token it refused.
  final Map<String, OpenWebUiSessionEnded> _ended = {};

  /// How long a hold waits for a renewal already running, or for a hold
  /// before it: never forever, whatever the network does.
  static const holdWaitLimit = Duration(seconds: 10);

  /// Renewals in flight, by account, for a hold to wait for: each until its
  /// rotation is saved (every caller has [release]d it) or it failed.
  final Map<String, Future<void>> _runningFor = {};

  /// Completed as the renewal of a refresh token is released or fails.
  final Map<String, Completer<void>> _settles = {};

  /// Holds taken ([holdRenewalsOf]) and not yet let go, by account: each
  /// one counts, however they overlap.
  final Map<String, Set<Future<void>>> _holds = {};

  Future<void>? _heldBy(String accountId) {
    final held = _holds[accountId];
    return held == null ? null : Future.wait(held);
  }

  /// [stillOwned] is asked once a hold this renewal waited out has gone:
  /// what the hold was for (a sign-out, a removal, a switch) may have taken
  /// the session from whoever asked. Not theirs any more, nothing is sent
  /// and the renewal ends with [OpenWebUiRenewalWithdrawn].
  Future<OpenWebUiRenewal> renew({
    required String accountId,
    required ApiService api,
    required OpenWebUiNativeSession session,
    Future<bool> Function()? stillOwned,
  }) {
    final spent = session.refreshToken;
    final ended = _ended[spent];
    if (ended != null) return Future.error(ended);
    final running = _running[spent];
    if (running != null) {
      _holders[spent] = (_holders[spent] ?? 0) + 1;
      return running;
    }
    // Running, for a hold to wait for, only once past any hold: one waiting
    // for a hold is not what a later hold waits for (each would wait on the
    // other).
    final renewal = _afterHolds(accountId, api, session, stillOwned);
    _running[spent] = renewal;
    _holders[spent] = 1;
    // A failed renewal is not kept: the next asker sends the saved request.
    renewal.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {
        if (identical(_running[spent], renewal)) {
          _running.remove(spent);
          _holders.remove(spent);
        }
      },
    ).ignore();
    return renewal;
  }

  /// Each caller of [renew] calls this once it has saved the rotation of
  /// [spent] ([saved] first), or given up on saving it: the renewal goes
  /// once every caller has.
  void release(String spent) {
    final left = (_holders[spent] ?? 0) - 1;
    if (left > 0) {
      _holders[spent] = left;
      return;
    }
    _holders.remove(spent);
    _running.remove(spent);
    _settle(spent);
  }

  void _settle(String spent) {
    final settles = _settles.remove(spent);
    if (settles != null && !settles.isCompleted) settles.complete();
  }

  /// Waits out every hold of [accountId], then renews. The last look for a
  /// hold and the renewal's registration ([_runningFor]) are one synchronous
  /// step: a hold taken after it waits for this renewal, never one before.
  Future<OpenWebUiRenewal> _afterHolds(
    String accountId,
    ApiService api,
    OpenWebUiNativeSession session,
    Future<bool> Function()? stillOwned,
  ) async {
    var waited = false;
    for (;;) {
      for (var held = _heldBy(accountId); held != null;) {
        waited = true;
        await held;
        held = _heldBy(accountId);
      }
      if (!waited || stillOwned == null) break;
      if (!await stillOwned()) throw const OpenWebUiRenewalWithdrawn();
      // Asking waited: a hold taken meanwhile is waited out, and asked after.
      if (_heldBy(accountId) == null) break;
    }
    final spent = session.refreshToken;
    final settles = _settles[spent] = Completer<void>();
    final work = _renew(accountId, api, session, stillOwned);
    work.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {
        if (identical(_settles[spent], settles)) _settle(spent);
      },
    ).ignore();
    // Until its rotation is saved: a hold that reads the session after it
    // reads the rotated one.
    final settled = settles.future;
    _runningFor[accountId] = settled;
    settled.whenComplete(() {
      if (identical(_runningFor[accountId], settled)) {
        _runningFor.remove(accountId);
      }
    }).ignore();
    return work;
  }

  /// Completes once the renewal of [accountId] running now, past its holds,
  /// is released or failed; null when none is.
  Future<void>? runningFor(String accountId) => _runningFor[accountId];

  /// Holds the renewals of [accountIds] while a sign-out, a removal or a
  /// switch moves or ends their sessions: one running is waited for, up to
  /// [holdWaitLimit], and one asked for meanwhile waits until the returned
  /// release is called. A renewal still running after the limit commits
  /// nothing: what the hold was for has begun an auth attempt of its own.
  Future<void Function()> holdRenewalsOf(Iterable<String> accountIds) async {
    final ids = accountIds.toSet();
    final released = Completer<void>();
    final before = <Future<void>>[
      for (final id in ids) ...?_holds[id],
      for (final id in ids) ?_runningFor[id],
    ];
    for (final id in ids) {
      (_holds[id] ??= {}).add(released.future);
    }
    await Future.wait(before).timeout(holdWaitLimit, onTimeout: () => []);
    return () {
      if (released.isCompleted) return;
      released.complete();
      for (final id in ids) {
        final held = _holds[id];
        if (held != null && held.remove(released.future) && held.isEmpty) {
          _holds.remove(id);
        }
      }
    };
  }

  /// Whether Open WebUI itself refused [refreshToken] for good.
  bool refusedByServer(String refreshToken) => _ended.containsKey(refreshToken);

  /// The rotation of [spent] is saved: its request is done.
  Future<void> saved(String accountId, {required String spent}) async {
    try {
      await _requests.clear(spent);
    } catch (_) {
      // Paired with a spent token, it is ignored from now on.
    }
  }

  Future<OpenWebUiRenewal> _renew(
    String accountId,
    ApiService api,
    OpenWebUiNativeSession session,
    Future<bool> Function()? stillOwned,
  ) async {
    final spent = session.refreshToken;
    // Written before anything is sent: a failed write sends nothing.
    final pending = await _requests.pendingFor(spent);
    final requestId = pending ?? _newRequestId();
    await _requests.save(spent, requestId);
    // Asked once more as it leaves: a hold waits for a running renewal only
    // so long, and the account may be gone by now. Nothing is awaited
    // between this answer and the request.
    if (stillOwned != null && !await stillOwned()) {
      // An id stored before this attempt is a refresh whose answer was lost:
      // kept, as the server gives its rotation back only to that id. One
      // made now went nowhere.
      if (pending == null) {
        try {
          await _requests.clear(spent);
        } catch (_) {}
      }
      throw const OpenWebUiRenewalWithdrawn();
    }
    final Map<String, dynamic> answer;
    try {
      answer = await api.refreshAuthSession(
        refreshToken: spent,
        requestId: requestId,
      );
    } catch (error) {
      final ended = openWebUiSessionEndedBy(error);
      if (ended == null) rethrow;
      _ended[spent] = ended;
      DebugLogger.auth(
        'native-session-ended',
        scope: 'auth/session',
        data: {'reason': ended.reason.name},
      );
      try {
        await _requests.clear(spent);
      } catch (_) {}
      throw ended;
    }
    final renewal = openWebUiRenewalFrom(answer);
    if (renewal == null || renewal.session.userId != session.userId) {
      throw StateError('Open WebUI answered a refresh without the session');
    }
    DebugLogger.auth('native-session-renewed', scope: 'auth/session');
    return renewal;
  }
}

final openWebUiSessionRenewerProvider = Provider<OpenWebUiSessionRenewer>(
  (ref) => OpenWebUiSessionRenewer(
    OpenWebUiSessionRequests(
      SecureCredentialStorage(instance: ref.watch(secureStorageProvider)),
    ),
  ),
);
