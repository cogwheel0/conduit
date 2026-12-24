import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/oidc/oidc_pkce.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:test/test.dart';

void main() {
  group('a navigation during a web sign-in (shared cases)', () {
    final fixture = jsonDecode(
      File('test/fixtures/web_sign_in_navigation.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final prefix = fixture['callbackPrefix'] as String;
    for (final entry in fixture['cases'] as List<dynamic>) {
      final c = entry as Map<String, dynamic>;
      test(c['case'], () {
        check(
          classifyWebSignInNavigation(
            c['url'] as String,
            callbackPrefix: prefix,
            serverUrls: [if (c['server'] case final String server) server],
          ).name,
        ).equals(c['expected'] as String);
      });
    }
  });

  group('the cookies a sign-in window starts with', () {
    ServerConfig account(Map<String, String> headers) => ServerConfig(
      id: 'a',
      name: 'A',
      url: 'https://chat.example',
      customHeaders: headers,
    );

    test('the sign-in proxy\'s, from the account\'s Cookie header, whatever '
        'its case', () {
      check(
        webSignInProxyCookies(
          account({'cookie': 'proxy_session=made-up-1; _oauth2_proxy=v2'}),
        ),
      ).deepEquals({'proxy_session': 'made-up-1', '_oauth2_proxy': 'v2'});
    });

    test('never Open WebUI\'s own, a token or a session of the server\'s', () {
      check(
        webSignInProxyCookies(
          account({
            'Cookie':
                'token=t; refresh_token=r; mfa_challenge=m; '
                'oauth_session_id=o; oauth_id_token=i; device_cookie=d; '
                'owui-session=s; oui-session=u; proxy_session=made-up-2',
          }),
        ),
      ).deepEquals({'proxy_session': 'made-up-2'});
    });

    test('none from other headers, none ill-formed', () {
      check(
        webSignInProxyCookies(
          account({
            'Authorization': 'Bearer made-up',
            'X-Forwarded-Email': 'a@example.test',
            'Cookie':
                'ok=1; bad name=2; quoted="3"; none=""; space=a b; =4; '
                'tab=a\tb; open="5; close=6"; inside=7"8; both="9"0"; '
                'quotedSpace="a b"; one="',
          }),
        ),
      ).deepEquals({'ok': '1', 'quoted': '"3"', 'none': '""'});
      check(webSignInProxyCookies(account(const {}))).isEmpty();
    });
  });

  group('a sign-in request', () {
    OpenWebUiWebSignInRequest start({Set<int> taken = const {}, int? seed}) =>
        OpenWebUiWebSignInRequest.start(
          startedWithToken: null,
          takenPorts: taken,
          random: seed == null ? null : Random(seed),
        );

    test('waits on a loopback port the server takes, never a taken one, '
        'with a state and challenge of the lengths the server takes', () {
      final urlSafe = RegExp(r'^[A-Za-z0-9_-]+$');
      for (var seed = 0; seed < 50; seed++) {
        final taken = Random(seed).nextInt(65535 - 49152 + 1) + 49152;
        final request = start(taken: {taken}, seed: seed);
        final callback = Uri.parse(request.callbackPrefix);
        check(callback.scheme).equals('http');
        check(callback.host).equals('127.0.0.1');
        check(callback.path).isEmpty();
        check(callback.port)
          ..isGreaterOrEqual(49152)
          ..isLessOrEqual(65535)
          ..not((it) => it.equals(taken));
        check(request.state.length)
          ..isGreaterOrEqual(32)
          ..isLessOrEqual(256);
        check(urlSafe.hasMatch(request.state)).isTrue();
        check(request.codeChallenge.length).equals(43);
        check(urlSafe.hasMatch(request.codeChallenge)).isTrue();
        check(request.codeChallenge)
            .equals(oidcS256Challenge(request.verifier));
      }
    });

    test('no two requests share a state or a verifier', () {
      final a = start();
      final b = start();
      check(a.state).not((it) => it.equals(b.state));
      check(a.verifier).not((it) => it.equals(b.verifier));
    });

    test('ends 600 seconds after it began, as the server\'s does', () {
      final began = DateTime.utc(2026, 1, 2, 3);
      final request = withClock(Clock.fixed(began), start);
      withClock(
        Clock.fixed(began.add(const Duration(seconds: 599))),
        () => check(request.expired).isFalse(),
      );
      withClock(
        Clock.fixed(began.add(const Duration(seconds: 600))),
        () => check(request.expired).isTrue(),
      );
    });

    test('keeps its secrets out of its text', () {
      final request = start();
      check('$request')
        ..not((it) => it.contains(request.state))
        ..not((it) => it.contains(request.verifier));
    });
  });

  group('the code a callback carries', () {
    final request = OpenWebUiWebSignInRequest.start(startedWithToken: null);
    final prefix = request.callbackPrefix;
    final state = request.state;
    final cases = <(String, String, String?)>[
      ('as the server sends it', '$prefix?code=c1&state=$state', 'c1'),
      ('with the slash a web view adds', '$prefix/?code=c1&state=$state', 'c1'),
      ('in the other order', '$prefix/?state=$state&code=c1', 'c1'),
      ('a code with escapes', '$prefix/?code=a%2Eb&state=$state', 'a.b'),
      ('another state', '$prefix/?code=c1&state=${state}x', null),
      (
        'a state one letter short',
        '$prefix/?code=c1&state=${state.substring(1)}',
        null,
      ),
      ('no state', '$prefix/?code=c1', null),
      ('no code', '$prefix/?state=$state', null),
      ('an empty code', '$prefix/?code=&state=$state', null),
      ('two codes', '$prefix/?code=c1&code=c2&state=$state', null),
      ('two states', '$prefix/?code=c1&state=$state&state=$state', null),
      ('another parameter', '$prefix/?code=c1&state=$state&error=x', null),
      ('a fragment', '$prefix/?code=c1&state=$state#x', null),
      ('a path', '$prefix/cb?code=c1&state=$state', null),
      (
        'user info',
        "${prefix.replaceFirst('//', '//u@')}/?code=c1&state=$state",
        null,
      ),
      ('another port', 'http://127.0.0.1:1/?code=c1&state=$state', null),
      (
        'the address written short',
        "${prefix.replaceFirst('127.0.0.1', '127.1')}/?code=c1&state=$state",
        null,
      ),
      (
        'a code longer than the server takes',
        '$prefix/?code=${'c' * 8193}&state=$state',
        null,
      ),
      (
        'an error from the server',
        '$prefix/?error=access_denied&state=$state',
        null,
      ),
      (
        'a code whose escapes are no UTF-8',
        '$prefix/?code=%FF&state=$state',
        null,
      ),
      (
        'a parameter name that is no UTF-8',
        '$prefix/?code=c1&state=$state&%E0%A4=x',
        null,
      ),
    ];
    for (final (name, url, code) in cases) {
      test(code == null ? 'refused: $name' : 'taken: $name', () {
        if (code != null) {
          check(request.codeFrom(url)).equals(code);
        } else {
          check(() => request.codeFrom(url))
              .throws<OpenWebUiWebSignInException>()
              .has((e) => e.failure, 'failure')
              .equals(OpenWebUiWebSignInFailure.unexpectedAnswer);
        }
      });
    }
  });

  test('the approval page is under the server\'s own path, with the '
      'provider to sign in with at once when one was chosen', () {
    check(openWebUiApprovalUrl('https://chat.example/owui/', 'r 1').toString())
        .equals('https://chat.example/owui/auth/sessions/r%201');
    check(
      openWebUiApprovalUrl(
        'https://chat.example',
        'r1',
        provider: 'oidc',
      ).toString(),
    ).equals('https://chat.example/auth/sessions/r1?provider=oidc');
  });
}
