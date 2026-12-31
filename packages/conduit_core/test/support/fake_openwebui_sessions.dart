/// An Open WebUI 0.14.2 server's sessions, for the renewal tests: what a
/// native client meets, from `openwebui-src` (`utils/sessions.py`,
/// `routers/sessions.py`, `utils/auth.py`).
///
/// - `/signin` gives an access token for a session nobody can refresh (the
///   "API client" row); `POST /sessions` turns a sign-in at most minutes old
///   into a session with a refresh token.
/// - `/sessions/refresh` rotates the refresh token. The same token with the
///   same `request_id` gets the last rotation again (the safe retry); any
///   other spend of an earlier one revokes the session.
/// - Every request checks that the token's session is live and its time is
///   not up, on [clock].
/// - A web sign-in (`/sessions/requests`, then the approval page, then
///   `/sessions/exchange`): [approve] stands for the page, answering the
///   callback the server sends the web view to.
/// - [version] `0.14.1` signs in with a token that names no session, and
///   knows no session routes.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

final class FakeOpenWebUiSessions implements HttpClientAdapter {
  FakeOpenWebUiSessions({
    this.version = '0.14.2',
    this.accessLifetime = const Duration(minutes: 15),
    this.bearerSessions = true,
  });

  String version;
  Duration accessLifetime;
  bool bearerSessions;

  /// Whether `/api/config` tells an account more than anybody.
  var namesAccountSettings = true;

  /// Whether an account has a calendar, as the administrator set it.
  var calendar = true;

  /// The one transport `/api/config` allows, if it names one.
  bool? websocketOnly;

  /// What `/health` answers; not 200 while the server restarts.
  var healthStatus = 200;

  /// While set, a read of the voices waits for it.
  Completer<void>? holdVoices;

  /// How often `/api/config` is answered before it no longer is, so that a
  /// client that never stops asking ends.
  var configAnswersLeft = 1000;

  /// Users by email: their id and password.
  final users = <String, ({String id, String password})>{};

  final _sessions = <String, _Session>{};
  var _counter = 0;

  /// Each request, as `METHOD /path`.
  final requests = <String>[];

  /// Refreshes answered, with the `request_id` each was sent with.
  final refreshes = <({String refreshToken, String? requestId})>[];

  /// The next refresh rotates, but its answer never arrives.
  var dropNextRefreshAnswer = false;

  /// Every request fails as if the network were gone, while set.
  var offline = false;

  /// Refreshes fail as if the network were gone, while set.
  var refreshOffline = false;

  /// Checks of a token (`GET /api/v1/auths/`) fail as if the network were
  /// gone, while set.
  var userChecksOffline = false;

  /// Checks of a token are answered by a sign-in proxy in front of the
  /// server, with its own HTML 401 page, while set.
  var proxyPageOnUserChecks = false;

  /// Refreshes are answered by that proxy's page, while set.
  var proxyPageOnRefresh = false;

  /// While set, a refresh waits for it before it is answered; [refreshAsked]
  /// completes when one does.
  Completer<void>? holdRefresh;
  final refreshAsked = Completer<void>();

  /// While set, a check of a token waits for it; [userCheckAsked]
  /// completes when one does (replace it to wait for the next).
  Completer<void>? holdUserChecks;
  var userCheckAsked = Completer<void>();

  /// The `Cookie` header each password or LDAP sign-in came with.
  final signInCookies = <String?>[];

  /// The cookies of every request, in order.
  final cookies = <String?>[];

  /// While set, a sign-out sent to [holdSignOutsTo] waits for it;
  /// [signOutAsked] completes when one does.
  Completer<void>? holdSignOuts;
  String? holdSignOutsTo;
  final signOutAsked = Completer<void>();

  /// A sign-out sent to this host fails, as a server error.
  String? failSignOutsTo;

  /// Each sign-out: the server it was sent to, its bearer, the session that
  /// names, and its `Cookie` header.
  final signOuts =
      <({String host, String? bearer, String? session, String? cookie})>[];

  /// The `Cookie` header each web sign-in request came with.
  final webSignInCookies = <String?>[];

  /// While set, a password or LDAP sign-in waits for it; [signInAsked]
  /// completes when one does (replace it to wait for the next).
  Completer<void>? holdSignIns;
  var signInAsked = Completer<void>();

  /// Every token is refused while set, as a server that ended them all.
  var refuseTokens = false;

  /// While set, no request is ever answered: a server that stopped
  /// answering without closing the connection.
  var hangs = false;

  /// The authenticator code a two-step change takes, and every code sent.
  var twoStepCode = '123456';
  final twoStepCodes = <String>[];

  /// While set, `POST /sessions` wants a sign-in from the last few minutes
  /// and has none (403 `reauthentication_required`).
  var signInTooOld = false;

  /// While set, a web sign-in request (`/sessions/requests`) waits for it;
  /// [webSignInRequestAsked] completes when one does (replace it for the
  /// next).
  Completer<void>? holdWebSignInRequests;
  var webSignInRequestAsked = Completer<void>();

  /// While set, an exchange waits for it; [exchangeAsked] completes when one
  /// does. [exchangeHosts]: the server each exchange was sent to.
  Completer<void>? holdExchanges;
  var exchangeAsked = Completer<void>();
  final exchangeHosts = <String>[];

  /// Web sign-in requests, by id, as `/sessions/requests` took them.
  final webSignIns = <String, Map<String, dynamic>>{};

  var _expiredUpTo = 0;

  /// Every access token issued so far has run out of time, as 15 minutes
  /// passing does: the device's clock is not what decides it.
  void expireAccessTokens() => _expiredUpTo = _counter;

  /// The session [sessionId] ends, as one revoked from the web does.
  void revoke(String sessionId) => _sessions[sessionId]?.revoked = true;

  /// The live sessions of [userId], by name.
  List<String> liveSessionNames(String userId) => [
    for (final s in _sessions.values)
      if (s.userId == userId && !s.revoked) s.name,
  ];

  /// The approval page's answer when the user of [email] approves request
  /// [requestId]: the callback the server sends the web view to
  /// (`authorize`), with a code that lasts 60 seconds.
  String approve(String requestId, String email) {
    final request = webSignIns[requestId]!;
    final userId = users[email]!.id;
    final code = _token({
      'typ': 'session_code',
      'id': userId,
      'sid': requestId,
      'exp': _now() + 60,
      'jti': 'code-${++_counter}',
    });
    request['user_id'] = userId;
    request['code'] = code;
    final callback = Uri.parse(request['redirect_uri'] as String);
    return callback
        .replace(queryParameters: {'code': code, 'state': request['state']})
        .toString();
  }

  /// An access token for [userId], as a sign-in at the identity provider gives.
  String issueTo(String userId) => _access(_start(userId, 'Browser'));

  bool sessionLive(String sessionId) =>
      _sessions[sessionId]?.revoked == false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add('${options.method} $path');
    cookies.add(options.headers['Cookie'] as String?);
    if (hangs) await Completer<void>().future;
    if (offline) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'offline',
      );
    }
    final body = await _body(requestStream);
    if (options.method == 'GET' && path == '/api/v1/auths/') {
      if (!userCheckAsked.isCompleted) userCheckAsked.complete();
      await holdUserChecks?.future;
    }
    if (path == '/api/v1/auths/sessions/requests') {
      webSignInCookies.add(options.headers['Cookie'] as String?);
      if (!webSignInRequestAsked.isCompleted) webSignInRequestAsked.complete();
      await holdWebSignInRequests?.future;
    }
    if (path == '/api/v1/auths/sessions/exchange') {
      exchangeHosts.add(options.uri.host);
      if (!exchangeAsked.isCompleted) exchangeAsked.complete();
      await holdExchanges?.future;
    }
    if (path == '/api/v1/auths/signin' || path == '/api/v1/auths/ldap') {
      signInCookies.add(options.headers['Cookie'] as String?);
      if (!signInAsked.isCompleted) signInAsked.complete();
      await holdSignIns?.future;
    }
    final bearer = (options.headers['Authorization'] as String?)
        ?.replaceFirst('Bearer ', '');
    final native = version != '0.14.1';
    switch ((options.method, path)) {
      case ('GET', '/health') when healthStatus != 200:
        return _detail(healthStatus, 'Later.');
      case ('GET', '/health'):
        return _json({'status': true});
      case ('GET', '/api/v1/audio/voices'):
        await holdVoices?.future;
        return _json({'voices': <Object?>[]});
      case ('GET', '/api/config') when configAnswersLeft-- <= 0:
        return _detail(500, 'Asked too often.');
      case ('GET', '/api/config'):
        return _json({
          'status': true,
          'name': 'Open WebUI',
          'version': version,
          'features': {
            'auth_sessions': bearerSessions,
            'enable_websocket': ?websocketOnly,
            // A token that ran out is not refused here: it is answered as
            // nobody.
            if (_authorized(bearer) != null && namesAccountSettings)
              'enable_calendar': calendar,
          },
        });
      case ('POST', '/api/v1/auths/signin' || '/api/v1/auths/ldap'):
        // LDAP names its user `user`, by the same address here.
        final user = users[body['email'] ?? body['user']];
        if (native && !bearerSessions) {
          return _detail(403, 'Bearer sessions are disabled.');
        }
        if (user == null || user.password != body['password']) {
          return _detail(400, 'The email or password provided is incorrect.');
        }
        final token = native
            ? _access(_start(user.id, 'API client'))
            : _token({'id': user.id, 'jti': 'access-${++_counter}'});
        return _json({'token': token, 'token_type': 'Bearer', ..._user(user.id)});
      case ('GET', '/api/v1/auths/') when proxyPageOnUserChecks:
        return ResponseBody.fromString(
          '<html><body>Sign in to the proxy</body></html>',
          401,
          headers: {
            Headers.contentTypeHeader: ['text/html; charset=utf-8'],
          },
        );
      case ('GET', '/api/v1/auths/') when userChecksOffline:
        throw DioException.connectionError(
          requestOptions: options,
          reason: 'offline',
        );
      case ('GET', '/api/v1/auths/'):
        final userId = _authorized(bearer);
        return userId == null ? _refused(bearer) : _json(_user(userId));
      case ('POST', '/api/v1/auths/signout'):
        signOuts.add((
          host: options.uri.host,
          bearer: bearer,
          session: _claims(bearer)?['sid'] as String?,
          cookie: options.headers['Cookie'] as String?,
        ));
        if (options.uri.host == holdSignOutsTo) {
          if (!signOutAsked.isCompleted) signOutAsked.complete();
          await holdSignOuts?.future;
        }
        if (options.uri.host == failSignOutsTo) {
          return _detail(500, 'Internal Server Error');
        }
        // Signing out takes a token the server still accepts.
        if (_authorized(bearer) == null) return _refused(bearer);
        final sid = _claims(bearer)?['sid'];
        if (sid is String) _sessions[sid]?.revoked = true;
        return _json({'status': true});
      case ('POST', '/api/v1/auths/sessions') when native:
        final userId = _authorized(bearer);
        if (userId == null) return _refused(bearer);
        if (signInTooOld) return _detail(403, 'reauthentication_required');
        final session = _start(userId, body['name'] as String);
        return _json(_credentials(session));
      case ('POST', '/api/v1/auths/sessions/requests') when native:
        if (!bearerSessions) {
          return _detail(403, 'Bearer sessions are disabled.');
        }
        return _webSignInRequest(body);
      case ('POST', '/api/v1/auths/sessions/exchange') when native:
        if (!bearerSessions) {
          return _detail(403, 'Bearer sessions are disabled.');
        }
        return _exchange(body);
      case ('POST', '/api/v1/auths/sessions/refresh') when native:
        if (!refreshAsked.isCompleted) refreshAsked.complete();
        await holdRefresh?.future;
        if (proxyPageOnRefresh) {
          return ResponseBody.fromString(
            '<html><body>Sign in to the proxy</body></html>',
            401,
            headers: {
              Headers.contentTypeHeader: ['text/html; charset=utf-8'],
            },
          );
        }
        if (refreshOffline) {
          throw DioException.connectionError(
            requestOptions: options,
            reason: 'offline',
          );
        }
        return _refresh(options, body);
      case ('DELETE', final p) when native && p.startsWith('/api/v1/auths/sessions/'):
        if (_authorized(bearer) == null) return _refused(bearer);
        _sessions[p.substring('/api/v1/auths/sessions/'.length)]?.revoked = true;
        return _json({'status': true});
      case ('POST', '/api/v1/auths/mfa/replace'):
        if (_authorized(bearer) == null) return _refused(bearer);
        twoStepCodes.add('${body['code']}');
        return body['code'] == twoStepCode
            ? _json({
                'next_step': 'enroll',
                'challenge_token': 'challenge-${++_counter}',
                'expires_in': 300,
              })
            : _detail(401, 'Invalid or already used code.');
      case (_, final p)
          when !native && p.startsWith('/api/v1/auths/sessions'):
        return _detail(404, 'Not Found');
      default:
        // Any other route: answered for a live session, refused otherwise.
        return _authorized(bearer) == null
            ? _refused(bearer)
            : _json({'ok': true});
    }
  }

  ResponseBody _webSignInRequest(Map<String, dynamic> body) {
    final redirect = Uri.tryParse('${body['redirect_uri']}');
    final state = '${body['state']}';
    final challenge = '${body['code_challenge']}';
    final urlSafe = RegExp(r'^[A-Za-z0-9_-]+$');
    if (redirect == null ||
        redirect.scheme != 'http' ||
        redirect.host != '127.0.0.1' ||
        !redirect.hasPort ||
        redirect.userInfo.isNotEmpty ||
        redirect.hasQuery ||
        redirect.hasFragment ||
        state.length < 32 ||
        state.length > 256 ||
        !urlSafe.hasMatch(state) ||
        challenge.length != 43 ||
        !urlSafe.hasMatch(challenge)) {
      return _detail(422, 'A loopback callback is required');
    }
    final id = 'request-${++_counter}';
    webSignIns[id] = {
      'name': body['name'],
      'redirect_uri': body['redirect_uri'],
      'state': state,
      'code_challenge': challenge,
      'expires_at': _now() + 600,
    };
    return _json({'session_id': id});
  }

  ResponseBody _exchange(Map<String, dynamic> body) {
    final request = webSignIns[body['session_id']];
    final code = body['code'] as String?;
    final claims = _claims(code);
    final verifier = '${body['code_verifier']}';
    final challenge = base64Url
        .encode(sha256.convert(ascii.encode(verifier)).bytes)
        .replaceAll('=', '');
    if (request == null ||
        claims?['typ'] != 'session_code' ||
        claims?['sid'] != body['session_id'] ||
        (claims?['exp'] as int? ?? 0) <= _now() ||
        request['consumed'] == true ||
        (request['expires_at'] as int) <= _now() ||
        request['code'] != code ||
        request['redirect_uri'] != body['redirect_uri'] ||
        request['code_challenge'] != challenge) {
      return _detail(401, 'Invalid or expired login code.');
    }
    request['consumed'] = true;
    final session = _Session(
      id: body['session_id'] as String,
      userId: request['user_id'] as String,
      name: request['name'] as String,
    );
    session.refreshToken = _refreshToken(session);
    _sessions[session.id] = session;
    return _json(_credentials(session));
  }

  ResponseBody _refresh(RequestOptions options, Map<String, dynamic> body) {
    final presented = body['refresh_token'] as String?;
    final requestId = body['request_id'] as String?;
    refreshes.add((refreshToken: presented ?? '', requestId: requestId));
    final claims = _claims(presented);
    final session = _sessions[claims?['sid']];
    if (session == null || session.revoked) {
      return _detail(401, 'Session expired or revoked.');
    }
    final last = session.lastRotation;
    if (presented == session.refreshToken) {
      final rotated = (
        spent: presented!,
        requestId: requestId,
        answer: _credentials(session..refreshToken = _refreshToken(session)),
      );
      session.lastRotation = rotated;
      if (dropNextRefreshAnswer) {
        dropNextRefreshAnswer = false;
        throw DioException.connectionError(
          requestOptions: options,
          reason: 'answer lost',
        );
      }
      return _json(rotated.answer);
    }
    if (last != null &&
        presented == last.spent &&
        requestId != null &&
        requestId == last.requestId) {
      return _json({...last.answer, 'token': _access(session)});
    }
    // An earlier refresh token spent again: the session is revoked.
    session.revoked = true;
    return _detail(401, 'Invalid refresh token. Sign in again.');
  }

  /// How Open WebUI 0.14.2 and 0.14.3 refuse a token, word for word as the
  /// local servers answered: one that has run out or does not decode is
  /// "401 Unauthorized", one whose session ended is "Invalid token".
  ResponseBody _refused(String? bearer) {
    if (bearer == null) return _detail(401, 'Not authenticated');
    final claims = _claims(bearer);
    final exp = claims?['exp'];
    final issued = int.tryParse('${claims?['jti']}'.split('-').last);
    final undecodable =
        claims == null ||
        (exp is int && exp <= _now()) ||
        (issued != null && issued <= _expiredUpTo);
    return _detail(401, undecodable ? '401 Unauthorized' : 'Invalid token');
  }

  _Session _start(String userId, String name) {
    final session = _Session(
      id: 'session-${++_counter}',
      userId: userId,
      name: name,
    );
    session.refreshToken = _refreshToken(session);
    return _sessions[session.id] = session;
  }

  Map<String, dynamic> _credentials(_Session session) => {
    'session_id': session.id,
    'token': _access(session),
    'token_type': 'Bearer',
    'expires_at': _now() + accessLifetime.inSeconds,
    'refresh_token': session.refreshToken,
    'refresh_expires_at': _now() + const Duration(days: 90).inSeconds,
  };

  String _access(_Session session) {
    final issued = _issueTime();
    return _token({
      'id': session.userId,
      'sid': session.id,
      'typ': 'session',
      'iat': issued,
      'exp': issued + accessLifetime.inSeconds,
      'jti': 'access-${++_counter}',
    });
  }

  var _lastIssue = 0;

  /// When a token is issued: a second after the one before at least, as
  /// minutes pass between a server's real issues (`iat` counts seconds).
  int _issueTime() => _lastIssue = _now() > _lastIssue ? _now() : _lastIssue + 1;

  String _refreshToken(_Session session) => _token({
    'id': session.userId,
    'sid': session.id,
    'typ': 'refresh',
    'jti': 'refresh-${++_counter}',
  });

  /// The user a live, unexpired access token signs in as, or null.
  String? _authorized(String? bearer) {
    if (refuseTokens) return null;
    final claims = _claims(bearer);
    if (claims == null) return null;
    final exp = claims['exp'];
    if (exp is int && exp <= _now()) return null;
    final issued = int.tryParse('${claims['jti']}'.split('-').last);
    if (issued != null && issued <= _expiredUpTo) return null;
    final sid = claims['sid'];
    if (version == '0.14.1') return sid == null ? claims['id'] as String? : null;
    if (sid is! String || claims['typ'] != 'session') return null;
    final session = _sessions[sid];
    if (session == null || session.revoked) return null;
    return session.userId;
  }

  Map<String, dynamic> _user(String id) => {
    'id': id,
    'email': users.entries.firstWhere((e) => e.value.id == id).key,
    'name': id,
    'role': 'user',
  };

  static int _now() => clock.now().millisecondsSinceEpoch ~/ 1000;

  static String _segment(Object json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');

  static String _token(Map<String, Object> claims) =>
      '${_segment({'alg': 'HS256', 'typ': 'JWT'})}.${_segment(claims)}.sig';

  static Map<String, dynamic>? _claims(String? token) {
    final parts = token?.split('.');
    if (parts == null || parts.length != 3) return null;
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>> _body(Stream<Uint8List>? stream) async {
    if (stream == null) return const {};
    final bytes = await stream.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    if (bytes.isEmpty) return const {};
    final decoded = jsonDecode(utf8.decode(bytes));
    return decoded is Map<String, dynamic> ? decoded : const {};
  }

  static ResponseBody _json(Object body, [int status = 200]) =>
      ResponseBody.fromString(
        jsonEncode(body),
        status,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  static ResponseBody _detail(int status, String detail) =>
      _json({'detail': detail}, status);

  @override
  void close({bool force = false}) {}
}

final class _Session {
  _Session({required this.id, required this.userId, required this.name});

  final String id;
  final String userId;
  final String name;
  late String refreshToken;
  var revoked = false;
  ({String spent, String? requestId, Map<String, dynamic> answer})?
  lastRotation;
}
