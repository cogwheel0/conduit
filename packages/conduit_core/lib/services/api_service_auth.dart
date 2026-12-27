part of 'api_service.dart';

/// A password, or what renews a session, that was not sent: what is asked before
/// one goes to an http address refused it, or got no answer.
class PasswordNotSent extends DioException {
  PasswordNotSent(DioException why)
    : super(
        requestOptions: why.requestOptions,
        response: why.response,
        type: why.type,
        error: why.error,
        stackTrace: why.stackTrace,
        message: why.message,
      );

  PasswordNotSent._redirected(Response<dynamic> response)
    : super(
        requestOptions: response.requestOptions,
        response: response,
        type: DioExceptionType.badResponse,
      );
}

/// The http address a password was for sends the app on to [address], its https
/// one. Such a redirect is never followed with a password, so it would only have
/// gone out in the clear.
final class PasswordNeedsHttps extends PasswordNotSent {
  PasswordNeedsHttps(this.address, super.response) : super._redirected();

  final String address;
}

const _passwordQuestionTimeout = Duration(seconds: 20);

/// Redirects on the address's own origin that are looked behind.
const _passwordQuestionHops = 5;

/// A client for [api]'s address that sends no session and no header of its own.
Dio _askingWithNothing(_ApiServiceBase api) => Dio(
  BaseOptions(
    baseUrl: api.serverConfig.url,
    followRedirects: false,
    validateStatus: (_) => true,
    headers: ConduitUserAgent.mergeHeaders(),
  ),
)..httpClientAdapter = api._dio.httpClientAdapter;

/// The refusal of a password for [path], or null where it can be sent: the one
/// answer for a sign-in page and for what sends a password or renews a session.
/// Asked anew each time, at [path] itself and wherever that leads on its own origin, with
/// nothing of the user's; only the head of each answer is read. Without an
/// answer within [_passwordQuestionTimeout], or at the end of the redirects,
/// nothing is sent either ([PasswordNotSent]).
///
/// At any port but the default ones only the same address at https counts: what
/// else answers at the host may be another app.
///
/// Without the headers a server has of its own ([hasHeaders]) a proxy may lead
/// to its page, which they would pass. Such a redirect elsewhere counts only
/// once Open WebUI answered at https without them.
Future<PasswordNeedsHttps?> _passwordNeedsHttps(
  _ApiServiceBase api,
  String path, {
  required bool hasHeaders,
}) async {
  final url = api.serverConfig.url;
  final server = Uri.parse(url);
  if (!server.isScheme('http')) return null;
  final asking = _askingWithNothing(api);
  final overdue = CancelToken();
  final deadline = Timer(_passwordQuestionTimeout, overdue.cancel);
  try {
    var response = await asking.get<dynamic>(
      path,
      options: Options(responseType: ResponseType.stream),
      cancelToken: overdue,
    );
    final asked = response.requestOptions.uri;
    for (var hop = 0; ; hop++) {
      unawaited(_cancelPublicHealthResponse(response));
      HttpsOnlyOrigins.note(response);
      if (leadsToHttpsOfItsHost(response) || sameAddressAtHttps(response)) {
        break;
      }
      final next = nextSameOriginRedirectRequest(
        options: response.requestOptions,
        response: response,
      );
      if (next == null) {
        if (hop < _passwordQuestionHops ||
            !publicHealthRedirectStatusCodes.contains(response.statusCode)) {
          return null;
        }
        throw PasswordNotSent._redirected(response);
      }
      response = await asking.fetch<dynamic>(next);
    }
    final to = Uri.parse(response.headers.value('location')!);
    final address = Uri(
      scheme: 'https',
      host: server.host,
      port: to.port,
      path: server.path.replaceFirst(RegExp(r'/+$'), ''),
    ).toString();
    final samePlace =
        response.statusCode != HttpStatus.seeOther &&
        to.path == asked.path &&
        to.query == asked.query;
    if (hasHeaders && !samePlace) {
      // A client certificate would be shown there.
      if (!leadsToHttpsOfItsHost(response)) return null;
      final config = await asking.get<dynamic>(
        '$address/api/config',
        cancelToken: overdue,
      );
      if (!_isOpenWebUiConfig(config)) return null;
    }
    return PasswordNeedsHttps(address, response);
  } on PasswordNotSent {
    rethrow;
  } on DioException catch (error) {
    if (overdue.isCancelled) {
      throw PasswordNotSent(
        DioException.connectionTimeout(
          timeout: _passwordQuestionTimeout,
          requestOptions: error.requestOptions,
        ),
      );
    }
    // What is at https can't be asked: a page of the proxy's, as far as known.
    if (error.requestOptions.uri.isScheme('https')) return null;
    throw PasswordNotSent(error);
  } finally {
    deadline.cancel();
  }
}

Future<void> _refusePasswordBeforeHttps(
  _ApiServiceBase api,
  String path,
) async {
  final refusal = await _passwordNeedsHttps(
    api,
    path,
    hasHeaders: api.serverConfig.customHeaders.isNotEmpty,
  );
  if (refusal != null) throw refusal;
}

mixin _AuthApi on _ApiServiceBase {
  /// The https address the last sign-in through here had to go to, with [ldap]
  /// or without, when it was refused for that: found with all this client has,
  /// its certificate too.
  String? httpsOfPassword({required bool ldap}) =>
      _httpsOfPassword[ldap ? _ldapPath : _signInPath];
  final _httpsOfPassword = <String, String>{};

  Future<void> _refuseSignInBeforeHttps(String path) async {
    _httpsOfPassword.remove(path);
    try {
      await _refusePasswordBeforeHttps(this, path);
    } on PasswordNeedsHttps catch (refusal) {
      _httpsOfPassword[path] = refusal.address;
      rethrow;
    }
  }

  /// Whether this http address only leads to the server's https one, at any
  /// port, where nothing that is sent follows, a session's renewal neither.
  /// Asked anew each time, where the app's own requests go: a server can send
  /// `/health` elsewhere than those. Nothing of the user's goes along, nor does
  /// the question go to https, where a client certificate would be shown. False
  /// when it can't be told, or not within five seconds, which end the question.
  Future<bool> leadsToHttps() async {
    if (Uri.tryParse(serverConfig.url)?.isScheme('http') != true) return false;
    final asking = _askingWithNothing(this);
    final overdue = CancelToken();
    final deadline = Timer(const Duration(seconds: 5), overdue.cancel);
    try {
      var response = await asking.get<dynamic>(
        '/api/v1/auths/',
        options: Options(responseType: ResponseType.stream),
        cancelToken: overdue,
      );
      while (true) {
        unawaited(_cancelPublicHealthResponse(response));
        HttpsOnlyOrigins.note(response);
        if (redirectsToHttps(response)) return true;
        final next = nextSameOriginRedirectRequest(
          options: response.requestOptions,
          response: response,
        );
        if (next == null || !next.uri.isScheme('http')) return false;
        response = await asking.fetch<dynamic>(next);
      }
    } on DioException {
      return false;
    } finally {
      deadline.cancel();
    }
  }

  void updateAuthToken(String? token) {
    _authInterceptor.updateAuthToken(token);
  }

  /// Prevents a persisted reverse-proxy cookie from being attached to future
  /// requests. Used as a process-local logout fail-safe when durable config
  /// scrubbing cannot be confirmed.
  void setCookieCustomHeaderSuppressed(bool suppressed) {
    _authInterceptor.setCookieCustomHeaderSuppressed(suppressed);
  }

  /// Ensure interceptor callbacks stay in sync if they are set after construction
  void setAuthCallbacks({
    void Function(AuthFailureKind kind)? onAuthTokenInvalid,
    Future<void> Function()? onTokenInvalidated,
    Future<String?> Function(String staleToken)? renewSession,
    void Function()? onTokenRefused,
  }) {
    if (onTokenRefused != null) {
      _authInterceptor.onTokenRefused = onTokenRefused;
    }
    if (renewSession != null) _authInterceptor.renewSession = renewSession;
    if (onAuthTokenInvalid != null) {
      this.onAuthTokenInvalid = onAuthTokenInvalid;
      _authInterceptor.onAuthTokenInvalid = onAuthTokenInvalid;
    }
    if (onTokenInvalidated != null) {
      this.onTokenInvalidated = onTokenInvalidated;
      _authInterceptor.onTokenInvalidated = onTokenInvalidated;
    }
  }

  static const _redirectDetected =
      'Server redirect detected. Please check your server URL configuration.';

  static bool _isRedirect(Response<dynamic>? response) =>
      leadsToHttpsOfItsHost(response) ||
      sameAddressAtHttps(response) ||
      (response?.statusCode == 307 || response?.statusCode == 308) &&
          response?.headers.value('location') != null;

  static const _signInPath = '/api/v1/auths/signin';
  static const _ldapPath = '/api/v1/auths/ldap';

  /// The https address a sign-in with a password has to go to, where one at
  /// this server's http address is refused; else null. [hasHeaders] says that
  /// the server has headers this client was not given.
  Future<String?> httpsForSignIn({
    required bool ldap,
    required bool hasHeaders,
  }) async => (await _passwordNeedsHttps(
    this,
    ldap ? _ldapPath : _signInPath,
    hasHeaders: hasHeaders,
  ))?.address;

  // Authentication
  Future<Map<String, dynamic>> login(String username, String password) async {
    try {
      await _refuseSignInBeforeHttps(_signInPath);
      final response = await _dio.post(
        _signInPath,
        data: {'email': username, 'password': password},
      );

      return response.data;
    } catch (e) {
      if (e is DioException) {
        // Handle specific redirect cases
        if (_isRedirect(e.response)) throw Exception(_redirectDetected);
      }
      rethrow;
    }
  }

  Future<void> logout({ApiAuthSnapshot? authSnapshot}) async {
    await _dio.post(
      '/api/v1/auths/signout',
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
  }

  /// Open WebUI 0.14.2's renewable session for this app
  /// (`POST /api/v1/auths/sessions`), made with [signInToken], the token a
  /// sign-in just returned: the server asks for a sign-in at most minutes
  /// old. [name] is what the server lists the session as.
  Future<Map<String, dynamic>> createAuthSession({
    required String name,
    required String signInToken,
  }) async {
    final response = await _dio.post(
      '/api/v1/auths/sessions',
      data: {'name': name},
      options: Options(
        extra: {
          'suppressAuthFailureNotification': true,
          ApiAuthInterceptor.candidateAuthTokenExtraKey: signInToken,
        },
      ),
    );
    return Map<String, dynamic>.from(response.data as Map);
  }

  static const _renewalPath = '/api/v1/auths/sessions/refresh';

  /// Asked before [refreshAuthSession]: throws where a password would not be
  /// sent to this address either ([PasswordNotSent]). Apart from it, as nothing
  /// may be awaited between the last look at whose session it is and the send.
  Future<void> refuseRenewalBeforeHttps() =>
      _refusePasswordBeforeHttps(this, _renewalPath);

  /// Rotates a session's [refreshToken] (`POST /api/v1/auths/sessions/refresh`),
  /// after [refuseRenewalBeforeHttps].
  /// Sent again with the same [requestId] after an answer that never came,
  /// it gets that rotation back instead of reading as a replay, which would
  /// end the session.
  Future<Map<String, dynamic>> refreshAuthSession({
    required String refreshToken,
    required String requestId,
  }) async {
    final response = await _dio.post(
      _renewalPath,
      data: {'refresh_token': refreshToken, 'request_id': requestId},
      options: Options(extra: const {'suppressAuthFailureNotification': true}),
    );
    return _jsonObject(response);
  }

  /// The object [response] carries. A page in place of it is a proxy's
  /// answer, thrown as a refusal is.
  Map<String, dynamic> _jsonObject(Response<dynamic> response) {
    if (response.data case final Map<dynamic, dynamic> object) {
      return Map<String, dynamic>.from(object);
    }
    throw DioException.badResponse(
      statusCode: response.statusCode ?? 0,
      requestOptions: response.requestOptions,
      response: response,
    );
  }

  /// Asks Open WebUI 0.14.2 for a web sign-in request
  /// (`POST /api/v1/auths/sessions/requests`): its id, which the server's
  /// approval page and the exchange name. [redirectUri] is the loopback
  /// callback; [state] and [codeChallenge] bind the code to this app.
  Future<String> requestWebSignIn({
    required String name,
    required String redirectUri,
    required String state,
    required String codeChallenge,
  }) async {
    final response = await _dio.post(
      '/api/v1/auths/sessions/requests',
      data: {
        'name': name,
        'redirect_uri': redirectUri,
        'state': state,
        'code_challenge': codeChallenge,
      },
      options: Options(extra: const {'suppressAuthFailureNotification': true}),
    );
    final data = response.data;
    if (answeredWithWebPage(response.headers)) {
      throw DioException.badResponse(
        statusCode: response.statusCode ?? 0,
        requestOptions: response.requestOptions,
        response: response,
      );
    }
    final id = data is Map ? data['session_id'] : null;
    if (id is! String || id.isEmpty) {
      throw StateError('Open WebUI answered a sign-in request without an id');
    }
    return id;
  }

  /// Trades a web sign-in's [code] for the session it approved
  /// (`POST /api/v1/auths/sessions/exchange`), with the PKCE [codeVerifier]
  /// only this app holds.
  Future<Map<String, dynamic>> exchangeWebSignIn({
    required String sessionId,
    required String code,
    required String codeVerifier,
    required String redirectUri,
  }) async {
    final response = await _dio.post(
      '/api/v1/auths/sessions/exchange',
      data: {
        'session_id': sessionId,
        'code': code,
        'code_verifier': codeVerifier,
        'redirect_uri': redirectUri,
      },
      options: Options(extra: const {'suppressAuthFailureNotification': true}),
    );
    return Map<String, dynamic>.from(response.data as Map);
  }

  /// Ends the session [sessionId] on the server
  /// (`DELETE /api/v1/auths/sessions/{id}`), asked with [bearer].
  Future<void> revokeAuthSession(
    String sessionId, {
    required String bearer,
  }) async {
    await _dio.delete(
      '/api/v1/auths/sessions/${Uri.encodeComponent(sessionId)}',
      options: Options(
        extra: {
          'suppressAuthFailureNotification': true,
          ApiAuthInterceptor.candidateAuthTokenExtraKey: bearer,
        },
      ),
    );
  }

  /// LDAP authentication - uses username instead of email.
  ///
  /// Returns the same response format as regular login:
  /// `{"token": "...", "token_type": "Bearer", "id": "...", ...}`
  ///
  /// Throws an exception if LDAP is not enabled on the server (400 response).
  Future<Map<String, dynamic>> ldapLogin(
    String username,
    String password,
  ) async {
    try {
      await _refuseSignInBeforeHttps(_ldapPath);
      final response = await _dio.post(
        _ldapPath,
        data: {'user': username, 'password': password},
      );

      return response.data;
    } catch (e) {
      if (e is DioException) {
        // Handle LDAP not enabled
        if (e.response?.statusCode == 400) {
          final data = e.response?.data;
          if (data is Map &&
              data['detail'] == 'LDAP authentication is not enabled') {
            throw Exception('LDAP authentication is not enabled');
          }
          throw Exception('LDAP authentication failed');
        }
        // Handle specific redirect cases
        if (_isRedirect(e.response)) throw Exception(_redirectDetected);
      }
      rethrow;
    }
  }

  // Browser sign-in. Both routes are public: they run before any session
  // exists, and no answer from either says anything about the session in
  // use, so none is reported as ending it.

  /// Where [provider] signs in, as Open WebUI's login route redirects a
  /// browser there for a sign-in of its own.
  ///
  /// The redirect is the answer: it is not followed, even on the same host,
  /// nor taken for a proxy turning the request away. Telling a proxy apart is
  /// left to this method: a page, a 401 or 403, or a redirect that is not to
  /// an authorization endpoint for Open WebUI's callback throws
  /// [OAuthLoginProbeException] with
  /// [OAuthLoginProbeFailure.proxySignInRequired], and a 404 one with
  /// [OAuthLoginProbeFailure.notFound]. Anything else propagates as the
  /// [DioException] it is.
  Future<OAuthLoginProbe> probeOAuthLogin(String provider) async {
    _checkOAuthProvider(provider);
    final Response<dynamic> response;
    try {
      response = await _dio.get<dynamic>(
        '/oauth/$provider/login',
        options: Options(
          followRedirects: false,
          validateStatus: (status) => status != null && status < 400,
          responseType: ResponseType.plain,
          extra: const {
            _redirectIsAnswerKey: true,
            'suppressAuthFailureNotification': true,
          },
        ),
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      if (status == 404) {
        throw const OAuthLoginProbeException(
          OAuthLoginProbeFailure.notFound,
          statusCode: 404,
        );
      }
      if (status == 401 || status == 403) {
        throw OAuthLoginProbeException(
          OAuthLoginProbeFailure.proxySignInRequired,
          statusCode: status,
        );
      }
      rethrow;
    }
    final probe = _oauthLoginProbe(response, provider);
    if (probe == null) {
      DebugLogger.warning(
        'oauth-login-not-a-provider-redirect',
        scope: 'auth/browser-sign-in',
        data: {'status': response.statusCode},
      );
      throw OAuthLoginProbeException(
        OAuthLoginProbeFailure.proxySignInRequired,
        statusCode: response.statusCode,
      );
    }
    return probe;
  }

  /// The provider [response] redirects to, when it is Open WebUI sending a
  /// browser to [provider] for its callback: an absolute http(s) location
  /// with a client id and a `redirect_uri` at one of Open WebUI's callbacks
  /// for [provider]. The callback's host is not checked: `WEBUI_URL` can name
  /// another address than the one in use.
  OAuthLoginProbe? _oauthLoginProbe(
    Response<dynamic> response,
    String provider,
  ) {
    final status = response.statusCode ?? 0;
    final locations = response.headers['location'];
    if (status < 300 || status >= 400 || locations?.length != 1) return null;
    try {
      final location = response.requestOptions.uri.resolve(
        locations!.single.trim(),
      );
      if ((location.scheme != 'https' && location.scheme != 'http') ||
          location.host.isEmpty) {
        return null;
      }
      final query = location.queryParameters;
      final clientId = query['client_id'];
      final redirectUri = Uri.parse(query['redirect_uri'] ?? '');
      if (clientId == null ||
          clientId.isEmpty ||
          (redirectUri.scheme != 'https' && redirectUri.scheme != 'http') ||
          // One of Open WebUI's two callbacks, after any base path WEBUI_URL
          // carries: /oauth/{provider}/login/callback, or the legacy
          // /oauth/{provider}/callback.
          !RegExp('/oauth/${RegExp.escape(provider)}/(login/)?callback\$')
              .hasMatch(redirectUri.path)) {
        return null;
      }
      final audience = query['audience'];
      return OAuthLoginProbe(
        authorizationEndpoint: Uri(
          scheme: location.scheme,
          host: location.host,
          port: location.hasPort ? location.port : null,
          path: location.path,
        ),
        redirectUri: redirectUri,
        audience: audience == null || audience.isEmpty ? null : audience,
      );
    } on FormatException {
      return null;
    } on ArgumentError {
      // A malformed escape in the query.
      return null;
    }
  }

  /// Trades [accessToken], issued by [provider]'s identity provider to
  /// Conduit's own client, for an Open WebUI sign-in at
  /// `/api/v1/auths/oauth/{provider}/token/exchange` (Open WebUI 0.8 and
  /// later, with `ENABLE_OAUTH_TOKEN_EXCHANGE` on).
  ///
  /// Returns the answer as it came, as [login] does: a session, a second
  /// step (`next_step` with a `challenge_token`), or `{"next_step":
  /// "pending"}` for an account waiting for approval; the caller tells them
  /// apart. A refusal propagates as the [DioException] it is, with the status
  /// and `detail` it came with. An answer that is not an object throws a
  /// [FormatException].
  Future<Map<String, dynamic>> exchangeOAuthToken(
    String provider,
    String accessToken,
  ) async {
    _checkOAuthProvider(provider);
    final response = await _dio.post<dynamic>(
      '/api/v1/auths/oauth/$provider/token/exchange',
      data: {'token': accessToken},
      options: Options(extra: const {'suppressAuthFailureNotification': true}),
    );
    final data = response.data;
    if (data is Map) return Map<String, dynamic>.from(data);
    throw const FormatException('The token exchange answered with no sign-in');
  }

  void _checkOAuthProvider(String provider) {
    if (!browserSignInProviderPattern.hasMatch(provider)) {
      throw ArgumentError.value(provider, 'provider', 'Not a provider name');
    }
  }

  // Two-step verification (Open WebUI 0.12 `/api/v1/auths/mfa`). Each call
  // carries only the challenge token a sign-in answered with; none of them is
  // a session, so a refusal never reports the session as ended.

  /// Starts adding an authenticator for an `enroll` step: the secret to add.
  Future<OpenWebUiTwoStepSetup> startTwoStepEnrollment(
    String challengeToken,
  ) async {
    final data = await _postTwoStep('enroll/start', {
      'challenge_token': challengeToken,
    });
    final key = data['manual_key'];
    final qr = data['qr_code'];
    if (key is! String || key.isEmpty) {
      throw const OpenWebUiTwoStepException(OpenWebUiTwoStepFailure.failed);
    }
    return OpenWebUiTwoStepSetup(
      manualKey: key,
      qrCode: qr is String ? qr : '',
    );
  }

  /// Confirms the new authenticator with a [code] from it. The session comes
  /// with the account's recovery codes, shown only this once.
  Future<OpenWebUiTwoStepSession> confirmTwoStepEnrollment(
    String challengeToken,
    String code,
  ) async {
    final data = await _postTwoStep('enroll/confirm', {
      'challenge_token': challengeToken,
      'code': code,
    });
    return _twoStepSession(data);
  }

  /// Answers a `verify` step with an authenticator [code], or with one of the
  /// account's recovery codes when [recovery] is set.
  Future<OpenWebUiTwoStepSession> verifyTwoStepCode(
    String challengeToken,
    String code, {
    bool recovery = false,
  }) async {
    final data = await _postTwoStep('verify', {
      'challenge_token': challengeToken,
      'code': code,
      'recovery': recovery,
    });
    return _twoStepSession(data);
  }

  /// Redeems an administrator's recovery token for a `recover` step. The
  /// server answers with an `enroll` step for a new authenticator.
  Future<OpenWebUiTwoStepChallenge> redeemTwoStepResetToken(
    String challengeToken,
    String resetToken,
  ) async {
    final data = await _postTwoStep('recover', {
      'challenge_token': challengeToken,
      'reset_token': resetToken,
    });
    final challenge = OpenWebUiTwoStepChallenge.fromJson(data);
    if (challenge == null) {
      throw const OpenWebUiTwoStepException(OpenWebUiTwoStepFailure.failed);
    }
    return challenge;
  }

  OpenWebUiTwoStepSession _twoStepSession(Map<String, dynamic> data) {
    final token = data['token'];
    if (token is! String || token.isEmpty) {
      throw const OpenWebUiTwoStepException(OpenWebUiTwoStepFailure.failed);
    }
    final codes = data['recovery_codes'];
    return OpenWebUiTwoStepSession(
      token: token,
      recoveryCodes: codes is List
          ? [for (final code in codes) code.toString()]
          : const <String>[],
    );
  }

  Future<Map<String, dynamic>> _postTwoStep(
    String path,
    Map<String, dynamic> body,
  ) async {
    try {
      final response = await _dio.post(
        '/api/v1/auths/mfa/$path',
        data: body,
        options: Options(extra: {'suppressAuthFailureNotification': true}),
      );
      final data = response.data;
      if (data is Map) return Map<String, dynamic>.from(data);
    } on DioException catch (e) {
      final data = e.response?.data;
      final failure = classifyOpenWebUiTwoStepError(
        e.response?.statusCode,
        data is Map ? data['detail'] : null,
      );
      DebugLogger.warning(
        'two-step-refused',
        scope: 'auth/mfa',
        data: {
          'step': path,
          'status': e.response?.statusCode,
          'failure': failure.name,
        },
      );
      throw OpenWebUiTwoStepException(failure);
    }
    throw const OpenWebUiTwoStepException(OpenWebUiTwoStepFailure.failed);
  }

  // The account's API key (`/api/v1/auths/api_key`). The key is never
  // logged: only the request and its status.

  /// The account's two-step verification. Refused as the key read is: a
  /// 401 is the session ([OpenWebUiAccountSecurityFailure.sessionExpired]);
  /// a 403 is a session that cannot manage it (Open WebUI's "A human session
  /// is required." for one signed in with an API key: `refused`); anything
  /// else, an unreadable answer included, is `failed`.
  Future<OpenWebUiTwoStepStatus> getTwoStepStatus() async {
    try {
      final response = await _dio.get('/api/v1/auths/mfa/status');
      return OpenWebUiTwoStepStatus.fromJson(response.data) ??
          (throw const OpenWebUiAccountSecurityException(
            OpenWebUiAccountSecurityFailure.failed,
          ));
    } on DioException catch (e) {
      throw _apiKeyError('two-step status', e, changes: false);
    }
  }

  /// New recovery codes in place of the account's old ones, checked with a
  /// current [code] (or one of its recovery codes). Made, the server signs
  /// out every session of the account, this one included. The codes come
  /// back only here, once; an answer this app cannot read is made all the
  /// same, with none (empty). The code and the codes are never logged.
  Future<List<String>> regenerateTwoStepRecoveryCodes(
    String code, {
    bool recovery = false,
  }) async => _recoveryCodesIn(
    await _twoStepChange('recovery/codes', {
      'code': code,
      'recovery': recovery,
    }),
  );

  /// Starts replacing the account's authenticator, checked with a current
  /// [code] (or one of its recovery codes): the step for the new one
  /// ([startTwoStepEnrollment], then [confirmTwoStepReplacement]). Nothing
  /// is revoked until it is confirmed. An answer without an enrol step this
  /// app can read is [OpenWebUiTwoStepChangeFailure.outcomeUnknown]: there
  /// is no step to go on with.
  Future<OpenWebUiTwoStepChallenge> startTwoStepReplacement(
    String code, {
    bool recovery = false,
  }) async {
    final data = await _twoStepChange('replace', {
      'code': code,
      'recovery': recovery,
    });
    final challenge = data is Map
        ? OpenWebUiTwoStepChallenge.fromJson(Map<String, dynamic>.from(data))
        : null;
    if (challenge == null || challenge.kind != OpenWebUiTwoStepKind.enroll) {
      throw const OpenWebUiTwoStepChangeException(
        OpenWebUiTwoStepChangeFailure.outcomeUnknown,
      );
    }
    return challenge;
  }

  /// Confirms the new authenticator of a replacement with a [code] from it.
  /// Made, it replaces the old one, the server signs out every session of
  /// the account, this one included, and the new recovery codes come back
  /// only here, once (none, empty, when the answer cannot be read).
  Future<List<String>> confirmTwoStepReplacement(
    String challengeToken,
    String code,
  ) async => _recoveryCodesIn(
    await _twoStepChange('enroll/confirm', {
      'challenge_token': challengeToken,
      'code': code,
    }),
  );

  /// All the recovery codes in a made change's answer, or none: a code that
  /// is not a non-empty string could not sign in, and the sign-in then says
  /// the codes could not be shown.
  static List<String> _recoveryCodesIn(Object? data) {
    final codes = data is Map ? data['recovery_codes'] : null;
    if (codes is! List ||
        codes.any((code) => code is! String || code.isEmpty)) {
      return const <String>[];
    }
    return List<String>.unmodifiable(codes);
  }

  /// A two-step change, answered with its decoded body (null when it cannot
  /// be read: made all the same). The body is taken as bytes and read here,
  /// so one that is not JSON cannot turn an answered change into one with
  /// no answer. Only the step, the status and the failure are logged.
  Future<Object?> _twoStepChange(String step, Map<String, Object?> body) async {
    try {
      final response = await _dio.post(
        '/api/v1/auths/mfa/$step',
        data: body,
        options: Options(
          responseType: ResponseType.bytes,
          // A wrong code is a 401 too: it must not end the session here.
          extra: const {'suppressAuthFailureNotification': true},
        ),
      );
      return _jsonInBytes(response.data);
    } on DioException catch (e) {
      final data = _jsonInBytes(e.response?.data);
      final failure = classifyOpenWebUiTwoStepChangeError(
        e.response?.statusCode,
        data is Map ? data['detail'] : null,
      );
      DebugLogger.warning(
        'two-step-change-refused',
        scope: 'auth/mfa',
        data: {
          'step': step,
          'status': e.response?.statusCode,
          'failure': failure.name,
        },
      );
      throw OpenWebUiTwoStepChangeException(failure);
    }
  }

  /// The account's API key, or null when it has none (the server answers
  /// 404). An answer without a key this app can read is a failure, never
  /// "no key". From [ServerVersionCompat.apiKeyShownOnceVersion] the server
  /// answers only a hint of the key (`sk-…abcd`), under the same name.
  Future<String?> getApiKey() async {
    try {
      final response = await _dio.get('/api/v1/auths/api_key');
      return _apiKeyFrom(response.data) ??
          (throw const OpenWebUiAccountSecurityException(
            OpenWebUiAccountSecurityFailure.failed,
          ));
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      throw _apiKeyError('get', e, changes: false);
    }
  }

  /// A new API key, in place of any the account had: the key, or null when
  /// the answer carries none this app can read. Made whatever its answer's
  /// body says. The body is taken as bytes and decoded here, so one that is
  /// not JSON cannot turn an answered change into one with no answer.
  Future<String?> createApiKey() async {
    final Response<dynamic> response;
    try {
      response = await _dio.post(
        '/api/v1/auths/api_key',
        options: Options(responseType: ResponseType.bytes),
      );
    } on DioException catch (e) {
      throw _apiKeyError('create', e, changes: true);
    }
    try {
      final body = response.data;
      return body is List<int>
          ? _apiKeyFrom(jsonDecode(utf8.decode(body)))
          : null;
    } on FormatException {
      return null;
    }
  }

  /// Deletes the account's API key: it no longer signs in.
  Future<void> deleteApiKey() async {
    try {
      await _dio.delete(
        '/api/v1/auths/api_key',
        options: Options(responseType: ResponseType.bytes),
      );
    } on DioException catch (e) {
      throw _apiKeyError('delete', e, changes: true);
    }
  }

  // The account's user variables (`/api/v1/users/user/variables`). Their
  // values are never logged: only the request and its status.

  /// The account's user variables, in the server's order. An answer this
  /// app cannot read, or with an entry that is not text, is a failed read,
  /// never "none" or fewer: a save replaces the whole set.
  Future<List<OpenWebUiUserVariable>> getUserVariables() async {
    try {
      final response = await _dio.get('/api/v1/users/user/variables');
      final data = response.data;
      final variables = data is Map ? data['variables'] : null;
      if (variables is! Map) {
        throw const OpenWebUiAccountSecurityException(
          OpenWebUiAccountSecurityFailure.failed,
        );
      }
      return [
        for (final MapEntry(:key, :value) in variables.entries)
          if (key is String && value is String)
            OpenWebUiUserVariable(key, value)
          else
            throw const OpenWebUiAccountSecurityException(
              OpenWebUiAccountSecurityFailure.failed,
            ),
      ];
    } on DioException catch (e) {
      throw _userVariablesError('get', e, changes: false);
    }
  }

  /// Replaces the account's user variables with [variables] (made by
  /// [openWebUiUserVariablesPayload]). Made whatever its answer's body says:
  /// the variables are read back, never taken from here.
  Future<void> updateUserVariables(Map<String, String> variables) async {
    try {
      await _dio.post(
        '/api/v1/users/user/variables/update',
        data: {'variables': variables},
        options: Options(responseType: ResponseType.bytes),
      );
    } on DioException catch (e) {
      throw _userVariablesError('update', e, changes: true);
    }
  }

  OpenWebUiAccountSecurityException _userVariablesError(
    String action,
    DioException e, {
    required bool changes,
  }) {
    final status = e.response?.statusCode;
    final failure = classifyOpenWebUiAccountSecurityError(
      status,
      changes: changes,
    );
    DebugLogger.warning(
      'user-variables-failed',
      scope: 'auth/user-variables',
      data: {'action': action, 'status': status, 'failure': failure.name},
    );
    return OpenWebUiAccountSecurityException(failure);
  }

  /// Tells the server this computer's time zone ([zone], an IANA name such
  /// as `Europe/Paris`), as Open WebUI's web app does after signing in and
  /// on every load. Best effort, as there: a failure is logged and ignored.
  Future<void> updateTimezone(String zone) async {
    try {
      await _dio.post(
        '/api/v1/auths/update/timezone',
        data: {'timezone': zone},
        options: Options(responseType: ResponseType.bytes),
      );
    } on DioException catch (e) {
      DebugLogger.warning(
        'timezone-failed',
        scope: 'auth/timezone',
        data: {'status': e.response?.statusCode},
      );
    }
  }

  String? _apiKeyFrom(Object? data) {
    final key = data is Map ? data['api_key'] : null;
    return key is String && key.isNotEmpty ? key : null;
  }

  OpenWebUiAccountSecurityException _apiKeyError(
    String action,
    DioException e, {
    required bool changes,
  }) {
    final status = e.response?.statusCode;
    final data = e.response?.data;
    final failure = classifyOpenWebUiAccountSecurityError(
      status,
      changes: changes,
      detail: data is Map ? data['detail'] : _jsonDetail(data),
    );
    DebugLogger.warning(
      'api-key-failed',
      scope: 'auth/api-key',
      data: {'action': action, 'status': status, 'failure': failure.name},
    );
    return OpenWebUiAccountSecurityException(failure);
  }

  // User info
  Future<User> getCurrentUser({
    bool suppressAuthFailureNotification = false,
    String? candidateAuthToken,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final extra = <String, dynamic>{
      if (suppressAuthFailureNotification)
        'suppressAuthFailureNotification': true,
      ApiAuthInterceptor.candidateAuthTokenExtraKey: ?candidateAuthToken,
      ApiAuthInterceptor.authSnapshotExtraKey: ?authSnapshot,
    };
    final response = await _dio.get(
      '/api/v1/auths/',
      options: extra.isEmpty ? null : Options(extra: extra),
    );
    DebugLogger.log('user-info', scope: 'api/user');
    return User.fromJson(_jsonObject(response));
  }

  Future<AccountMetadata> getAccountMetadata() async {
    final results = await Future.wait<dynamic>([
      _dio.get('/api/v1/auths/').then((response) => response.data),
      (() async {
        try {
          return (await _dio.get('/api/v1/users/user/info')).data;
        } catch (_) {
          return null;
        }
      })(),
    ]);

    final accountData = _coerceResponseMap(results[0]);
    if (accountData == null) {
      throw StateError('Unexpected account response type.');
    }

    return AccountMetadata.fromJson(
      accountData,
      info: _coerceResponseMap(results[1]),
    );
  }

  Future<void> updateUserInfo(Map<String, Object?> info) async {
    if (info.isEmpty) {
      return;
    }
    _traceApi('Updating user info');
    await _dio.post('/api/v1/users/user/info/update', data: info);
  }

  Future<AccountMetadata> updateAccountMetadata({
    required String name,
    required String profileImageUrl,
    String? bio,
    String? gender,
    String? dateOfBirth,
    String? timezone,
  }) async {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty) {
      throw ArgumentError('name cannot be empty');
    }

    await _dio.post(
      '/api/v1/auths/update/profile',
      data: {
        'name': trimmedName,
        'profile_image_url': profileImageUrl.trim(),
        'bio': _normalizeNullableString(bio),
        'gender': _normalizeNullableString(gender),
        'date_of_birth': _normalizeNullableString(dateOfBirth),
      },
    );

    if (timezone != null) {
      await _dio.post(
        '/api/v1/auths/update/timezone',
        data: {'timezone': timezone.trim()},
      );
    }

    return getAccountMetadata();
  }

  /// POST `/api/v1/users/user/status/update`: the account's status, an
  /// emoji (Open WebUI's shortcode for it) and a message; empty clears
  /// them. Open WebUI refuses it (403) unless its admin turned statuses on.
  Future<void> updateUserStatus({
    required String emoji,
    required String message,
  }) async {
    await _dio.post(
      '/api/v1/users/user/status/update',
      data: {'status_emoji': emoji, 'status_message': message},
    );
  }

  Future<void> updateAccountPassword({
    required String password,
    required String newPassword,
  }) async {
    const path = '/api/v1/auths/update/password';
    await _refusePasswordBeforeHttps(this, path);
    await _dio.post(
      path,
      data: {'password': password, 'new_password': newPassword},
    );
  }

  Future<WorkspacePagedResponse<WorkspacePrincipalPreview>>
  searchWorkspaceUsers(
    String query, {
    int page = 1,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final response = await _dio.get(
      '/api/v1/users/search',
      queryParameters: {'query': query, 'page': page},
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    return WorkspacePagedResponse.fromJson(
      response.data,
      WorkspacePrincipalPreview.user,
    );
  }

  Future<List<WorkspacePrincipalPreview>> getWorkspaceGroups({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final response = await _dio.get(
      '/api/v1/groups/',
      options: _withAuthSnapshot(Options(), authSnapshot),
    );
    return workspaceJsonList(response.data)
        .map(WorkspacePrincipalPreview.group)
        .toList(growable: false);
  }

  /// Reads the name and email of one user, the way Open WebUI's access editor
  /// names the people a resource is shared with (`GET /users/{id}/info`, open
  /// to any verified user).
  ///
  /// Returns null when the server has no such user (it answers 400) or will
  /// not describe them (403/404). Any other failure is thrown, so a caller
  /// that caches answers can ask again later.
  Future<WorkspacePrincipalPreview?> getWorkspaceUserInfo(
    String userId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    try {
      final response = await _dio.get(
        '/api/v1/users/${Uri.encodeComponent(userId)}/info',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
      final data = response.data;
      if (data is! Map) return null;
      final preview = WorkspacePrincipalPreview.user(
        Map<String, dynamic>.from(data),
      );
      return preview.id == userId ? preview : null;
    } on DioException catch (error) {
      switch (error.response?.statusCode) {
        case 400 || 403 || 404:
          return null;
      }
      rethrow;
    }
  }

  // Permissions & Features
  Future<Map<String, dynamic>> getUserPermissions({
    ApiAuthSnapshot? authSnapshot,
  }) async {
    _traceApi('Fetching user permissions');
    try {
      final response = await _dio.get(
        '/api/v1/users/permissions',
        options: _withAuthSnapshot(Options(), authSnapshot),
      );
      return response.data as Map<String, dynamic>;
    } catch (e) {
      _traceApi('Error fetching user permissions: $e');
      if (e is DioException) {
        _traceApi('Permissions error response: ${e.response?.data}');
        _traceApi('Permissions error status: ${e.response?.statusCode}');
      }
      rethrow;
    }
  }
}

/// The `detail` of a JSON error body taken as bytes, or null.
Object? _jsonDetail(Object? body) {
  if (body is! List<int>) return null;
  try {
    final decoded = jsonDecode(utf8.decode(body));
    return decoded is Map ? decoded['detail'] : null;
  } on FormatException {
    return null;
  }
}
