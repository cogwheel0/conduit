import 'package:checks/checks.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// A redirect that shows a sign-in proxy in front of `https://chat.example`,
/// and those that show none.
void main() {
  DioException answer(int status, String? location, {String? asked}) {
    final options = RequestOptions(
      path: '/api/v1/auths/',
      baseUrl: asked ?? 'https://chat.example',
    );
    return DioException(
      requestOptions: options,
      response: Response(
        requestOptions: options,
        statusCode: status,
        headers: Headers.fromMap({
          if (location != null) 'location': [location],
        }),
      ),
    );
  }

  for (final (what, status, location, expected)
      in <(String, int, String?, bool)>[
        (
          'its own page there',
          302,
          '/oauth2/sign_in?rd=%2Fapi%2Fv1%2Fauths%2F',
          true,
        ),
        (
          'a login host that names where to go back',
          302,
          'https://auth.example/?rd=https://chat.example/api/v1/auths/&rm=GET',
          true,
        ),
        (
          'a provider that comes back, encoded',
          302,
          'https://idp.example/authorize?client_id=x&redirect_uri=https%3A%2F%2Fchat.example%2Foauth2%2Fcallback',
          true,
        ),
        (
          'one named inside another address',
          303,
          'https://idp.example/start?next=%2Fauthorize%3Fredirect_uri%3Dhttps%253A%252F%252Fchat.example%252F',
          true,
        ),
        (
          'one with a capital, encoded twice',
          302,
          'https://idp.example/?rd=https%253A%252F%252F%2543hat.example',
          true,
        ),
        (
          'one named in the path',
          302,
          'https://team.access.example/cdn-cgi/access/login/chat.example?meta=x',
          true,
        ),
        for (final way in ['%FF', '%E4%F6', '%zz'])
          (
            'a way back that can\'t be read ($way)',
            302,
            'https://idp.example/login?rd=$way',
            false,
          ),
        ('a server that moved', 302, 'https://new.example/', false),
        (
          'one that moved to a host under its name',
          302,
          'https://www.chat.example/home',
          false,
        ),
        (
          'one that names a host like it',
          302,
          'https://idp.example/?back=https://my-chat.example/',
          false,
        ),
        (
          'one that moved for good',
          301,
          'https://new.example/?from=chat.example',
          false,
        ),
        (
          'the same path elsewhere',
          302,
          'https://new.example/api/v1/auths/?from=chat.example',
          false,
        ),
        (
          'a sign-in without encryption',
          302,
          'http://idp.example/?rd=https://chat.example/',
          false,
        ),
        ('no address', 302, null, false),
        ('a page', 200, null, false),
        ('a refusal', 401, null, false),
      ]) {
    test('$what: ${expected ? 'a proxy' : 'none'}', () {
      check(sentToProxySignIn(answer(status, location))).equals(expected);
    });
  }

  for (final (what, location, expected) in [
    ('its own page there', '/oauth2/sign_in?rd=%2Fapi%2Fv1%2Fauths%2F', true),
    ('a page at the same address', '/api/v1/auths', false),
  ]) {
    test('a redirect followed to $what: ${expected ? 'a proxy' : 'none'}', () {
      final redirect = answer(302, location);
      final followed = nextSameOriginRedirectRequest(
        options: redirect.requestOptions,
        response: redirect.response!,
      )!;
      final page = DioException(
        requestOptions: followed,
        response: Response(
          requestOptions: followed,
          statusCode: 200,
          headers: Headers.fromMap({
            'content-type': ['text/html'],
          }),
        ),
      );
      check(turnedAwayByProxy(page)).isTrue();
      check(sentToProxySignIn(page)).equals(expected);
    });
  }
}
