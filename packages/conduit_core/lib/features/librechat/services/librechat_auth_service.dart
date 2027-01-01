import 'package:conduit_core/network/network_address.dart';
import 'package:dio/dio.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/network/password_before_https.dart';

/// Where a password sign-in landed.
@immutable
sealed class LibreChatSignInResult {
  const LibreChatSignInResult();
}

final class LibreChatSignedIn extends LibreChatSignInResult {
  const LibreChatSignedIn(this.session);

  final LibreChatSession session;
}

/// The account uses two-step verification: [tempToken] (valid five minutes)
/// goes back with a code from the authenticator app or a backup code.
final class LibreChatTwoFactorRequired extends LibreChatSignInResult {
  const LibreChatTwoFactorRequired(this.tempToken);

  final String tempToken;
}

enum LibreChatTwoFactorFailure { invalidCode, expired, rejected }

/// One password step can be retried with either code until the server
/// accepts one. An answer from an abandoned form cannot consume a new flow.
final class LibreChatTwoFactorFlow {
  LibreChatTwoFactorFlow(String tempToken, this.started)
    : _tempToken = tempToken;

  static const window = Duration(minutes: 5);
  final DateTime started;
  String? _tempToken;

  bool get active => _tempToken != null;
  void cancel() => _tempToken = null;

  bool canVerify(DateTime now, {required bool current}) {
    if (!current || now.difference(started) > window) cancel();
    return active;
  }

  /// The server accepts only one of the two fields. An authenticator code
  /// may be grouped with spaces, while a backup code is opaque.
  static ({String field, String value})? input(
    String text, {
    required bool backup,
  }) {
    final value = backup ? text.trim() : text.replaceAll(RegExp(r'\s'), '');
    if (value.isEmpty) return null;
    return (field: backup ? 'backupCode' : 'token', value: value);
  }

  Future<LibreChatSession> verify(
    LibreChatAuthService auth,
    String text, {
    required bool backup,
  }) async {
    final token = _tempToken;
    if (token == null) throw StateError('The two-step sign-in ended.');
    return auth.verifyTwoFactor(
      tempToken: token,
      code: backup ? null : text,
      backupCode: backup ? text : null,
    );
  }

  bool consume() {
    if (!active) return false;
    cancel();
    return true;
  }

  LibreChatTwoFactorFailure refused(LibreChatApiException error) {
    if (!active) return LibreChatTwoFactorFailure.expired;
    if (error.statusCode != 401) return LibreChatTwoFactorFailure.rejected;
    if (error.message == 'Invalid or expired temporary token') {
      cancel();
      return LibreChatTwoFactorFailure.expired;
    }
    return LibreChatTwoFactorFailure.invalidCode;
  }
}

/// Signs in to, renews and signs out of one LibreChat server.
///
/// It talks to the auth routes directly, outside any session handle, so it
/// carries cookies itself: the ones a response sets become the session's,
/// and renewal sends the session's own.
final class LibreChatAuthService {
  LibreChatAuthService(
    this.server, {
    HttpClientAdapter? adapter,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       _client = LibreChatHttpClient(
         server: server,
         adapter: adapter,
         clock: clock,
       );

  final LibreChatServer server;
  final LibreChatHttpClient _client;
  final DateTime Function() _clock;

  static const _loginPath = '/api/auth/login';
  static const _refreshPath = '/api/auth/refresh';
  static const _logoutPath = '/api/auth/logout';

  Dio get _dio => _client.dio;

  void close() => _client.close();

  /// Throws where [path] at an http address leads to https, so that what signs
  /// in would only go out on the way there ([passwordNeedsHttps]). LibreChat
  /// answers a GET of its auth routes with a plain 404, before any session.
  Future<void> _refuseBeforeHttps(String path) async {
    final asking = askingWithNothing(
      server.baseUrl,
      _dio.httpClientAdapter,
      headers: {'User-Agent': _client.userAgent},
    );
    final refusal = await passwordNeedsHttps(
      asking,
      path,
      hasHeaders: server.customHeaders.isNotEmpty,
      isServer: (config) =>
          config.statusCode == 200 &&
          LibreChatServerInfo.fromJson(config.data) != null,
    );
    if (refusal != null) throw refusal;
  }

  /// The https address this http server sends a sign-in on to, asked now with
  /// nothing of the user's; null where it doesn't, or can't be asked.
  Future<String?> httpsOfSignIn() async {
    try {
      await _refuseBeforeHttps(_loginPath);
      return null;
    } on PasswordNeedsHttps catch (refusal) {
      return LibreChatServer.normalizeBaseUrl(refusal.address);
    } on DioException {
      return null;
    }
  }

  /// Signs in with an email (or, on an LDAP server set up that way, a
  /// username) and password. The server picks local or LDAP itself.
  Future<LibreChatSignInResult> signIn({
    required String email,
    required String password,
  }) async {
    final response = await _post(
      _loginPath,
      data: {'email': email.trim(), 'password': password},
      fallback: 'Sign-in failed.',
    );
    final data = response.data;
    if (data is Map && data['twoFAPending'] == true) {
      final tempToken = data['tempToken'];
      if (tempToken is String && tempToken.isNotEmpty) {
        return LibreChatTwoFactorRequired(tempToken);
      }
    }
    return LibreChatSignedIn(_sessionFrom(response, const LibreChatCookies()));
  }

  /// Finishes a two-step sign-in with an authenticator [code] or a
  /// [backupCode].
  Future<LibreChatSession> verifyTwoFactor({
    required String tempToken,
    String? code,
    String? backupCode,
  }) async {
    final input =
        LibreChatTwoFactorFlow.input(code ?? '', backup: false) ??
        LibreChatTwoFactorFlow.input(backupCode ?? '', backup: true);
    if (input == null) {
      throw ArgumentError('A code or a backup code is required.');
    }
    final response = await _post(
      '/api/auth/2fa/verify-temp',
      data: {'tempToken': tempToken, input.field: input.value},
      fallback: 'The code was not accepted.',
    );
    return _sessionFrom(response, const LibreChatCookies());
  }

  /// A session from cookies a web sign-in left behind (single sign-on): the
  /// server renews them into an access token.
  Future<LibreChatSession> sessionFromCookies(LibreChatCookies cookies) =>
      _renewWith(cookies, previousUser: null);

  /// Renews [current] with its refresh cookie: a [LibreChatSessionRenewer].
  ///
  /// Throws [LibreChatSessionExpiredException] when the server says the
  /// session is over, and a plain [LibreChatApiException] when it could not
  /// say (offline, overloaded, rate-limited).
  Future<LibreChatSession> renew(LibreChatSession current) =>
      _renewWith(current.cookies, previousUser: current.user);

  Future<LibreChatSession> _renewWith(
    LibreChatCookies cookies, {
    required LibreChatUser? previousUser,
  }) async {
    if (!cookies.hasRefreshToken) {
      throw const LibreChatSessionExpiredException();
    }
    final Response<dynamic> response;
    try {
      await _refuseBeforeHttps(_refreshPath);
      response = await _dio.post<dynamic>(
        _refreshPath,
        options: Options(
          extra: {
            LibreChatRequestExtra.authenticate: false,
            LibreChatRequestExtra.cookies: cookies,
          },
        ),
      );
    } on PasswordNotSent catch (error) {
      if (error is PasswordNeedsHttps && previousUser == null) {
        throw LibreChatSignInNeedsHttps(error.address);
      }
      // Nothing was asked of the session: it is kept.
      throw libreChatErrorOf(
        error,
        fallback: error.response == null
            ? null
            : 'Could not renew the session.',
      );
    } on DioException catch (error) {
      final basePath = Uri.parse(server.baseUrl).path;
      if (_sessionIsOver(error.response, basePath: basePath)) {
        throw const LibreChatSessionExpiredException();
      }
      final refusal = libreChatErrorOf(
        error,
        // No answer: what waited for the renewal says so as its own.
        fallback: error.response == null
            ? null
            : 'Could not renew the session.',
      );
      if ((refusal.statusCode == 401 || refusal.statusCode == 403) &&
          refusal is! LibreChatBannedException) {
        // Not LibreChat's word: a proxy answered, and the server wasn't
        // reached. Without a status, as for any server that can't be.
        throw LibreChatApiException(
          message: refusal.message,
          sent: refusal.sent,
          reason: AnswerErrorCode.unreachable,
        );
      }
      throw refusal;
    }
    final data = response.data;
    final token = data is Map ? data['token'] : null;
    if (token is! String || token.isEmpty) {
      // LibreChat says no refresh cookie arrived with a 200 in plain text.
      // Any other body (a proxy's or captive portal's page, say) never
      // reached the server, so the session is kept for another try.
      if (data is String && data.trim() == _noRefreshCookieReply) {
        throw const LibreChatSessionExpiredException();
      }
      throw const LibreChatApiException(
        message: 'The LibreChat server sent an unexpected renewal response.',
        reason: AnswerErrorCode.unreachable,
      );
    }
    final user =
        LibreChatUser.fromJson(data is Map ? data['user'] : null) ??
        previousUser;
    if (user == null) {
      throw const LibreChatApiException(
        message: 'The LibreChat server did not say who is signed in.',
      );
    }
    if (previousUser != null && user.id != previousUser.id) {
      throw const LibreChatSessionExpiredException(
        message: 'The LibreChat session now belongs to another user.',
      );
    }
    return LibreChatSession(
      accessToken: token,
      user: user,
      cookies: cookies.apply(_setCookies(response), now: _clock()),
    );
  }

  /// Ends [session] on the server, which forgets its refresh token. Best
  /// effort: a session that cannot be reached ends here all the same.
  Future<void> signOut(LibreChatSession session) async {
    try {
      await _refuseBeforeHttps(_logoutPath);
      await _dio.post<dynamic>(
        _logoutPath,
        options: Options(
          headers: {'Authorization': 'Bearer ${session.accessToken}'},
          extra: {
            LibreChatRequestExtra.authenticate: false,
            LibreChatRequestExtra.cookies: session.cookies,
          },
          receiveTimeout: const Duration(seconds: 10),
        ),
      );
    } on DioException {
      // The token may already have lapsed; the refresh cookie is dropped
      // locally either way.
    }
  }

  Future<Response<dynamic>> _post(
    String path, {
    required Object data,
    required String fallback,
  }) async {
    try {
      await _refuseBeforeHttps(path);
      return await _dio.post<dynamic>(
        path,
        data: data,
        options: Options(
          extra: const {LibreChatRequestExtra.authenticate: false},
        ),
      );
    } on PasswordNeedsHttps catch (refusal) {
      throw LibreChatSignInNeedsHttps(refusal.address);
    } on DioException catch (error) {
      throw libreChatErrorOf(error, fallback: fallback);
    }
  }

  LibreChatSession _sessionFrom(
    Response<dynamic> response,
    LibreChatCookies base,
  ) {
    final data = response.data;
    final token = data is Map ? data['token'] : null;
    final user = LibreChatUser.fromJson(data is Map ? data['user'] : null);
    if (token is! String || token.isEmpty || user == null) {
      throw const LibreChatApiException(
        message: 'The LibreChat server sent an unexpected sign-in response.',
      );
    }
    return LibreChatSession(
      accessToken: token,
      user: user,
      cookies: base.apply(_setCookies(response), now: _clock()),
    );
  }

  /// What LibreChat's refresh route sends, with a 200, when the request
  /// carried no refresh cookie.
  static const String _noRefreshCookieReply = 'Refresh token not provided';

  /// What LibreChat's refresh route sends for a session it ended: this text,
  /// plain or as a JSON `message`, or for OpenID a 401 with this code.
  static const String _expiredSessionReply =
      'Refresh token expired or not found for this user';
  static const String _openIdSessionGoneCode = 'OPENID_SESSION_MISSING';

  /// The cookie it drops with a 401 that says just "Unauthorized" (after
  /// 0.8.9), as a proxy's can.
  static const String _droppedSessionHint = 'session_hint=;';

  /// What else it sends with a 403 for one.
  static const Set<String> _endedSessionRefusals = {
    'Invalid refresh token',
    'Invalid OpenID refresh token',
    'No session found',
  };

  /// Whether a refused renewal means the session is over.
  ///
  /// LibreChat ends a session with a 401 or 403 in its own words, or a
  /// redirect to its own `/login` (which a proxy may have moved under
  /// [basePath]). Any other refusal or redirect (a proxy, a ban, an SSO gateway's
  /// own sign-in page or a captive portal in front of the server) says
  /// nothing about the session, which is kept for another try.
  static bool _sessionIsOver(
    Response<dynamic>? response, {
    required String basePath,
  }) {
    final status = response?.statusCode;
    if (response == null || status == null) return false;
    final refusal = LibreChatApiException.fromResponse(response);
    if (status == 401) {
      return refusal.message == _expiredSessionReply ||
          refusal.code == _openIdSessionGoneCode ||
          _setCookies(response).any((it) => it.startsWith(_droppedSessionHint));
    }
    if (status == 403) {
      if (refusal.message == _expiredSessionReply) return true;
      final body = response.data;
      return body is String && _endedSessionRefusals.contains(body.trim());
    }
    if (status >= 300 && status < 400) {
      final location = Uri.tryParse(response.headers.value('location') ?? '');
      if (location == null || location.toString().isEmpty) return false;
      final request = response.requestOptions.uri;
      final target = request.resolveUri(location);
      return sameNetworkHost(target.host, request.host) &&
          (target.path == '/login' || target.path == '$basePath/login');
    }
    return false;
  }

  static List<String> _setCookies(Response<dynamic> response) =>
      response.headers['set-cookie'] ?? const <String>[];
}
