import 'dart:typed_data';
import 'dart:io';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_probe.dart';
import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// What [future] failed with, which must be a [T].
Future<T> _thrown<T extends Object>(Future<Object?> future) async {
  try {
    await future;
  } on T catch (error) {
    return error;
  }
  fail('Expected a $T.');
}

void main() {
  const server = LibreChatServer(baseUrl: 'https://chat.example.com');
  late FakeLibreChatServer fake;
  late LibreChatAuthService auth;

  setUp(() {
    fake = FakeLibreChatServer();
    auth = LibreChatAuthService(server, adapter: fake);
  });
  tearDown(() => auth.close());

  group('sign-in', () {
    test('returns the token, the user and the refresh cookie', () async {
      fake.addUser();
      final result = await auth.signIn(
        email: ' dev@example.com ',
        password: 'devpassword',
      );
      final session = (result as LibreChatSignedIn).session;
      check(session.user.email).equals('dev@example.com');
      check(session.user.role).equals('USER');
      check(session.cookies.value('refreshToken')).isNotNull();
      check(session.cookies.value('token_provider')).equals('librechat');
      check(session.accessTokenExpiry).isNotNull();

      final request = fake.requests.single;
      // A native client has no origin; one that sends a foreign one is
      // refused as cross-site.
      check(request.header('origin')).isNull();
      check(FakeLibreChatServer.looksLikeBrowser(request.header('user-agent')))
          .isTrue();
      check(request.header('authorization')).isNull();
    });

    test('passes on what the server says about a wrong password', () async {
      fake.addUser();
      final error = await _thrown<LibreChatApiException>(
        auth.signIn(email: 'dev@example.com', password: 'nope'),
      );
      check(error.message).equals('Incorrect password.');
    });

    test('two-step verification with a code or a backup code', () async {
      fake.addUser(totpCode: '123456', backupCodes: ['backup-1']);
      final first = await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      );
      final tempToken = (first as LibreChatTwoFactorRequired).tempToken;
      await check(auth.verifyTwoFactor(tempToken: tempToken, code: '000000'))
          .throws<LibreChatApiException>();
      final session = await auth.verifyTwoFactor(
        tempToken: tempToken,
        code: '123 456',
      );
      check(session.cookies.hasRefreshToken).isTrue();

      final second = await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      );
      final backup = await auth.verifyTwoFactor(
        tempToken: (second as LibreChatTwoFactorRequired).tempToken,
        backupCode: ' backup-1 ',
      );
      check(backup.user.email).equals('dev@example.com');
      check(fake.requests.last.data).isA<Map<Object?, Object?>>().deepEquals({
        'tempToken': second.tempToken,
        'backupCode': 'backup-1',
      });
    });
  });

  group('at an http address that leads to https,', () {
    final now = DateTime.now();
    final session = LibreChatSession(
      accessToken: 'synthetic-token',
      user: const LibreChatUser(id: 'u1'),
      cookies: const LibreChatCookies().apply([
        'refreshToken=synthetic-refresh; Max-Age=3600',
      ], now: now),
    );
    for (final (from, to) in [
      ('http://chat.example/team', 'https://chat.example/team'),
      ('http://chat.example:3080', 'https://chat.example:3443'),
    ]) {
      (LibreChatAuthService, _SendsOnToHttps) at() {
        final network = _SendsOnToHttps(null, null, Uri.parse(to).port);
        final auth = LibreChatAuthService(
          LibreChatServer(
            baseUrl: from,
            customHeaders: const {'X-Gate': 'synthetic'},
          ),
          adapter: network,
        );
        addTearDown(auth.close);
        return (auth, network);
      }

      void nothingSent(_SendsOnToHttps network, String path) {
        check(network.asked).deepEquals(['GET $from$path']);
        final names = network.headers.single.keys.map((it) => it.toLowerCase());
        for (final own in ['cookie', 'authorization', 'x-gate']) {
          check(names).not((it) => it.contains(own));
        }
      }

      test('$from: a password and a code stay here, and it says where they '
          'can be used', () async {
        for (final (path, send)
            in <(String, Future<Object?> Function(LibreChatAuthService))>[
              (
                '/api/auth/login',
                (auth) => auth.signIn(email: 'ada', password: 'synthetic'),
              ),
              (
                '/api/auth/2fa/verify-temp',
                (auth) =>
                    auth.verifyTwoFactor(tempToken: 'temp', code: '123456'),
              ),
              // What single sign-on left.
              (
                '/api/auth/refresh',
                (auth) => auth.sessionFromCookies(session.cookies),
              ),
            ]) {
          final (auth, network) = at();
          final error = await _thrown<LibreChatSignInNeedsHttps>(send(auth));
          check(error.address).equals(to);
          check(error.message).contains(to);
          nothingSent(network, path);
        }
      });

      test('$from: a session is kept, with what would renew it or end '
          'it', () async {
        final (renewing, asked) = at();
        final error = await _thrown<LibreChatApiException>(
          renewing.renew(session),
        );
        check(error).not((it) => it.isA<LibreChatSessionExpiredException>());
        check(error.needsHttps).isTrue();
        nothingSent(asked, '/api/auth/refresh');

        final (ending, askedToo) = at();
        await ending.signOut(session);
        nothingSent(askedToo, '/api/auth/logout');
      });
    }

    test('one that gives no answer is sent nothing either', () async {
      final network = _SendsOnToHttps()..silent = true;
      final auth = LibreChatAuthService(
        const LibreChatServer(baseUrl: 'http://chat.example'),
        adapter: network,
      );
      addTearDown(auth.close);
      for (final send in [
        () => auth.signIn(email: 'ada', password: 'synthetic'),
        () => auth.renew(session),
      ]) {
        final error = await _thrown<LibreChatApiException>(send());
        check(error.reason).equals(AnswerErrorCode.unreachable);
      }
      check(network.asked).every((it) => it.startsWith('GET '));
    });

    test('a server that answers at http is signed in to there', () async {
      fake.addUser();
      final auth = LibreChatAuthService(
        const LibreChatServer(baseUrl: 'http://chat.example:3080'),
        adapter: fake,
      );
      addTearDown(auth.close);
      final signedIn = (await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      ) as LibreChatSignedIn).session;
      await auth.renew(signedIn);
      check([for (final request in fake.requests) request.method])
          .deepEquals(['GET', 'POST', 'GET', 'POST']);
    });
  });

  group('renewal', () {
    test('rotates the refresh cookie and keeps the user', () async {
      fake.addUser();
      final signedIn = (await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      ) as LibreChatSignedIn).session;
      final renewed = await auth.renew(signedIn);
      check(renewed.accessToken).not((it) => it.equals(signedIn.accessToken));
      check(renewed.cookies.value('refreshToken'))
          .not((it) => it.equals(signedIn.cookies.value('refreshToken')));
      check(renewed.user).equals(signedIn.user);
      // The rotated-out cookie is dead, as on the real server.
      await check(auth.renew(signedIn))
          .throws<LibreChatSessionExpiredException>();
    });

    test('a session without a refresh cookie is over', () async {
      fake.addUser();
      final signedIn = (await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      ) as LibreChatSignedIn).session;
      final cookieless = signedIn.copyWith(
        cookies: signedIn.cookies.apply([
          'refreshToken=; Max-Age=0',
        ], now: DateTime.now()),
      );
      await check(auth.renew(cookieless))
          .throws<LibreChatSessionExpiredException>();
    });

    test('LibreChat\'s plain-text 200 is a failed renewal', () async {
      fake.on(
        'POST',
        '/api/auth/refresh',
        (request, match) =>
            FakeLibreChatResponse.text('Refresh token not provided'),
      );
      fake.addUser();
      final signedIn = (await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      ) as LibreChatSignedIn).session;
      await check(auth.renew(signedIn))
          .throws<LibreChatSessionExpiredException>();
    });

    for (final (name, response) in [
      (
        'a proxy\'s sign-in page',
        () => FakeLibreChatResponse.text(
          '<html><body>Sign in to the network</body></html>',
        ),
      ),
      (
        'a reply without a token',
        () => FakeLibreChatResponse.json({'message': 'ok'}),
      ),
    ]) {
      test('$name with a 200 leaves the session for another try', () async {
        fake.addUser();
        final signedIn = (await auth.signIn(
          email: 'dev@example.com',
          password: 'devpassword',
        ) as LibreChatSignedIn).session;
        fake.on('POST', '/api/auth/refresh', (request, match) => response());
        final error = await _thrown<LibreChatApiException>(
          auth.renew(signedIn),
        );
        check(error).not((it) => it.isA<LibreChatSessionExpiredException>());
        // As for a server out of reach, which it was.
        check(error.statusCode).isNull();
        check(error.reason).equals(AnswerErrorCode.unreachable);
      });
    }

    test('a server error leaves the session for another try', () async {
      fake.addUser();
      final signedIn = (await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      ) as LibreChatSignedIn).session;
      fake.on(
        'POST',
        '/api/auth/refresh',
        (request, match) =>
            FakeLibreChatResponse.json({'message': 'busy'}, statusCode: 503),
      );
      final error = await _thrown<LibreChatApiException>(auth.renew(signedIn));
      check(error).not((it) => it.isA<LibreChatSessionExpiredException>());
      check(error.statusCode).equals(503);
    });

    group('a refused renewal', () {
      late LibreChatSession signedIn;
      setUp(() async {
        fake.addUser();
        signedIn = (await auth.signIn(
          email: 'dev@example.com',
          password: 'devpassword',
        ) as LibreChatSignedIn).session;
      });
      void refuse(FakeLibreChatResponse response) =>
          fake.on('POST', '/api/auth/refresh', (request, match) => response);

      for (final (name, response) in [
        (
          'LibreChat\'s own 401',
          () => FakeLibreChatResponse.text(
            'Refresh token expired or not found for this user',
            statusCode: 401,
          ),
        ),
        (
          'LibreChat\'s 401 for an OpenID session',
          () => FakeLibreChatResponse.json({
            'code': 'OPENID_SESSION_MISSING',
          }, statusCode: 401),
        ),
        (
          'LibreChat\'s bare 401, which drops its cookie',
          () => FakeLibreChatResponse(
            401,
            body: 'Unauthorized',
            contentType: 'text/html; charset=utf-8',
            setCookies: [
              'session_hint=; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT',
            ],
          ),
        ),
        for (final status in [401, 403])
          (
            'LibreChat\'s $status as JSON',
            () => FakeLibreChatResponse.json({
              'message': 'Refresh token expired or not found for this user',
            }, statusCode: status),
          ),
        (
          'LibreChat\'s own 403',
          () => FakeLibreChatResponse.text(
            'Invalid refresh token',
            statusCode: 403,
          ),
        ),
        (
          'a redirect to its sign-in page',
          () => FakeLibreChatResponse(302, headers: {'location': '/login'}),
        ),
      ]) {
        test('by $name ends the session', () async {
          refuse(response());
          await check(auth.renew(signedIn))
              .throws<LibreChatSessionExpiredException>();
        });
      }

      for (final (name, response) in [
        (
          'a proxy\'s bare 401',
          () => FakeLibreChatResponse(
            401,
            body: 'Unauthorized',
            contentType: 'text/plain; charset=utf-8',
            setCookies: ['_proxy=; Path=/; Max-Age=0'],
          ),
        ),
        (
          'a proxy\'s 401 page',
          () => FakeLibreChatResponse.text(
            '<html><body>Sign in to the network</body></html>',
            statusCode: 401,
          ),
        ),
        (
          'a proxy\'s 401 as JSON',
          () => FakeLibreChatResponse.json({
            'code': 'unauthorized',
            'message': 'Unauthorized',
          }, statusCode: 401),
        ),
        (
          'a proxy\'s 403',
          () => FakeLibreChatResponse.text(
            '<html><body>403 Forbidden</body></html>',
            statusCode: 403,
          ),
        ),
        (
          'a redirect to another site',
          () => FakeLibreChatResponse(
            302,
            headers: {'location': 'https://sso.example.com/login'},
          ),
        ),
        (
          'a redirect to a gateway on the same site',
          () => FakeLibreChatResponse(
            302,
            headers: {'location': '/cdn-cgi/access/login/chat.example.com'},
          ),
        ),
        (
          'a redirect to an auth proxy\'s sign-in page',
          () => FakeLibreChatResponse(
            302,
            headers: {'location': '/oauth2/login?rd=/api/auth/refresh'},
          ),
        ),
      ]) {
        test('by $name leaves the session for another try', () async {
          final refusal = response();
          refuse(refusal);
          final error = await _thrown<LibreChatApiException>(
            auth.renew(signedIn),
          );
          check(error).not((it) => it.isA<LibreChatSessionExpiredException>());
          check(error.reason).equals(
            refusal.statusCode < 400 ? null : AnswerErrorCode.unreachable,
          );
        });
      }

      test('by a redirect to its sign-in page under a sub-path ends the '
          'session', () async {
        const subPath = LibreChatServer(
          baseUrl: 'https://example.com/librechat',
        );
        final subPathFake = FakeLibreChatServer(baseUrl: subPath.baseUrl);
        final subPathAuth = LibreChatAuthService(subPath, adapter: subPathFake);
        addTearDown(subPathAuth.close);
        subPathFake.on(
          'POST',
          '/api/auth/refresh',
          (request, match) => FakeLibreChatResponse(
            302,
            headers: {'location': '/librechat/login'},
          ),
        );
        await check(subPathAuth.renew(signedIn))
            .throws<LibreChatSessionExpiredException>();
      });

      test('by a ban says so', () async {
        refuse(
          FakeLibreChatResponse.json({
            'message': LibreChatApiException.bannedMessage,
          }, statusCode: 403),
        );
        await check(auth.renew(signedIn)).throws<LibreChatBannedException>(
          (it) => it.has((error) => error.reason, 'reason').isNull(),
        );
      });
    });

    test('sign-out ends the session on the server', () async {
      fake.addUser();
      final signedIn = (await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      ) as LibreChatSignedIn).session;
      await auth.signOut(signedIn);
      check(fake.refreshTokens).isEmpty();
      check(fake.requests.last.bearer).equals(signedIn.accessToken);
    });
  });

  group('probe', () {
    test('reads the sign-in methods of a LibreChat server', () async {
      fake.startupConfig = {
        ...fake.startupConfig,
        'appTitle': 'Team Chat',
        'socialLoginEnabled': true,
        'socialLogins': ['google', 'openid', 'github'],
        'openidLoginEnabled': true,
        'openidLabel': 'Company SSO',
        'googleLoginEnabled': true,
        'githubLoginEnabled': false,
        'ldap': {'enabled': true, 'username': true},
      };
      final result = await probeLibreChatServer(server, adapter: fake);
      final info = (result as LibreChatProbeFound).info;
      check(info.appTitle).equals('Team Chat');
      check(info.ldapEnabled).isTrue();
      check(info.ldapUsesUsername).isTrue();
      check(info.ssoProviders.map((provider) => provider.kind))
          .deepEquals([LibreChatSsoKind.google, LibreChatSsoKind.openid]);
      check(info.ssoProviders.first.supportedInApp).isFalse();
      check(info.ssoProviders.last.label).equals('Company SSO');
      check(info.ssoProviders.last.path).equals('/oauth/openid');
    });

    test(
      'offers no password form while email login is off, LDAP or not',
      () async {
        fake.startupConfig = {
          ...fake.startupConfig,
          'emailLoginEnabled': false,
          'ldap': {'enabled': true},
        };
        final result = await probeLibreChatServer(server, adapter: fake);
        final info = (result as LibreChatProbeFound).info;
        check(info.ldapEnabled).isTrue();
        check(info.passwordSignInEnabled).isFalse();
      },
    );

    test('offers no single sign-on while social login is off', () async {
      fake.startupConfig = {
        ...fake.startupConfig,
        'socialLoginEnabled': false,
        'openidLoginEnabled': true,
      };
      final result = await probeLibreChatServer(server, adapter: fake);
      check((result as LibreChatProbeFound).info.ssoProviders).isEmpty();
    });

    test(
      'a busy or failing server is unreachable, not something else',
      () async {
        for (final status in [429, 502, 503]) {
          fake.on(
            'GET',
            '/api/config',
            (request, match) =>
                FakeLibreChatResponse.text('busy', statusCode: status),
          );
          final result = await probeLibreChatServer(server, adapter: fake);
          check(result).isA<LibreChatProbeUnreachable>();
        }
      },
    );

    test('tells Open WebUI apart', () async {
      fake.on(
        'GET',
        '/api/config',
        (request, match) => FakeLibreChatResponse.json({
          'status': true,
          'name': 'Open WebUI',
          'version': '0.12.3',
          'features': <String, Object>{},
        }),
      );
      final result = await probeLibreChatServer(server, adapter: fake);
      check(result)
          .isA<LibreChatProbeNotLibreChat>()
          .has((it) => it.looksLikeOpenWebUi, 'looksLikeOpenWebUi')
          .isTrue();
    });

    group('of an http address that sends on to https', () {
      const typed = LibreChatServer(
        baseUrl: 'http://chat.example/team',
        customHeaders: {'X-Gate': 'open'},
      );

      test('finds the server there, and nothing but the check went to '
          'http', () async {
        final network = _SendsOnToHttps();
        final result = await probeLibreChatServer(
          typed,
          adapter: network,
          toHttps: (atHttps) async => atHttps,
        );
        final found = (result as LibreChatProbeFound).server;
        check(found.baseUrl).equals('https://chat.example/team');
        check(found.customHeaders).deepEquals({'X-Gate': 'open'});
        check(network.asked).deepEquals([
          'GET http://chat.example/team/api/config',
          'GET https://chat.example/team/api/config',
        ]);
      });

      test('says what the check says there, and does not go back to '
          'http', () async {
        for (final (answer, wanted) in [
          (
            () => ResponseBody.fromString('busy', 503),
            isA<LibreChatProbeUnreachable>(),
          ),
          (
            () => ResponseBody.fromString('<html></html>', 200),
            isA<LibreChatProbeNotLibreChat>(),
          ),
          (
            () => throw const HandshakeException('not trusted'),
            isA<LibreChatProbeUnreachable>(),
          ),
        ]) {
          final network = _SendsOnToHttps(answer);
          final result = await probeLibreChatServer(
            typed,
            adapter: network,
            toHttps: (atHttps) async => atHttps,
          );
          expect(result, wanted);
          check(network.asked).length.equals(2);
        }
      });

      test('at another port offers it, asked there with nothing of the '
          'server\'s', () async {
        for (final (base, port, answer, address) in [
          (
            'http://chat.example/team',
            3443,
            null,
            'https://chat.example:3443/team',
          ),
          ('http://chat.example:3080', 443, null, 'https://chat.example'),
          (
            'http://chat.example:3080',
            3443,
            () => ResponseBody.fromString('<html></html>', 200),
            null,
          ),
        ]) {
          final network = _SendsOnToHttps(answer, null, port);
          final result = await probeLibreChatServer(
            LibreChatServer(
              baseUrl: base,
              customHeaders: const {'X-Gate': 'open'},
            ),
            adapter: network,
            toHttps: (atHttps) async => atHttps,
          );
          if (address == null) {
            check(result).isA<LibreChatProbeNotLibreChat>();
          } else {
            check(result)
                .isA<LibreChatProbeNeedsHttps>()
                .has((it) => it.address, 'address')
                .equals(address);
          }
          check(network.asked).length.equals(2);
          check(network.headers.last.keys).not((it) => it.contains('X-Gate'));
        }
      });

      test('follows it nowhere else, and not at all for a saved '
          'server', () async {
        for (final (base, location, toHttps) in [
          ('http://chat.example', 'https://else.example/api/config', true),
          ('http://chat.example', 'https://chat.example/login', true),
          ('http://chat.example', 'https://chat.example/api/config', false),
        ]) {
          final network = _SendsOnToHttps(null, location);
          final result = await probeLibreChatServer(
            LibreChatServer(baseUrl: base),
            adapter: network,
            toHttps: toHttps ? (atHttps) async => atHttps : null,
          );
          expect(result, isNot(isA<LibreChatProbeFound>()), reason: location);
          check(because: location, network.asked).length.equals(1);
        }
      });
    });
  });
}

/// Sends every http request on to https, or to [location], and answers at
/// https with [answer], a LibreChat server's startup config if none is given.
final class _SendsOnToHttps implements HttpClientAdapter {
  _SendsOnToHttps([this.answer, this.location, this.port = 443]);

  final ResponseBody Function()? answer;
  final String? location;

  /// Of the https address.
  final int port;

  /// Whether nothing answers.
  bool silent = false;
  final asked = <String>[];
  final headers = <Map<String, dynamic>>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add('${options.method} ${options.uri}');
    headers.add(options.headers);
    if (silent) {
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'synthetic',
      );
    }
    if (options.uri.isScheme('http')) {
      return ResponseBody.fromString(
        '',
        301,
        headers: {
          'location': [
            location ?? '${options.uri.replace(scheme: 'https', port: port)}',
          ],
        },
      );
    }
    return answer?.call() ??
        ResponseBody.fromString(
          jsonEncode(FakeLibreChatServer().startupConfig),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
  }

  @override
  void close({bool force = false}) {}
}
