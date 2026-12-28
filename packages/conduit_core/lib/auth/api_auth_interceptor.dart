import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../network/conduit_user_agent.dart';
import '../network/same_origin_redirect_interceptor.dart';

import 'package:conduit_core/services/connectivity_service.dart'
    show answeredWithWebPage;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/sensitive_value_utils.dart'
    show SentValues;

import 'openwebui_server_versions.dart';
import 'openwebui_session_key.dart';
import 'sign_in_failure.dart' show isOpenWebUiError;

/// Immutable authorization value captured for work that must remain bound to
/// the account session that created it, even if the shared [ApiService]
/// interceptor is updated before the queued request reaches [onRequest].
final class ApiAuthSnapshot {
  const ApiAuthSnapshot._(this._token, this._revision);

  final String? _token;
  final int _revision;
}

/// Why the session endpoint turned a request away, as reported to
/// [ApiAuthInterceptor.onAuthTokenInvalid].
enum AuthFailureKind {
  /// Open WebUI refused the session: a 401 or 403 of its own
  /// ([isOpenWebUiError]).
  sessionRejected,

  /// As [sessionRejected], once [ApiAuthInterceptor.renewSession] was asked
  /// for a renewal and none came.
  sessionNotRenewed,

  /// Something else refused it with a 401 or 403: a reverse proxy in front
  /// of the server, wanting a sign-in of its own.
  proxyPage,

  /// A redirect on a server reached with a proxy cookie: the proxy sending
  /// the request to its sign-in, its session having expired.
  proxySessionExpired,
}

/// Consistent authentication interceptor for all API requests
/// Implements security requirements from OpenAPI specification
class ApiAuthInterceptor extends Interceptor {
  static const String _neverSentExtraKey = 'conduit.api.never_sent';

  /// Whether [error] is this client's own word, on a request that never went
  /// out for want of its session, or was given up: the server said nothing.
  static bool neverSent(DioException error) =>
      CancelToken.isCancel(error) ||
      error.requestOptions.extra[_neverSentExtraKey] == true;

  static const String authSnapshotExtraKey = 'conduit.api.auth_snapshot';
  static const String candidateAuthTokenExtraKey =
      'conduit.api.candidate_auth_token';

  /// A cookie of the server's own a request carries beside the configured
  /// ones (`name=value`), such as the session a tool's sign-in began under.
  static const String requestCookieExtraKey = 'conduit.api.request_cookie';
  static const String _requestAuthRevisionExtraKey =
      'conduit.api.request_auth_revision';
  static const String _requestAuthTokenExtraKey =
      'conduit.api.request_auth_token';
  static const String _requestCookieSuppressedExtraKey =
      'conduit.api.request_cookie_suppressed';
  static const String _resentExtraKey = 'conduit.api.resent';

  String? _authToken;
  int _authRevision = 0;
  final Uri _serverUri;
  final Map<String, String> customHeaders;
  bool _suppressCookieCustomHeader;
  final bool Function()? _shouldSuppressCookieCustomHeader;
  final Future<Response<dynamic>> Function(RequestOptions options)? _resend;

  // Callbacks for auth events
  void Function(AuthFailureKind kind)? onAuthTokenInvalid;

  /// Renews the session [staleToken] belongs to, after the server refused
  /// it, and answers the token now in use, or null when it could not. Set on
  /// the live client only: a refused request is sent once more with what it
  /// answers.
  Future<String?> Function(String staleToken)? renewSession;
  Future<void> Function()? onTokenInvalidated;

  /// Told when a request was refused in words that can mean that the token in
  /// use is dead, and no renewal answers it. The session endpoint's own refusal
  /// goes to [onAuthTokenInvalid].
  void Function()? onTokenRefused;

  // Public endpoints that don't require authentication. The two-step sign-in
  // routes (Open WebUI 0.12) authenticate with the challenge token in their
  // body, before any session exists.
  static const Set<String> _publicEndpoints = {
    '/api/v1/auths/signin',
    '/api/v1/auths/signup',
    '/api/v1/auths/ldap',
    '/api/v1/auths/mfa/verify',
    '/api/v1/auths/mfa/enroll/start',
    '/api/v1/auths/mfa/enroll/confirm',
    '/api/v1/auths/mfa/recover',
    // Open WebUI 0.14.2: the refresh token in the body is the credential;
    // a web sign-in's request and exchange carry none.
    '/api/v1/auths/sessions/refresh',
    '/api/v1/auths/sessions/requests',
    '/api/v1/auths/sessions/exchange',
  };

  // Public endpoints named by an OAuth provider. A browser sign-in asks the
  // login route where the provider signs in, and trades the provider's
  // access token at the exchange route, both before any session exists.
  static final List<RegExp> _publicEndpointPatterns = [
    RegExp(r'^/oauth/[a-z0-9_-]+/login$'),
    RegExp(r'^/api/v1/auths/oauth/[a-z0-9_-]+/token/exchange$'),
  ];

  // Endpoints that have optional authentication (work without but better with)
  static const Set<String> _optionalAuthEndpoints = {
    '/health',
    '/api/config',
    '/api/models',
  };

  // Only a small set of session-validation endpoints should raise a
  // connection/auth issue. Most other 401/403 responses are endpoint-level
  // permissions or disabled features and should be handled locally.
  static const Set<String> _authFailureEndpoints = {
    '/api/v1/auths',
    '/api/v1/auths/',
  };

  ApiAuthInterceptor({
    required String serverUrl,
    String? authToken,
    this.onAuthTokenInvalid,
    this.onTokenInvalidated,
    this.customHeaders = const {},
    bool suppressCookieCustomHeader = false,
    bool Function()? shouldSuppressCookieCustomHeader,
    Future<Response<dynamic>> Function(RequestOptions options)? resend,
  }) : _resend = resend,
       _serverUri = Uri.parse(serverUrl),
       _authToken = authToken,
       _suppressCookieCustomHeader = suppressCookieCustomHeader,
       _shouldSuppressCookieCustomHeader = shouldSuppressCookieCustomHeader;

  /// A token renewed for the session already in use replaces the bearer
  /// and keeps the revision: work bound to the session goes on, with the new
  /// token. One issued before the bearer is ignored. Any other token is
  /// another session.
  void updateAuthToken(String? token) {
    if (token == _authToken || !openWebUiTokenReplaces(_authToken, token)) {
      return;
    }
    final sameSession = sameOpenWebUiSession(token, _authToken);
    _authToken = token;
    if (!sameSession) _authRevision++;
  }

  String? get authToken => _authToken;

  final SentValues _sent = SentValues();

  /// The tokens requests went out with, the last ones before a renewal too.
  List<String> get sentTokens => _sent.values;

  /// Monotonic identity for account-scoped caches owned by this interceptor.
  int get authenticationEpoch => _authRevision;

  void setCookieCustomHeaderSuppressed(bool suppressed) {
    if (_suppressCookieCustomHeader == suppressed) return;
    _suppressCookieCustomHeader = suppressed;
    // Cookie credentials are part of the authenticated transport identity.
    // Rotating their availability invalidates callbacks from dispatched work
    // just like rotating the bearer token does.
    _authRevision++;
  }

  /// Whether a configured reverse-proxy Cookie must be omitted right now.
  ///
  /// The optional resolver lets short-lived clients observe a logout fence
  /// that can change after construction. Resolver failures are fail-closed so
  /// provider teardown can never reattach a persisted proxy session.
  bool get cookieCustomHeaderSuppressed {
    if (_suppressCookieCustomHeader) return true;
    final resolver = _shouldSuppressCookieCustomHeader;
    if (resolver == null) return false;
    try {
      return resolver();
    } catch (_) {
      return true;
    }
  }

  /// What tells the requests of one session from another's: those of
  /// [snapshot], or of the session in use. A renewed token is another.
  Object requestIdentity(ApiAuthSnapshot? snapshot) => snapshot == null
      ? (_authToken, _authRevision)
      : (snapshot._token, snapshot._revision);

  ApiAuthSnapshot captureSnapshot() =>
      ApiAuthSnapshot._(_authToken, _authRevision);

  /// Runs [send] with every request it makes bound to [snapshot], those it
  /// does not bind itself, too: one that another session overtakes before it
  /// goes out is refused, as with [authSnapshotExtraKey]. A client of its own
  /// that it asks meanwhile, to renew the session, is not bound: each has its
  /// own sessions. What it leaves running, such as a timer, is bound no longer
  /// once it is done.
  Future<T> boundTo<T>(
    ApiAuthSnapshot snapshot,
    Future<T> Function() send,
  ) async {
    ApiAuthSnapshot? bound = snapshot;
    try {
      return await runZoned(send, zoneValues: {this: () => bound});
    } finally {
      bound = null;
    }
  }

  /// Whether [snapshot] is still the session requests go as: false once
  /// another has replaced it, when a request bound to it is refused.
  bool snapshotIsCurrent(ApiAuthSnapshot snapshot) =>
      snapshot._revision == _authRevision &&
      sameOpenWebUiSession(snapshot._token, _authToken);

  String _endpointPath(String rawPath) {
    final parsed = Uri.tryParse(rawPath);
    final path = parsed?.path ?? rawPath.split(RegExp(r'[?#]')).first;
    if (path.isEmpty) return '/';
    return path.startsWith('/') ? path : '/$path';
  }

  _EndpointAuthMode _authModeFor(String path) {
    if (_publicEndpoints.contains(path) ||
        _publicEndpointPatterns.any((pattern) => pattern.hasMatch(path))) {
      return _EndpointAuthMode.public;
    }
    if (_optionalAuthEndpoints.contains(path)) {
      return _EndpointAuthMode.optional;
    }
    return _EndpointAuthMode.required;
  }

  bool _shouldNotifyAuthFailure(String path) {
    return _authFailureEndpoints.contains(path);
  }

  bool _targetsServerOrigin(RequestOptions options) {
    final Uri requestUri;
    try {
      requestUri = options.uri;
    } on FormatException {
      return false;
    }
    if (!requestUri.hasScheme && !requestUri.hasAuthority) return true;

    return isCredentialSafeRedirectTarget(_serverUri, requestUri);
  }

  void _removeServerCredentials(RequestOptions options) {
    options.headers.removeWhere(
      (header, _) => _isServerCredentialHeader(header),
    );
  }

  bool _isServerCredentialHeader(String header) {
    final normalized = header.toLowerCase();
    return normalized == 'authorization' ||
        customHeaders.keys.any((name) => name.toLowerCase() == normalized);
  }

  /// Refreshes adapter-mutated headers before a redirect re-enters Dio.
  /// Server credentials and product identity are reapplied by [onRequest].
  void prepareRedirectReplay(RequestOptions options) {
    final headers = Map<String, dynamic>.of(options.headers)
      ..removeWhere(
        (name, _) =>
            _isServerCredentialHeader(name) ||
            ConduitUserAgent.isHeaderName(name),
      );
    options.headers = headers;
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    if (!_targetsServerOrigin(options)) {
      // The shared Dio instance is also used for externally hosted images.
      // Never forward credentials belonging to the selected Open WebUI server
      // to an absolute URL on another origin.
      _removeServerCredentials(options);
      if (!options.headers.keys.any(ConduitUserAgent.isHeaderName)) {
        final runtimeDefault = ConduitUserAgent.runtimeDefaultValue;
        if (runtimeDefault != null) {
          options.headers[ConduitUserAgent.headerName] = runtimeDefault;
        }
      }
      options.headers['Content-Type'] ??= 'application/json';
      options.headers['Accept'] ??= 'application/json';
      handler.next(options);
      return;
    }

    final path = _endpointPath(options.path);
    final authMode = _authModeFor(path);
    _removeServerCredentials(options);
    final snapshot =
        options.extra[authSnapshotExtraKey] ??
        (Zone.current[this] as ApiAuthSnapshot? Function()?)?.call();
    if (snapshot is ApiAuthSnapshot && !snapshotIsCurrent(snapshot)) {
      handler.reject(
        DioException(
          requestOptions: options,
          type: DioExceptionType.cancel,
          error: 'Authorization session changed before request dispatch.',
        ),
      );
      return;
    }
    final candidateToken = options.extra[candidateAuthTokenExtraKey];
    // A current snapshot is this session, whose newest token is the one
    // the server still takes.
    final token = candidateToken is String ? candidateToken : _authToken;
    final requestCookieSuppressed = cookieCustomHeaderSuppressed;
    // Bind any eventual 401/403 callback to the session that dispatched this
    // request. A response from account A must not flip account B to an error
    // after the shared interceptor has rotated tokens.
    // Callers commonly pass const Options.extra maps. Dio exposes the same map
    // on RequestOptions, so take a mutable request-local copy before stamping
    // response ownership metadata.
    options.extra = Map<String, dynamic>.of(options.extra);
    options.extra[_requestAuthRevisionExtraKey] = _authRevision;
    options.extra[_requestAuthTokenExtraKey] = token;
    options.extra[_requestCookieSuppressedExtraKey] = requestCookieSuppressed;

    if (authMode == _EndpointAuthMode.required) {
      if (token == null || token.isEmpty) {
        options.extra[_neverSentExtraKey] = true;
        final error = DioException(
          requestOptions: options,
          response: Response(
            requestOptions: options,
            statusCode: 401,
            data: {'detail': 'Authentication required for this endpoint'},
          ),
          type: DioExceptionType.badResponse,
        );
        handler.reject(error);
        return;
      }
    }

    if (authMode != _EndpointAuthMode.public &&
        token != null &&
        token.isNotEmpty) {
      options.headers['Authorization'] = 'Bearer $token';
      _sent.use([token]);
    }

    // Add custom headers from server config (with safety checks)
    if (customHeaders.isNotEmpty) {
      customHeaders.forEach((key, value) {
        final lowerKey = key.toLowerCase();
        if (lowerKey == 'authorization' ||
            ConduitUserAgent.isHeaderName(lowerKey)) {
          DebugLogger.warning(
            'Skipping reserved header override attempt: $key',
          );
          return;
        }
        if (requestCookieSuppressed && lowerKey == 'cookie') return;
        final kept =
            lowerKey == 'cookie' && _keepsOutOpenWebUiCookies(path, token)
            ? withoutOpenWebUiBrowserCookies(value)
            : value;
        if (kept.isNotEmpty) options.headers[key] = kept;
      });
    }
    if (options.extra[requestCookieExtraKey] case final String cookie) {
      final name = options.headers.keys.firstWhere(
        (header) => header.toLowerCase() == 'cookie',
        orElse: () => 'Cookie',
      );
      final configured = options.headers[name];
      options.headers[name] = configured == null
          ? cookie
          : '$configured; $cookie';
    }

    // Add other common headers for API consistency
    options.headers['Content-Type'] ??= 'application/json';
    options.headers['Accept'] ??= 'application/json';
    ConduitUserAgent.applyTo(options.headers);

    handler.next(options);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    if (!_targetsServerOrigin(err.requestOptions)) {
      handler.next(err);
      return;
    }
    final refused = err.response;
    if (_resend != null &&
        refused?.statusCode == 401 &&
        refused?.data is ResponseBody) {
      unawaited(_answerStreamedRefusal(err, handler));
      return;
    }
    _answerRefusal(err, handler);
  }

  /// A streamed request refused before its body was read (its client takes
  /// only a success as an answer): read, then answered as any other.
  Future<void> _answerStreamedRefusal(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    final Object? detail;
    try {
      detail = await _detailOfRefusal(err.response!);
    } catch (_) {
      _answerError(err, handler);
      return;
    }
    _answerRefusal(
      err,
      handler,
      refused: _refusesTheToken(err.response, detail: detail),
    );
  }

  void _answerRefusal(
    DioException err,
    ErrorInterceptorHandler handler, {
    bool? refused,
  }) {
    final resend = _resend;
    if (resend != null &&
        _refusedAnEarlierToken(
          err.requestOptions,
          err.response,
          refused: refused,
        )) {
      unawaited(_resendOnce(err, resend, handler));
      return;
    }
    final renew = renewSession;
    if (resend != null &&
        renew != null &&
        _refusedTheSessionToken(
          err.requestOptions,
          err.response,
          refused: refused,
        )) {
      unawaited(_renewAndResendOnce(err, renew, resend, handler));
      return;
    }
    _noteRefusedToken(err.requestOptions, err.response, refused: refused);
    _answerError(err, handler);
  }

  void _noteRefusedToken(
    RequestOptions options,
    Response<dynamic>? response, {
    bool? refused,
  }) {
    if ((refused ?? _refusesTheToken(response)) &&
        options.extra['suppressAuthFailureNotification'] != true &&
        options.extra[candidateAuthTokenExtraKey] is! String &&
        options.extra[_requestAuthRevisionExtraKey] == _authRevision &&
        options.extra[_requestAuthTokenExtraKey] == _authToken &&
        !_shouldNotifyAuthFailure(_endpointPath(options.path))) {
      onTokenRefused?.call();
    }
  }

  /// The `detail` of [response]'s refusal. A streamed body is read up to
  /// [_refusalReadLimit] and put back as it came: one longer is no token
  /// refusal, and its rest is left unread for its caller; one whose read
  /// fails is put back as what was read, then that failure.
  static Future<Object?> _detailOfRefusal(Response<dynamic> response) async {
    final body = response.data;
    if (body is! ResponseBody) return _detailOf(body);
    final bytes = <int>[];
    final source = StreamIterator(body.stream);
    ResponseBody putBack(Stream<Uint8List> stream) => ResponseBody(
      stream,
      body.statusCode,
      headers: body.headers,
      statusMessage: body.statusMessage,
    );
    try {
      while (await source.moveNext()) {
        final chunk = source.current;
        final room = _refusalReadLimit - bytes.length;
        if (chunk.length > room) {
          bytes.addAll(Uint8List.sublistView(chunk, 0, room));
          response.data = putBack(
            _readThenRest(bytes, Uint8List.sublistView(chunk, room), source),
          );
          return null;
        }
        bytes.addAll(chunk);
      }
    } catch (error, stackTrace) {
      response.data = putBack(_readThenFailed(bytes, error, stackTrace));
      rethrow;
    }
    response.data = ResponseBody.fromBytes(
      bytes,
      body.statusCode,
      headers: body.headers,
      statusMessage: body.statusMessage,
    );
    return _detailOf(bytes);
  }

  /// Far more than any of [_tokenRefusals] as a JSON body: the server's or a
  /// proxy's text decides no more of what the app holds than this.
  static const _refusalReadLimit = 4096;

  static Stream<Uint8List> _readThenRest(
    List<int> read,
    Uint8List unread,
    StreamIterator<Uint8List> rest,
  ) async* {
    try {
      yield Uint8List.fromList(read);
      yield unread;
      while (await rest.moveNext()) {
        yield rest.current;
      }
    } finally {
      await rest.cancel();
    }
  }

  void _answerError(DioException err, ErrorInterceptorHandler handler) {
    final statusCode = err.response?.statusCode;
    // Classify the endpoint-relative path rather than the fully resolved URI.
    // The latter includes a configured Open WebUI base-path prefix and would
    // otherwise hide auth failures for subpath-hosted installations.
    final path = _endpointPath(err.requestOptions.path);

    final suppressAuthFailureNotification =
        err.requestOptions.extra['suppressAuthFailureNotification'] == true;
    final requestRevision =
        err.requestOptions.extra[_requestAuthRevisionExtraKey];
    final requestToken = err.requestOptions.extra[_requestAuthTokenExtraKey];
    final requestCookieSuppressed =
        err.requestOptions.extra[_requestCookieSuppressedExtraKey];
    final responseOwnsCurrentSession =
        requestRevision == _authRevision &&
        requestToken == _authToken &&
        requestCookieSuppressed is bool &&
        requestCookieSuppressed == cookieCustomHeaderSuppressed;
    if (statusCode case final code?
        when !suppressAuthFailureNotification &&
            responseOwnsCurrentSession &&
            (code == 401 || code == 403)) {
      _handleAuthorizationError(
        path: path,
        statusCode: code,
        // Anything but Open WebUI's own refusal is something in front of it.
        kind: isOpenWebUiError(err.response)
            ? AuthFailureKind.sessionRejected
            : AuthFailureKind.proxyPage,
      );
    } else if (statusCode case final code?
        when !suppressAuthFailureNotification &&
            responseOwnsCurrentSession &&
            code >= 300 &&
            code < 400 &&
            hasProxyCookieHeader &&
            _shouldNotifyAuthFailure(path)) {
      // The service client never follows redirects. A redirect on the session
      // endpoint of a cookie-fronted server is the auth proxy bouncing us to
      // its login page: the proxy session expired (issues #690, #698).
      _notifyAuthFailure(
        '$code redirect on session endpoint - proxy session likely expired',
        AuthFailureKind.proxySessionExpired,
      );
    }

    handler.next(err);
  }

  /// Whether [response] refused the earlier token of the session now in use
  /// that its request went with: a renewal landed while it was out, so the
  /// refusal says nothing of the session. Tried once more with the session's
  /// token.
  bool _refusedAnEarlierToken(
    RequestOptions options,
    Response<dynamic>? response, {
    bool? refused,
  }) {
    final sent = options.extra[_requestAuthTokenExtraKey];
    final current = _authToken;
    final data = options.data;
    return (refused ?? _refusesTheToken(response)) &&
        options.extra[_resentExtraKey] != true &&
        options.extra[candidateAuthTokenExtraKey] is! String &&
        sent is String &&
        current != null &&
        sent != current &&
        sameOpenWebUiSession(sent, current) &&
        data is! FormData &&
        data is! Stream;
  }

  /// A refusal the request accepts as an answer (its `validateStatus` lets
  /// 401 and 403 through, as a streamed chat's does) is tried once more the
  /// same way as one that fails.
  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    if (_endpointPath(response.requestOptions.path) == '/api/config' &&
        _targetsServerOrigin(response.requestOptions)) {
      _noteServerVersion(response);
    }
    if (_resend == null || !_targetsServerOrigin(response.requestOptions)) {
      handler.next(response);
    } else if (response.statusCode == 401) {
      unawaited(_answerAcceptedRefusal(response, handler));
    } else if (_configForNobody(response)) {
      unawaited(_answerConfigForNobody(response, handler));
    } else {
      handler.next(response);
    }
  }

  /// Whether [response] is `/api/config` as anybody gets it, although its
  /// request went with a session's token: Open WebUI refuses none there. One
  /// that ran out (they last 15 minutes) gets an answer without what only an
  /// account is told, such as whether it has a calendar.
  bool _configForNobody(Response<dynamic> response) {
    final options = response.requestOptions;
    final sent = options.extra[_requestAuthTokenExtraKey];
    if (response.statusCode != 200 ||
        _endpointPath(options.path) != '/api/config' ||
        sent is! String ||
        openWebUiSessionKey(sent) == sent) {
      return false;
    }
    final features = _configIn(response)?['features'];
    return features is Map &&
        !const [
          'enable_calendar',
          'enable_channels',
          'enable_memories',
        ].any(features.containsKey);
  }

  /// The session whose renewed token got the settings as anybody does: its
  /// server says no more, and neither a renewal nor a read is owed for it.
  String? _toldAsAnybody;

  /// Whether a renewed token may be told more in `/api/config` than the one
  /// before: not where one was told the same already.
  bool get renewalMayTellMore =>
      _toldAsAnybody == null ||
      _toldAsAnybody != openWebUiSessionKey(_authToken);

  /// Asks once more with the session's token of now, renewed if need be. The
  /// answer stands when there is none: every other request says what is wrong
  /// with the session.
  Future<void> _answerConfigForNobody(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) async {
    final options = response.requestOptions;
    final session = openWebUiSessionKey(
      options.extra[_requestAuthTokenExtraKey] as String,
    );
    final renew = renewSession;
    if (options.extra[_resentExtraKey] == true) _toldAsAnybody = session;
    if (_toldAsAnybody == session) {
      handler.next(response);
    } else if (_refusedAnEarlierToken(options, response, refused: true)) {
      await _resendAcceptedOnce(response, _resend!, handler);
    } else if (renew != null &&
        _refusedTheSessionToken(options, response, refused: true)) {
      await _renewAndResendAcceptedOnce(response, renew, _resend!, handler);
    } else {
      handler.next(response);
    }
  }

  Future<void> _answerAcceptedRefusal(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) async {
    final Object? detail;
    try {
      detail = await _detailOfRefusal(response);
    } catch (_) {
      handler.next(response);
      return;
    }
    final options = response.requestOptions;
    final refusesToken = _refusesTheToken(response, detail: detail);
    final resend = _resend;
    final renew = renewSession;
    if (resend == null || !refusesToken) {
      handler.next(response);
    } else if (_refusedAnEarlierToken(options, response, refused: true)) {
      await _resendAcceptedOnce(response, resend, handler);
    } else if (renew != null &&
        _refusedTheSessionToken(options, response, refused: true)) {
      await _renewAndResendAcceptedOnce(response, renew, resend, handler);
    } else {
      _noteRefusedToken(options, response, refused: true);
      handler.next(response);
    }
  }

  Future<void> _renewAndResendAcceptedOnce(
    Response<dynamic> refused,
    Future<String?> Function(String staleToken) renew,
    Future<Response<dynamic>> Function(RequestOptions options) resend,
    ResponseInterceptorHandler handler,
  ) async {
    final options = refused.requestOptions;
    if (await _renewedFrom(options, renew) == null) {
      handler.next(refused);
      return;
    }
    await _resendAcceptedOnce(refused, resend, handler);
  }

  Future<void> _resendAcceptedOnce(
    Response<dynamic> refused,
    Future<Response<dynamic>> Function(RequestOptions options) resend,
    ResponseInterceptorHandler handler,
  ) async {
    final body = refused.data;
    // The refusal's own stream is not read: it is closed before the retry.
    if (body is ResponseBody) unawaited(body.stream.listen(null).cancel());
    final options = refused.requestOptions;
    options.extra[_resentExtraKey] = true;
    try {
      handler.resolve(await resend(options));
    } on DioException catch (again) {
      handler.reject(again);
    } catch (_) {
      handler.next(refused);
    }
  }

  /// Whether [response] is Open WebUI refusing the bearer token itself, as
  /// 0.14.2 and 0.14.3 answer it (seen on both): "401 Unauthorized" for one
  /// that has run out or does not decode, "Invalid token" for one whose
  /// session ended. Their other 401s say nothing of the token (a wrong code,
  /// "You do not have permission…", a chat they cannot find, a terminal's
  /// refusal passed through): never renewed, never sent again. Some of their
  /// routes word a permission refusal "401 Unauthorized" too: that one costs
  /// a renewal and one more try. "Not authenticated" means no token reached
  /// the server: one was sent, so renewing cannot help.
  static bool refusesTheToken(Response<dynamic>? response) =>
      _refusesTheToken(response);

  static bool _refusesTheToken(Response<dynamic>? response, {Object? detail}) =>
      response?.statusCode == 401 &&
      !answeredWithWebPage(response!.headers) &&
      _tokenRefusals.contains(detail ?? _detailOf(response.data));

  static const _tokenRefusals = {
    '401 Unauthorized',
    'Invalid token',
    'Your session has expired or the token is invalid. Please sign in again.',
  };

  static Stream<Uint8List> _readThenFailed(
    List<int> read,
    Object error,
    StackTrace stackTrace,
  ) async* {
    if (read.isNotEmpty) yield Uint8List.fromList(read);
    Error.throwWithStackTrace(error, stackTrace);
  }

  /// The `detail` of an Open WebUI error body, decoded or not.
  static Object? _detailOf(Object? data) {
    Object? json = data;
    try {
      if (data is List<int>) json = jsonDecode(utf8.decode(data));
      if (data is String) json = jsonDecode(data);
    } catch (_) {
      return null;
    }
    return json is Map ? json['detail'] : null;
  }

  /// Whether [response] is Open WebUI refusing the session token in use,
  /// one that names a session (0.14.2), which a renewal may answer.
  bool _refusedTheSessionToken(
    RequestOptions options,
    Response<dynamic>? response, {
    bool? refused,
  }) {
    final sent = options.extra[_requestAuthTokenExtraKey];
    final data = options.data;
    return (refused ?? _refusesTheToken(response)) &&
        options.extra[_resentExtraKey] != true &&
        options.extra[candidateAuthTokenExtraKey] is! String &&
        sent is String &&
        sent == _authToken &&
        openWebUiSessionKey(sent) != sent &&
        data is! FormData &&
        data is! Stream;
  }

  Future<void> _renewAndResendOnce(
    DioException err,
    Future<String?> Function(String staleToken) renew,
    Future<Response<dynamic>> Function(RequestOptions options) resend,
    ErrorInterceptorHandler handler,
  ) async {
    // A renewal that did not come answered the refusal itself (signed out, or
    // the connection issue shown), or there was nothing to renew with, which
    // ends the session once its own endpoint is the one refusing.
    final options = err.requestOptions;
    if (await _renewedFrom(options, renew) == null) {
      if (_shouldNotifyAuthFailure(_endpointPath(options.path)) &&
          options.extra['suppressAuthFailureNotification'] != true &&
          options.extra[_requestAuthTokenExtraKey] == _authToken) {
        _notifyAuthFailure(
          'the session was refused, and nothing renewed it',
          AuthFailureKind.sessionNotRenewed,
        );
      }
      handler.next(err);
      return;
    }
    await _resendOnce(err, resend, handler);
  }

  /// The token that renewed the one [options] went with, now in use, or
  /// null when no renewal came.
  Future<String?> _renewedFrom(
    RequestOptions options,
    Future<String?> Function(String staleToken) renew,
  ) async {
    final sent = options.extra[_requestAuthTokenExtraKey] as String;
    String? renewed;
    try {
      renewed = await renew(sent);
    } catch (_) {
      renewed = null;
    }
    return renewed == null || renewed == sent || renewed != _authToken
        ? null
        : renewed;
  }

  Future<void> _resendOnce(
    DioException err,
    Future<Response<dynamic>> Function(RequestOptions options) resend,
    ErrorInterceptorHandler handler,
  ) async {
    final options = err.requestOptions;
    options.extra[_resentExtraKey] = true;
    try {
      handler.resolve(await resend(options));
    } on DioException catch (again) {
      handler.next(again);
    } catch (_) {
      handler.next(err);
    }
  }

  /// Whether Open WebUI's own cookies stay out of a configured `Cookie`
  /// header: with a token that names a session (0.14.2), on the session
  /// routes, and on the sign-in routes, where any of them makes the request
  /// a browser's, which gets no session an app can renew. A server that said
  /// it is from before 0.14.2, as any of its clients heard or the app keeps
  /// ([OpenWebUiServerVersions]), has no such check: its sign-in routes get
  /// the header as it is, as they always did.
  bool _keepsOutOpenWebUiCookies(String path, String? token) =>
      (token != null && openWebUiSessionKey(token) != token) ||
      path.startsWith('/api/v1/auths/sessions') ||
      (_publicEndpoints.contains(path) && !_beforeSessions);

  /// Every `/api/config` answer through this client tells the other clients
  /// of its server ([OpenWebUiServerVersions]), a JSON object or its text.
  void _noteServerVersion(Response<dynamic> response) {
    if (response.statusCode != 200) return;
    if (_configIn(response) case final config?) {
      OpenWebUiServerVersions.heard(_serverUri.toString(), config['version']);
    }
  }

  static Map<dynamic, dynamic>? _configIn(Response<dynamic> response) {
    var data = response.data;
    if (data is String) {
      try {
        data = jsonDecode(data);
      } catch (_) {
        return null;
      }
    }
    return data is Map ? data : null;
  }

  bool get _beforeSessions =>
      OpenWebUiServerVersions.beforeSessions(_serverUri.toString());

  /// Whether this client carries a reverse-proxy session cookie.
  bool get hasProxyCookieHeader =>
      customHeaders.keys.any((key) => key.toLowerCase() == 'cookie');

  void _handleAuthorizationError({
    required String path,
    required int statusCode,
    required AuthFailureKind kind,
  }) {
    final statusLabel = statusCode == 401 ? 'Unauthorized' : 'Forbidden';
    final authMode = _authModeFor(path);

    if (authMode == _EndpointAuthMode.required &&
        _shouldNotifyAuthFailure(path)) {
      _notifyAuthFailure(
        '$statusCode $statusLabel on required endpoint - '
        'notifying app without clearing token',
        kind,
      );
      return;
    }

    DebugLogger.auth(
      '$statusCode on non-essential endpoint - keeping auth token',
    );
  }

  /// Clear auth token and notify callbacks
  /// Note: This should only be called for explicit logout, not for connection errors
  void _clearAuthToken() {
    updateAuthToken(null);
    final future = onTokenInvalidated?.call();
    if (future != null) {
      unawaited(future);
    }
  }

  void _notifyAuthFailure(String message, AuthFailureKind kind) {
    DebugLogger.auth(message);
    onAuthTokenInvalid?.call(kind);
  }

  /// Explicitly clear auth token for logout scenarios
  void clearAuthTokenForLogout() {
    _clearAuthToken();
  }
}

enum _EndpointAuthMode { public, optional, required }
