import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpHeaders, HttpStatus;
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/auth/oidc/oidc.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/browser_sign_in_session.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/browser_auth_port.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/conduit_core.dart' show InlineWorkerPort;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

const _issuer = 'https://id.example/realms/main';
const _authorize = '$_issuer/protocol/openid-connect/auth';
const _tokenEndpoint = '$_issuer/protocol/openid-connect/token';
const _revocation = '$_issuer/protocol/openid-connect/revoke';
const _exchangePath = '/api/v1/auths/oauth/oidc/token/exchange';
const _config = BrowserSignInConfig(provider: 'oidc', clientId: 'conduit');

/// Shaped like an Open WebUI JWT, so a caller's format check accepts it.
const _owuiToken = 'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InVzZXItYSJ9.sig';

/// Open WebUI's side: its login route and token exchange, by path.
final class _OpenWebUi implements HttpClientAdapter {
  _OpenWebUi(this.answers);

  final Map<String, ResponseBody Function(RequestOptions)> answers;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return answers[options.uri.path]?.call(options) ??
        _json(HttpStatus.notFound, {'detail': 'Not Found'});
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(int status, Object body) => ResponseBody.fromString(
  jsonEncode(body),
  status,
  headers: {
    Headers.contentTypeHeader: [Headers.jsonContentType],
  },
);

ResponseBody _redirectTo(String location) => ResponseBody.fromString(
  '',
  HttpStatus.found,
  headers: {
    HttpHeaders.locationHeader: [location],
  },
);

/// Open WebUI sending a browser to [authorize] for its own sign-in.
ResponseBody _loginRedirect({String authorize = _authorize}) => _redirectTo(
  Uri.parse(authorize)
      .replace(
        queryParameters: {
          'response_type': 'code',
          'client_id': 'open-webui',
          'redirect_uri': 'https://chat.example/oauth/oidc/callback',
          'state': 'open-webui-state',
          'audience': 'chat-api',
        },
      )
      .toString(),
);

/// The identity provider: its discovery document, token and revocation
/// endpoints. Records each request.
final class _Idp {
  final requests = <http.Request>[];
  String refreshTokenIssued = 'idp-refresh';
  Map<String, Object?>? tokenError;

  /// Answers the token endpoint in place of the provider, as something in
  /// front of it would.
  http.Response Function()? tokenAnswer;
  bool unreachable = false;

  /// Runs before the token endpoint answers a refresh.
  FutureOr<void> Function()? onRefresh;

  /// The ID token a code exchange answers with, if any.
  String? idToken;

  /// Holds every answer until it completes, when set.
  Future<void>? answerAfter;

  /// Whether the discovery document lists a token introspection endpoint.
  bool introspects = false;

  /// Completes once the first request reaches the provider.
  final reached = Completer<void>();

  late final MockClient client = MockClient((request) async {
    requests.add(request);
    if (!reached.isCompleted) reached.complete();
    await answerAfter;
    if (unreachable) throw http.ClientException('offline');
    final url = request.url.toString();
    if (url == '$_issuer/.well-known/openid-configuration') {
      return _jsonResponse(200, {
        'issuer': _issuer,
        'authorization_endpoint': _authorize,
        'token_endpoint': _tokenEndpoint,
        'revocation_endpoint': _revocation,
        'scopes_supported': ['openid', 'email', 'profile', 'offline_access'],
        if (introspects) 'introspection_endpoint': '$_issuer/introspect',
      });
    }
    if (url == _tokenEndpoint) {
      if (request.bodyFields['grant_type'] == 'refresh_token') {
        await onRefresh?.call();
      }
      final answer = tokenAnswer;
      if (answer != null) return answer();
      final error = tokenError;
      if (error != null) return _jsonResponse(400, error);
      return _jsonResponse(200, {
        'access_token': 'idp-access',
        'refresh_token': refreshTokenIssued,
        'token_type': 'Bearer',
        'scope': 'openid email profile offline_access',
        'expires_in': 300,
        if (request.bodyFields['grant_type'] == 'authorization_code')
          'id_token': ?idToken,
      });
    }
    if (url == _revocation) return http.Response('', 200);
    return _jsonResponse(404, {'error': 'not_found'});
  });

  Iterable<http.Request> get tokenRequests =>
      requests.where((request) => request.url.toString() == _tokenEndpoint);
}

http.Response _jsonResponse(int status, Object body) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

/// The system browser: answers each sign-in with [answer].
final class _Browser implements BrowserAuthPort {
  _Browser(this.answer);

  BrowserAuthResult Function(Uri url, Uri redirectUri) answer;
  final opened = <Uri>[];
  bool supported = true;

  @override
  bool get isSupported => supported;

  @override
  Future<BrowserAuthResult> authorize(
    Uri url, {
    required Uri redirectUri,
    bool preferEphemeral = false,
  }) async {
    opened.add(url);
    return answer(url, redirectUri);
  }

  @override
  Future<void> cancel() async {}
}

/// An unsigned JWT carrying [claims].
String _jwt(Map<String, Object?> claims) =>
    'eyJhbGciOiJub25lIn0.'
    '${base64Url.encode(utf8.encode(jsonEncode(claims))).replaceAll('=', '')}'
    '.sig';

/// The identity provider signing the user in and sending them back.
BrowserAuthResult _signedIn(Uri url, Uri redirectUri) => BrowserAuthResult(
  outcome: BrowserAuthOutcome.success,
  callbackUri: redirectUri.replace(
    queryParameters: {
      'code': 'the-code',
      'state': url.queryParameters['state']!,
    },
  ),
);

final class _Storage extends Mock implements OptimizedStorageService {}

BrowserSignInSession _session({String refreshToken = 'saved-refresh'}) =>
    BrowserSignInSession(
      serverId: 'server-1',
      provider: 'oidc',
      clientId: 'conduit',
      issuer: _issuer,
      tokenEndpoint: _tokenEndpoint,
      revocationEndpoint: _revocation,
      refreshToken: refreshToken,
      scope: 'openid email profile offline_access',
      owuiUserId: 'user-a',
    );

BrowserSignInSession _subjectSession(
  String subject, {
  required String refreshToken,
  String serverId = 'server-1',
  String owuiUserId = 'user-a',
}) => BrowserSignInSession(
  serverId: serverId,
  provider: 'oidc',
  clientId: 'conduit',
  issuer: _issuer,
  tokenEndpoint: _tokenEndpoint,
  revocationEndpoint: _revocation,
  refreshToken: refreshToken,
  owuiUserId: owuiUserId,
  subject: subject,
);

OpenWebUiRegistry _registry({
  BrowserSignInConfig? config = _config,
  String accountId = 'account-a',
}) => OpenWebUiRegistry(
      servers: [
        OpenWebUiServer(
          id: 'server-1',
          name: 'Chat',
          endpoints: [
            OpenWebUiEndpoint(id: 'endpoint-1', url: 'https://chat.example'),
          ],
          browserSignIn: config,
        ),
      ],
      accounts: [OpenWebUiAccount(id: accountId, serverId: 'server-1')],
    );

void main() {
  late WorkerManager workerManager;
  late ApiService api;
  late _OpenWebUi openWebUi;
  late _Idp idp;
  late _Browser browser;
  late BrowserSignInService service;

  /// What the exchange answers next.
  late ResponseBody Function() exchangeAnswer;

  setUpAll(() {
    registerFallbackValue(_session());
  });

  setUp(() {
    workerManager = WorkerManager(worker: const InlineWorkerPort());
    api = ApiService(
      serverConfig: const ServerConfig(
        id: 'account-a',
        name: 'Chat',
        url: 'https://chat.example',
      ),
      workerManager: workerManager,
    );
    exchangeAnswer = () => _json(200, {
      'id': 'user-a',
      'token': _owuiToken,
      'token_type': 'Bearer',
    });
    openWebUi = _OpenWebUi({
      '/oauth/oidc/login': (_) => _loginRedirect(),
      _exchangePath: (_) => exchangeAnswer(),
    });
    api.dio.httpClientAdapter = openWebUi;
    idp = _Idp();
    browser = _Browser(_signedIn);
    service = BrowserSignInService(
      port: browser,
      http: (route) => OidcHttp(route: route, client: idp.client),
    );
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });
  });

  Future<BrowserSignInGrant?> authorize({
    BrowserSignInConfig config = _config,
    String? prompt,
    String? loginHint,
    bool Function()? stopped,
  }) => service.authorize(
    api: api,
    config: config,
    serverId: 'server-1',
    prompt: prompt,
    loginHint: loginHint,
    stopped: stopped,
  );

  Future<BrowserSignInFailure> failureOf(Future<Object?> future) async {
    try {
      await future;
    } on BrowserSignInException catch (error) {
      return error.failure;
    }
    fail('expected a BrowserSignInException');
  }

  group('signing in', () {
    test('called off while the provider is found, never opens the browser',
        () async {
      final found = Completer<void>();
      idp.answerAfter = found.future;
      var calledOff = false;

      final grant = authorize(stopped: () => calledOff);
      await idp.reached.future;
      calledOff = true;
      found.complete();

      check(await grant).isNull();
      check(browser.opened).isEmpty();
    });

    test('finds the provider Open WebUI uses, signs in to it in the browser, '
        'and redeems the code', () async {
      // A session it must not send.
      api.updateAuthToken('session-jwt');
      final grant = await authorize(
        prompt: 'login',
        loginHint: 'a@example.test',
      );

      check(grant).isNotNull()
        ..has((g) => g.serverId, 'serverId').equals('server-1')
        ..has((g) => g.issuer, 'issuer').equals(_issuer)
        ..has((g) => g.accessToken, 'accessToken').equals('idp-access')
        ..has((g) => g.refreshToken, 'refreshToken').equals('idp-refresh')
        ..has(
          (g) => g.revocationEndpoint,
          'revocationEndpoint',
        ).equals(Uri.parse(_revocation));
      final url = browser.opened.single;
      check(url.path).equals(Uri.parse(_authorize).path);
      check(url.queryParameters)
        ..['client_id'].equals('conduit')
        ..['redirect_uri'].equals('conduit://oauth/callback')
        ..['code_challenge_method'].equals('S256')
        ..['scope'].equals('openid email profile offline_access')
        ..['audience'].equals('chat-api')
        ..['prompt'].equals('login')
        ..['login_hint'].equals('a@example.test');
      // Open WebUI's own state stays with its own sign-in.
      check(url.queryParameters['state'])
          .not((s) => s.equals('open-webui-state'));
      final redeem = idp.tokenRequests.single.bodyFields;
      check(redeem)
        ..['grant_type'].equals('authorization_code')
        ..['code'].equals('the-code')
        ..['client_id'].equals('conduit');
      check(redeem.containsKey('client_secret')).isFalse();
      // The probe never carries a session.
      check(openWebUi.requests.single.headers.containsKey('Authorization'))
          .isFalse();
    });

    test(
      'the session it keeps is for the user Open WebUI signs in as',
      () async {
        final grant = (await authorize())!;
        check(grant.session(owuiUserId: 'user-a')).isNotNull()
          ..has((s) => s.owuiUserId, 'owuiUserId').equals('user-a')
          ..has((s) => s.serverId, 'serverId').equals('server-1')
          ..has((s) => s.refreshToken, 'refreshToken').equals('idp-refresh')
          ..has((s) => s.tokenEndpoint, 'tokenEndpoint').equals(_tokenEndpoint);
        check(grant.toString()).not((s) => s.contains('idp-access'));
        // Without a refresh token, there is nothing to keep.
        final unrenewable = BrowserSignInGrant(
          serverId: 'server-1',
          provider: 'oidc',
          clientId: 'conduit',
          issuer: _issuer,
          tokenEndpoint: Uri.parse(_tokenEndpoint),
          accessToken: 'idp-access',
        );
        check(unrenewable.session(owuiUserId: 'user-a')).isNull();
      },
    );

    test('the session it keeps remembers the issuer as entered', () async {
      const typed = BrowserSignInConfig(
        provider: 'oidc',
        clientId: 'conduit',
        issuer: '$_issuer/',
      );
      final found = (await authorize())!;
      final entered = (await authorize(config: typed))!;
      check(found.session(owuiUserId: 'user-a')?.enteredIssuer).isNull();
      check(
        entered.session(owuiUserId: 'user-a')?.enteredIssuer,
      ).equals('$_issuer/');
    });

    test('the session it keeps names the provider\'s user', () async {
      browser.answer = (url, redirectUri) {
        idp.idToken = _jwt({
          'nonce': url.queryParameters['nonce'],
          'sub': 'idp-user-1',
        });
        return _signedIn(url, redirectUri);
      };
      final grant = (await authorize())!;
      check(grant.subject).equals('idp-user-1');
      check(
        grant.session(owuiUserId: 'user-a')?.subject,
      ).equals('idp-user-1');
    });

    test('closing the browser is no failure', () async {
      browser.answer = (_, _) => const BrowserAuthResult.cancelled();
      check(await authorize()).isNull();
      check(idp.tokenRequests).isEmpty();
    });

    for (final (code, failure) in [
      (
        BrowserAuthErrorCodes.authTabRequired,
        BrowserSignInFailure.authTabRequired,
      ),
      (
        BrowserAuthErrorCodes.noBrowser,
        BrowserSignInFailure.browserUnavailable,
      ),
      (
        BrowserAuthErrorCodes.presentationFailed,
        BrowserSignInFailure.presentationFailed,
      ),
      (
        BrowserAuthErrorCodes.unexpectedCallback,
        BrowserSignInFailure.callbackMismatch,
      ),
    ]) {
      test('a browser that fails with $code', () async {
        browser.answer = (_, _) => BrowserAuthResult.failed(code);
        check(await failureOf(authorize())).equals(failure);
      });
    }

    test('a newer sign-in replacing this one is no failure', () async {
      browser.answer = (_, _) =>
          const BrowserAuthResult.failed(BrowserAuthErrorCodes.superseded);
      check(await authorize()).isNull();
    });

    test('a callback for another sign-in is refused before its code is '
        'redeemed', () async {
      browser.answer = (url, redirect) => BrowserAuthResult(
        outcome: BrowserAuthOutcome.success,
        callbackUri: redirect.replace(
          queryParameters: {'code': 'stolen', 'state': 'not-ours'},
        ),
      );
      check(await failureOf(authorize()))
          .equals(BrowserSignInFailure.stateMismatch);
      check(idp.tokenRequests).isEmpty();
    });

    test('a Google client ID that is not one cannot sign in', () async {
      check(
        await failureOf(
          authorize(
            config: const BrowserSignInConfig(
              provider: 'google',
              clientId: 'not-a-google-client',
            ),
          ),
        ),
      ).equals(BrowserSignInFailure.invalidClientId);
      check(browser.opened).isEmpty();
    });

    test('no system browser', () async {
      browser.supported = false;
      check(await failureOf(authorize()))
          .equals(BrowserSignInFailure.browserUnavailable);
    });

    test('a server without the provider', () async {
      openWebUi.answers.remove('/oauth/oidc/login');
      check(await failureOf(authorize()))
          .equals(BrowserSignInFailure.probeNotFound);
    });

    test('a reverse proxy answering for Open WebUI', () async {
      openWebUi.answers['/oauth/oidc/login'] = (_) => ResponseBody.fromString(
        '<html>Sign in to the proxy</html>',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/html'],
        },
      );
      check(await failureOf(authorize()))
          .equals(BrowserSignInFailure.proxySignInRequired);
    });

    test(
      'an identity provider discovery cannot find asks for its issuer',
      () async {
        openWebUi.answers['/oauth/oidc/login'] = (_) =>
            _loginRedirect(authorize: 'https://elsewhere.example/authorize');
        check(await failureOf(authorize()))
            .equals(BrowserSignInFailure.discoveryNotFound);
        check(browser.opened).isEmpty();
      },
    );
  });

  group('the exchange', () {
    Future<BrowserSignInAnswer> exchange() =>
        service.exchange(api: api, provider: 'oidc', accessToken: 'idp-access');

    test('answers with a session', () async {
      // A session it must not send.
      api.updateAuthToken('session-jwt');
      final answer = await exchange();
      check(answer)
          .isA<BrowserSignInSessionToken>()
          .has((a) => a.token, 'token')
          .equals(_owuiToken);
      final request = openWebUi.requests.single;
      check(request.data)
          .isA<Map<String, dynamic>>()['token']
          .equals('idp-access');
      check(request.headers.containsKey('Authorization')).isFalse();
    });

    test('answers with a second step', () async {
      exchangeAnswer = () => _json(200, {
        'next_step': 'verify',
        'challenge_token': 'challenge',
        'expires_in': 300,
      });
      final answer = await exchange();
      check(answer)
          .isA<BrowserSignInSecondStep>()
          .has((a) => a.challenge.challengeToken, 'challengeToken')
          .equals('challenge');
    });

    test('an account awaiting approval', () async {
      exchangeAnswer = () => _json(200, {'next_step': 'pending'});
      check(await failureOf(exchange()))
          .equals(BrowserSignInFailure.accountPendingApproval);
    });

    for (final (status, detail, failure) in [
      (
        403,
        'Token exchange is disabled',
        BrowserSignInFailure.exchangeDisabled,
      ),
      (
        403,
        'User not found. Please sign in via the web interface first.',
        BrowserSignInFailure.userNotFound,
      ),
      (
        403,
        'You do not have permission to access this resource.',
        BrowserSignInFailure.accessProhibited,
      ),
      (
        404,
        "Provider 'oidc' is not configured",
        BrowserSignInFailure.providerNotConfigured,
      ),
      (404, 'Not Found', BrowserSignInFailure.serverTooOld),
      (
        400,
        'Unable to determine which client the token was issued to',
        BrowserSignInFailure.cannotDetermineClient,
      ),
      (
        400,
        'Token missing required email claim',
        BrowserSignInFailure.missingClaims,
      ),
      (
        400,
        'Invalid token or unable to validate with provider',
        BrowserSignInFailure.tokenRejectedByServer,
      ),
      (
        409,
        'Authentication changed. Please sign in again.',
        BrowserSignInFailure.authenticationChanged,
      ),
      (429, 'API rate limit exceeded', BrowserSignInFailure.rateLimited),
      (502, 'Bad Gateway', BrowserSignInFailure.serverError),
    ]) {
      test('refused with $status "$detail"', () async {
        exchangeAnswer = () => _json(status, {'detail': detail});
        check(await failureOf(exchange())).equals(failure);
      });
    }

    test('a proxy page refusing it', () async {
      exchangeAnswer = () => ResponseBody.fromString(
        '<html>Forbidden</html>',
        403,
        headers: {
          Headers.contentTypeHeader: ['text/html'],
        },
      );
      check(await failureOf(exchange()))
          .equals(BrowserSignInFailure.proxySignInRequired);

      // Or JSON of its own.
      exchangeAnswer = () => _json(403, {'error': 'forbidden'});
      check(await failureOf(exchange()))
          .equals(BrowserSignInFailure.proxySignInRequired);
    });
  });

  group('renewing', () {
    late _Storage storage;

    void saves(Future<bool> Function() answer) => when(
      () => storage.replaceBrowserSignInSessionIfCurrent(
        'account-a',
        expected: any(named: 'expected'),
        next: any(named: 'next'),
      ),
    ).thenAnswer((_) => answer());

    setUp(() {
      storage = _Storage();
      when(() => storage.browserSignInSessionFor('account-a'))
          .thenAnswer((_) async => _session());
      when(() => storage.getOpenWebUiRegistryStrict())
          .thenAnswer((_) async => _registry());
      saves(() async => true);
    });

    Future<BrowserSignInRenewal> renew() =>
        service.renew(accountId: 'account-a', api: api, storage: storage);

    test('saves the rotated refresh token before it is used, then trades '
        'the new access token', () async {
      idp.refreshTokenIssued = 'rotated-refresh';
      var savedBeforeExchange = false;
      saves(() async {
        savedBeforeExchange = openWebUi.requests.isEmpty;
        return true;
      });

      final renewal = await renew();

      check(savedBeforeExchange).isTrue();
      check(renewal.token).equals(_owuiToken);
      check(renewal.session.refreshToken).equals('rotated-refresh');
      final saved = verify(
        () => storage.replaceBrowserSignInSessionIfCurrent(
          'account-a',
          expected: captureAny(named: 'expected'),
          next: captureAny(named: 'next'),
        ),
      ).captured;
      check(saved[0]).equals(_session());
      check(saved[1]).equals(_session(refreshToken: 'rotated-refresh'));
      final refresh = idp.tokenRequests.single.bodyFields;
      check(refresh)
        ..['grant_type'].equals('refresh_token')
        ..['refresh_token'].equals('saved-refresh')
        ..['client_id'].equals('conduit');
    });

    test('a refresh token that did not rotate is not written again', () async {
      idp.refreshTokenIssued = 'saved-refresh';
      final renewal = await renew();
      check(renewal.session).equals(_session());
      verifyNever(
        () => storage.replaceBrowserSignInSessionIfCurrent(
          any(),
          expected: any(named: 'expected'),
          next: any(named: 'next'),
        ),
      );
    });

    test('a rotated refresh token that cannot be saved is saved before the '
        'next refresh, which sends it rather than the spent one', () async {
      idp.refreshTokenIssued = 'rotated-refresh';
      saves(() async => throw StateError('keychain locked'));
      await check(renew()).throws<StateError>();

      saves(() async => true);
      final renewal = await renew();

      check(renewal.session.refreshToken).equals('rotated-refresh');
      check(
        idp.tokenRequests.map((request) => request.bodyFields['refresh_token']),
      ).deepEquals(['saved-refresh', 'rotated-refresh']);
      final saved = verify(
        () => storage.replaceBrowserSignInSessionIfCurrent(
          'account-a',
          expected: captureAny(named: 'expected'),
          next: captureAny(named: 'next'),
        ),
      ).captured;
      check(saved.sublist(saved.length - 2)).deepEquals([
        _session(),
        _session(refreshToken: 'rotated-refresh'),
      ]);
    });

    test('a rotation that could not be saved is revoked with the session '
        'that spent it', () async {
      idp.refreshTokenIssued = 'rotated-refresh';
      saves(() async => throw StateError('keychain locked'));
      await check(renew()).throws<StateError>();
      when(
        () => storage.browserSignInSessionsForRevocation(),
      ).thenAnswer((_) async => const []);

      await service.revokeEnded([
        (session: _session(), route: api.serverConfig),
      ], storage: storage);

      check(
        idp.requests
            .where((request) => request.url.toString() == _revocation)
            .map((request) => request.bodyFields['token']),
      ).unorderedEquals(['saved-refresh', 'rotated-refresh']);
    });

    test('a rotation that could not be saved goes with the session that '
        'spent it, as a merge moves it to another account', () async {
      idp.refreshTokenIssued = 'rotated-refresh';
      saves(() async => throw StateError('keychain locked'));
      await check(renew()).throws<StateError>();
      when(
        () => storage.browserSignInSessionFor('account-b'),
      ).thenAnswer((_) async => _session());
      when(
        () => storage.getOpenWebUiRegistryStrict(),
      ).thenAnswer((_) async => _registry(accountId: 'account-b'));
      var refreshesBeforeSave = -1;
      when(
        () => storage.replaceBrowserSignInSessionIfCurrent(
          'account-b',
          expected: any(named: 'expected'),
          next: any(named: 'next'),
        ),
      ).thenAnswer((_) async {
        refreshesBeforeSave = idp.tokenRequests.length;
        return true;
      });

      final renewal = await service.renew(
        accountId: 'account-b',
        api: api,
        storage: storage,
      );

      check(renewal.session.refreshToken).equals('rotated-refresh');
      check(
        idp.tokenRequests.map((request) => request.bodyFields['refresh_token']),
      ).deepEquals(['saved-refresh', 'rotated-refresh']);
      // Saved under account-b before it is sent.
      check(refreshesBeforeSave).equals(1);
      final saved = verify(
        () => storage.replaceBrowserSignInSessionIfCurrent(
          'account-b',
          expected: captureAny(named: 'expected'),
          next: captureAny(named: 'next'),
        ),
      ).captured;
      check(saved).deepEquals([
        _session(),
        _session(refreshToken: 'rotated-refresh'),
      ]);
    });

    test('a rotation that could not be saved stays for its session when a '
        'revocation is called off', () async {
      idp.refreshTokenIssued = 'rotated-refresh';
      saves(() async => throw StateError('keychain locked'));
      await check(renew()).throws<StateError>();
      when(
        () => storage.browserSignInSessionsForRevocation(),
      ).thenAnswer((_) async => const []);

      check(
        await service.revokeEnded(
          [(session: _session(), route: api.serverConfig)],
          storage: storage,
          stillWanted: () => false,
        ),
      ).isFalse();

      saves(() async => true);
      await renew();
      check(
        idp.tokenRequests.map((request) => request.bodyFields['refresh_token']),
      ).deepEquals(['saved-refresh', 'rotated-refresh']);
    });

    // Another provider's document, even one whose issuer reads as this one
    // with its discovery suffix.
    for (final issuer in [
      'https://other-id.example',
      '$_issuer/.well-known/openid-configuration',
    ]) {
      test('a rotation that could not be saved is not taken up by a session '
          'of $issuer with the same refresh token', () async {
        idp.refreshTokenIssued = 'rotated-refresh';
        saves(() async => throw StateError('keychain locked'));
        await check(renew()).throws<StateError>();
        final elsewhere = BrowserSignInSession(
          serverId: 'server-1',
          provider: 'oidc',
          clientId: 'conduit',
          issuer: issuer,
          tokenEndpoint: _tokenEndpoint,
          refreshToken: 'saved-refresh',
          owuiUserId: 'user-a',
        );
        when(
          () => storage.browserSignInSessionFor('account-b'),
        ).thenAnswer((_) async => elsewhere);
        when(
          () => storage.getOpenWebUiRegistryStrict(),
        ).thenAnswer((_) async => _registry(accountId: 'account-b'));
        when(
          () => storage.replaceBrowserSignInSessionIfCurrent(
            'account-b',
            expected: any(named: 'expected'),
            next: any(named: 'next'),
          ),
        ).thenAnswer((_) async => true);

        await service.renew(accountId: 'account-b', api: api, storage: storage);

        check(
          idp.tokenRequests.map((request) => request.bodyFields['refresh_token']),
        ).deepEquals(['saved-refresh', 'saved-refresh']);
      });
    }

    test('two callers at once share one refresh', () async {
      final release = Completer<void>();
      idp.onRefresh = () => release.future;
      final first = renew();
      final second = renew();
      release.complete();
      final results = await Future.wait([first, second]);
      check(results[0].token).equals(results[1].token);
      check(idp.tokenRequests.length).equals(1);
    });

    test('a session something else replaced meanwhile stops the renewal '
        'before the exchange, and the rotated refresh token is revoked', () async {
      idp.refreshTokenIssued = 'rotated-refresh';
      saves(() async => false);
      when(
        () => storage.browserSignInSessionsForRevocation(),
      ).thenAnswer((_) async => const []);
      check(await failureOf(renew()))
          .equals(BrowserSignInFailure.accountChanged);
      check(openWebUi.requests).isEmpty();
      await pumpEventQueue();
      final revoked = idp.requests.where(
        (request) => request.url.toString() == _revocation,
      );
      check(
        revoked.single.bodyFields['token'],
      ).equals('rotated-refresh');
    });

    test('a rotated refresh token is kept from revocation while a session '
        'of the same grant is stored', () async {
      idp.refreshTokenIssued = 'rotated-refresh';
      saves(() async => false);
      // A new sign-in of the same user replaced the session meanwhile.
      when(() => storage.browserSignInSessionsForRevocation()).thenAnswer(
        (_) async => [
          (accountId: 'account-a', session: _session(refreshToken: 'newer')),
        ],
      );
      check(await failureOf(renew()))
          .equals(BrowserSignInFailure.accountChanged);
      await pumpEventQueue();
      check(
        idp.requests.where((r) => r.url.toString() == _revocation),
      ).isEmpty();
    });

    test('an account without a session', () async {
      when(() => storage.browserSignInSessionFor('account-a'))
          .thenAnswer((_) async => null);
      check(await failureOf(renew()))
          .equals(BrowserSignInFailure.refreshExpired);
      check(idp.requests).isEmpty();
    });

    test('settings changed since the account signed in', () async {
      when(() => storage.getOpenWebUiRegistryStrict()).thenAnswer(
        (_) async => _registry(
          config: const BrowserSignInConfig(
            provider: 'oidc',
            clientId: 'another-client',
          ),
        ),
      );
      check(await failureOf(renew()))
          .equals(BrowserSignInFailure.configMismatch);
      check(idp.requests).isEmpty();
    });

    test('a refresh token the provider no longer accepts', () async {
      idp.tokenError = {'error': 'invalid_grant'};
      final failure = await failureOf(renew());
      check(failure).equals(BrowserSignInFailure.refreshExpired);
      check(failure.isTerminal).isTrue();
    });

    test('an unreachable provider keeps the session', () async {
      idp.unreachable = true;
      final failure = await failureOf(renew());
      check(failure).equals(BrowserSignInFailure.network);
      check(failure.isTransient).isTrue();
    });

    for (final (name, answer) in [
      (
        'a firewall page',
        () => http.Response(
          '<html>Checking your browser</html>',
          403,
          headers: {'content-type': 'text/html'},
        ),
      ),
      (
        'a redirect to a maintenance page',
        () => http.Response(
          '',
          302,
          headers: {'location': 'https://status.example.com'},
        ),
      ),
      ('a request timeout', () => http.Response('', 408)),
      (
        'a page not found while it upgrades',
        () => http.Response(
          'Not Found',
          404,
          headers: {'content-type': 'text/plain'},
        ),
      ),
    ]) {
      test('$name from the provider keeps the session', () async {
        idp.tokenAnswer = answer;
        final failure = await failureOf(renew());
        check(failure.isTransient).isTrue();
        check(openWebUi.requests).isEmpty();
      });
    }

    test('a client the provider refuses ends it', () async {
      idp.tokenError = {'error': 'invalid_client'};
      final failure = await failureOf(renew());
      check(failure).equals(BrowserSignInFailure.clientRejected);
      check(failure.isTerminal).isTrue();
    });

    for (final (name, answer) in [
      (
        'a proxy page not found',
        () => ResponseBody.fromString(
          '404 page not found',
          404,
          headers: {
            Headers.contentTypeHeader: ['text/plain'],
          },
        ),
      ),
      ('a bare not found', () => _json(404, {'detail': 'Not Found'})),
    ]) {
      test('$name from Open WebUI keeps the session', () async {
        exchangeAnswer = answer;
        final failure = await failureOf(renew());
        check(failure.isTransient).isTrue();
      });
    }

    test('a provider Open WebUI no longer has ends it', () async {
      exchangeAnswer = () =>
          _json(404, {'detail': "Provider 'oidc' is not configured"});
      final failure = await failureOf(renew());
      check(failure).equals(BrowserSignInFailure.providerNotConfigured);
      check(failure.isTerminal).isTrue();
    });

    test('a hold waits for a renewal in flight to save its rotated refresh '
        'token', () async {
      idp.refreshTokenIssued = 'rotated-refresh';
      final release = Completer<void>();
      idp.onRefresh = () => release.future;
      final renewal = renew();
      var held = false;
      final hold = service.holdRenewals(['account-a'], () async {
        held = true;
        // By now the rotated one is saved.
        verify(
          () => storage.replaceBrowserSignInSessionIfCurrent(
            'account-a',
            expected: any(named: 'expected'),
            next: any(named: 'next'),
          ),
        ).called(1);
      });
      await pumpEventQueue();
      check(held).isFalse();

      release.complete();
      await renewal;
      await hold;
      check(held).isTrue();
    });

    test('a renewal asked for during a hold waits, then finds what the hold '
        'left', () async {
      final holding = Completer<void>();
      final hold = service.holdRenewals(['account-a'], () => holding.future);
      await pumpEventQueue();
      final renewal = renew();
      await pumpEventQueue();
      // Nothing is refreshed while the hold lasts.
      check(idp.tokenRequests).isEmpty();

      // The hold ended the session: the account was signed out of.
      when(() => storage.browserSignInSessionFor('account-a'))
          .thenAnswer((_) async => null);
      holding.complete();
      await hold;
      final failure = await failureOf(renewal);
      check(failure).equals(BrowserSignInFailure.accountChanged);
      check(failure.isSilent).isTrue();
      check(idp.tokenRequests).isEmpty();
    });

    test('a renewal after a hold that kept the session goes ahead', () async {
      final holding = Completer<void>();
      final hold = service.holdRenewals(['account-a'], () => holding.future);
      final renewal = renew();
      holding.complete();
      await hold;
      check((await renewal).token).equals(_owuiToken);
    });

    test('two holds overlapping, the later one bounded and let go first: a '
        'renewal still waits for the earlier one', () async {
      final first = await service.holdRenewalsOf(['account-a']);
      final second = await service.holdRenewalsOf(
        ['account-a'],
        waitLimit: Duration.zero,
      );
      second();
      final renewal = renew();
      await pumpEventQueue();
      check(idp.tokenRequests).isEmpty();

      first();
      check((await renewal).token).equals(_owuiToken);
    });

    test('a renewal queued behind one hold waits for a hold taken meanwhile '
        'too, and that hold does not wait for it', () async {
      final first = await service.holdRenewalsOf(['account-a']);
      final renewal = renew();
      await pumpEventQueue();
      final taking = service.holdRenewalsOf(['account-a']);
      first();
      final second = await taking;
      await pumpEventQueue();
      check(idp.tokenRequests).isEmpty();

      second();
      check((await renewal).token).equals(_owuiToken);
    });

    test('holds of other accounts are no wait', () async {
      final holding = Completer<void>();
      final hold = service.holdRenewals(['account-b'], () => holding.future);
      check((await renew()).token).equals(_owuiToken);
      holding.complete();
      await hold;
    });

    test('a hold is released when its action fails', () async {
      await check(
        service.holdRenewals(['account-a'], () async => throw StateError('x')),
      ).throws<StateError>();
      check((await renew()).token).equals(_owuiToken);
    });

    test('a second step cannot be taken without the user', () async {
      exchangeAnswer = () =>
          _json(200, {'next_step': 'verify', 'challenge_token': 'challenge'});
      final failure = await failureOf(renew());
      check(failure).equals(BrowserSignInFailure.twoStepRequired);
      check(failure.isTerminal).isTrue();
      check(failure.renewalErrorMessage).equals('twoStepVerificationRequired');
    });
  });

  group('the Test button', () {
    test('finds the provider, and an exchange that checks tokens', () async {
      exchangeAnswer = () => _json(400, {
        'detail': 'Invalid token or unable to validate with provider',
      });
      final diagnosis = await service.diagnose(api: api, config: _config);
      check(diagnosis.issuer).equals(_issuer);
      check(diagnosis.ready).isTrue();
      check(browser.opened).isEmpty();
    });

    // A working exchange refuses the token Test makes up; something that
    // takes it is no exchange a sign-in can use.
    for (final (name, answer, failure) in [
      (
        'an exchange that is off',
        () => _json(403, {'detail': 'Token exchange is disabled'}),
        BrowserSignInFailure.exchangeDisabled,
      ),
      (
        'something that takes a token no provider issued',
        () => _json(200, {'ok': true}),
        BrowserSignInFailure.failed,
      ),
    ]) {
      test(name, () async {
        exchangeAnswer = answer;
        final diagnosis = await service.diagnose(api: api, config: _config);
        check(diagnosis.exchangeFailure).equals(failure);
        check(diagnosis.ready).isFalse();
      });
    }

    test('an exchange that only trusts listed clients, with a provider '
        'that cannot say which client a token was issued to', () async {
      exchangeAnswer = () => _json(400, {
        'detail': 'Unable to determine which client the token was issued to',
      });
      final diagnosis = await service.diagnose(api: api, config: _config);
      check(diagnosis.exchangeFailure)
          .equals(BrowserSignInFailure.cannotDetermineClient);
    });

    test('an exchange that only trusts listed clients, with a provider that '
        'can say, is not called broken by the token Test made up', () async {
      // Introspected, a token no provider issued is inactive, which Open
      // WebUI answers as it answers a provider it cannot ask.
      idp.introspects = true;
      exchangeAnswer = () => _json(400, {
        'detail': 'Unable to determine which client the token was issued to',
      });
      final diagnosis = await service.diagnose(api: api, config: _config);
      check(diagnosis.exchangeFailure).isNull();
      check(diagnosis.ready).isTrue();
    });

    test('a provider that cannot be reached', () async {
      idp.unreachable = true;
      exchangeAnswer = () => _json(400, {
        'detail': 'Invalid token or unable to validate with provider',
      });
      final diagnosis = await service.diagnose(api: api, config: _config);
      check(diagnosis.issuer).isNull();
      check(diagnosis.discoveryFailure).equals(BrowserSignInFailure.network);
    });
  });

  test('the Test button asks the exchange while it looks for the provider',
      () async {
    final discoveryAnswered = Completer<void>();
    var exchangeAskedFirst = false;
    // The provider answers only once the exchange has been asked.
    idp.answerAfter = discoveryAnswered.future;
    exchangeAnswer = () {
      exchangeAskedFirst = !discoveryAnswered.isCompleted;
      discoveryAnswered.complete();
      return _json(400, {
        'detail': 'Invalid token or unable to validate with provider',
      });
    };
    final diagnosis = await service.diagnose(api: api, config: _config);
    check(exchangeAskedFirst).isTrue();
    check(diagnosis.ready).isTrue();
  });

  group('revoking what this device no longer keeps', () {
    late _Storage storage;

    setUp(() {
      storage = _Storage();
    });

    List<BrowserSessionRevocation> ended(BrowserSignInSession session) => [
      (session: session, route: null),
    ];

    Iterable<String> revokedTokens() => idp.requests
        .where((request) => request.url.toString() == _revocation)
        .map((request) => request.bodyFields['token']!);

    test('revokes a session nothing stored shares a grant with', () async {
      when(() => storage.browserSignInSessionsForRevocation()).thenAnswer(
        (_) async => [
          // Another user of the same client.
          (
            accountId: 'account-b',
            session: _session(refreshToken: 'other').copyWith(
              serverId: 'server-2',
            ),
          ),
        ],
      );
      await service.revokeEnded(ended(_session()), storage: storage);
      check(revokedTokens()).deepEquals(['saved-refresh']);
    });

    test('keeps one whose user still has a session of the same client, by '
        'the provider\'s user', () async {
      final mine = _subjectSession('idp-user', refreshToken: 'dropped');
      when(() => storage.browserSignInSessionsForRevocation()).thenAnswer(
        (_) async => [
          // Another server's account, the same person at the provider.
          (
            accountId: 'account-b',
            session: _subjectSession(
              'idp-user',
              refreshToken: 'live',
              serverId: 'server-2',
              owuiUserId: 'user-z',
            ),
          ),
        ],
      );
      await service.revokeEnded(ended(mine), storage: storage);
      check(revokedTokens()).isEmpty();
    });

    test('keeps one whose Open WebUI user still has a session there, when the '
        'provider\'s user is not known', () async {
      when(() => storage.browserSignInSessionsForRevocation()).thenAnswer(
        (_) async => [
          (accountId: 'account-a', session: _session(refreshToken: 'live')),
        ],
      );
      await service.revokeEnded(ended(_session()), storage: storage);
      check(revokedTokens()).isEmpty();
    });

    test('revokes nothing when what is stored cannot be read', () async {
      when(
        () => storage.browserSignInSessionsForRevocation(),
      ).thenThrow(StateError('keychain locked'));
      await service.revokeEnded(ended(_session()), storage: storage);
      check(idp.requests).isEmpty();
    });
  });

  group('revoking', () {
    test('sends the refresh token to the revocation endpoint', () async {
      await service.revokeBestEffort(_session());
      final request = idp.requests.single;
      check(request.url.toString()).equals(_revocation);
      check(request.bodyFields)
        ..['token'].equals('saved-refresh')
        ..['token_type_hint'].equals('refresh_token')
        ..['client_id'].equals('conduit');
    });

    test('never throws', () async {
      idp.unreachable = true;
      await service.revokeBestEffort(_session());
    });

    test('a provider without a revocation endpoint is not asked', () async {
      await service.revokeBestEffort(
        const BrowserSignInSession(
          serverId: 'server-1',
          provider: 'oidc',
          clientId: 'conduit',
          issuer: _issuer,
          tokenEndpoint: _tokenEndpoint,
          refreshToken: 'saved-refresh',
          owuiUserId: 'user-a',
        ),
      );
      check(idp.requests).isEmpty();
    });
  });

  group('renewal ahead of expiry', () {
    String token(Map<String, Object?> claims) {
      final payload = base64Url
          .encode(utf8.encode(jsonEncode(claims)))
          .replaceAll('=', '');
      return 'eyJhbGciOiJIUzI1NiJ9.$payload.sig';
    }

    final now = DateTime.utc(2026, 10, 21, 12);
    final seconds = now.millisecondsSinceEpoch ~/ 1000;

    test('within ten minutes of expiry', () {
      check(browserSessionNeedsRenewal(token({'exp': seconds + 300}), now: now))
          .isTrue();
      check(
        browserSessionNeedsRenewal(token({'exp': seconds + 3600}), now: now),
      ).isFalse();
    });

    test('within the last tenth of its lifetime', () {
      check(
        browserSessionNeedsRenewal(
          token({'iat': seconds - 86400 * 9, 'exp': seconds + 43200}),
          now: now,
        ),
      ).isTrue();
      check(
        browserSessionNeedsRenewal(
          token({'iat': seconds - 3600, 'exp': seconds + 86400}),
          now: now,
        ),
      ).isFalse();
    });

    test('a session that never expires', () {
      check(browserSessionNeedsRenewal(token({'id': 'user-a'}), now: now))
          .isFalse();
      check(browserSessionNeedsRenewal('not-a-jwt', now: now)).isFalse();
      check(browserSessionExpired(token({'id': 'user-a'}), now: now)).isFalse();
    });

    test('a session that already expired', () {
      check(browserSessionExpired(token({'exp': seconds - 1}), now: now))
          .isTrue();
      check(browserSessionExpired(token({'exp': seconds + 60}), now: now))
          .isFalse();
    });
  });

  test('settings put another way are the same settings', () {
    const found = BrowserSignInConfig(provider: 'oidc', clientId: 'conduit');
    const typed = BrowserSignInConfig(
      provider: 'oidc',
      clientId: 'conduit',
      issuer: 'https://id.example.com/realms/main',
    );
    check(browserSignInConfigsMatch(found, found)).isTrue();
    check(
      browserSignInConfigsMatch(
        typed,
        const BrowserSignInConfig(
          provider: 'oidc',
          clientId: 'conduit',
          issuer: 'https://ID.example.com:443/realms/main/',
        ),
      ),
    ).isTrue();
    check(browserSignInConfigsMatch(found, typed)).isFalse();
    check(browserSignInConfigsMatch(found, null)).isFalse();
    check(
      browserSignInConfigsMatch(
        found,
        const BrowserSignInConfig(provider: 'oidc', clientId: 'other'),
      ),
    ).isFalse();
  });

  test('only OIDC, Microsoft and Google sign in through the browser', () {
    const providers = OAuthProviders(
      google: 'Google',
      github: 'GitHub',
      oidc: 'Company SSO',
      feishu: 'Feishu',
    );
    check(browserSignInEligibleProviders(providers))
        .deepEquals(['google', 'oidc']);
    check(browserSignInServerSupported('0.7.2')).isFalse();
    check(browserSignInServerSupported('0.8.0')).isTrue();
    check(browserSignInServerSupported(null)).isTrue();
  });

  test('a server being added takes its first eligible provider, and the '
      'suggested client ID when none is typed', () {
    final browser = _Browser((_, _) => throw UnimplementedError());
    const server = BackendConfig(
      version: '0.13.2',
      oauthProviders: OAuthProviders(github: 'GitHub', oidc: 'Company SSO'),
    );

    check(
      browserSignInConfigForNewServer(port: browser, backendConfig: server),
    ).equals(const BrowserSignInConfig(provider: 'oidc', clientId: 'conduit'));
    check(
      browserSignInConfigForNewServer(
        port: browser,
        backendConfig: server,
        clientId: ' conduit-app ',
      ),
    ).equals(
      const BrowserSignInConfig(provider: 'oidc', clientId: 'conduit-app'),
    );
    // Nothing it can set up: no eligible provider, too old, or no browser.
    check(
      browserSignInConfigForNewServer(
        port: browser,
        backendConfig: const BackendConfig(
          oauthProviders: OAuthProviders(github: 'GitHub'),
        ),
      ),
    ).isNull();
    check(
      browserSignInConfigForNewServer(
        port: browser,
        backendConfig: const BackendConfig(
          version: '0.7.2',
          oauthProviders: OAuthProviders(oidc: 'Company SSO'),
        ),
      ),
    ).isNull();
    browser.supported = false;
    check(
      browserSignInConfigForNewServer(port: browser, backendConfig: server),
    ).isNull();
  });

  test('every failure is exactly one of silent, transient or terminal', () {
    for (final failure in BrowserSignInFailure.values) {
      final kinds = [
        failure.isSilent,
        failure.isTransient,
        failure.isTerminal,
      ].where((kind) => kind);
      check(because: failure.name, kinds.length).equals(1);
    }
    check(BrowserSignInFailure.proxySignInRequired.isTransient).isTrue();
    check(BrowserSignInFailure.userMismatch.isTerminal).isTrue();
    check(BrowserSignInFailure.configMismatch.isTerminal).isTrue();
  });
}
