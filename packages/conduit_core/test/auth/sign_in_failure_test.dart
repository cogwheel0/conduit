import 'package:checks/checks.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show kTailscaleNotConnectedMessage, kTailscaleNotInBuildMessage;
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  test('reads the manager\'s words for a server out of reach or too slow', () {
    // As the sign-in page gets them: thrown, or published and rethrown.
    check(classifySignInFailure('Exception: $signInUnreachableMessage'))
        .equals(SignInFailure.unreachable);
    check(classifySignInFailure('Exception: $signInTimedOutMessage'))
        .equals(SignInFailure.timedOut);
    // A raw exception reads the same.
    check(classifySignInFailure('SocketException: Connection refused'))
        .equals(SignInFailure.unreachable);
    check(classifySignInFailure('DioException [connection timeout]: timeout'))
        .equals(SignInFailure.timedOut);
  });

  test('a raw exception reads as the manager words it, in its order', () {
    // The manager matches case-blind and puts a timeout before a lost
    // connection; the page must agree for the same text.
    check(
      classifySignInFailure(
        'TimeoutException after 0:00:30.000000: Future not completed',
      ),
    ).equals(SignInFailure.timedOut);
    check(classifySignInFailure('SocketException: read timeout'))
        .equals(SignInFailure.timedOut);
    // "timed out" is not "timeout": the manager reads it as unreachable.
    check(classifySignInFailure('SocketException: Connection timed out'))
        .equals(SignInFailure.unreachable);
  });

  // #1860: a sign-in refused because its server is set to Always use
  // Tailscale is worded as that, and read back as that.
  test('words a sign-in refused for a server set to Always as that', () {
    DioException refused({required bool always}) => DioException(
      requestOptions: RequestOptions(path: '/api/v1/auths/signin'),
      error: TailscaleRouteRefused(
        TailscaleRefusalReason.needsLogin,
        always: always,
      ),
    );
    final words = safeLoginFailureMessage(refused(always: true));
    check(words).equals(kTailscaleNotConnectedMessage);
    check(classifySignInFailure('Exception: $words'))
        .equals(SignInFailure.tailscaleAlwaysNotConnected);
    check(classifySignInFailure('Exception: $kTailscaleNotInBuildMessage'))
        .equals(SignInFailure.tailscaleAlwaysNotInBuild);
    // A tailnet address set to Automatic: a server out of reach, as before.
    check(safeLoginFailureMessage(refused(always: false)))
        .equals(signInUnreachableMessage);
  });

  test('a refusal or a code wins over a word about the connection', () {
    check(classifySignInFailure('401 Unauthorized: sign-in rejected by server'))
        .equals(SignInFailure.invalidCredentials);
    check(classifySignInFailure('accountPendingApproval'))
        .equals(SignInFailure.accountPendingApproval);
    check(classifySignInFailure('browserSignInSessionExpired'))
        .equals(SignInFailure.browserSignInSessionExpired);
    check(classifySignInFailure('Sign-in failed. Please try again.'))
        .equals(SignInFailure.failed);
  });

  // Open WebUI 0.14.2 with ENABLE_BEARER_SESSIONS=false refuses an app's
  // sign-in with a 403 of its own: not the credentials' fault.
  test('words a server that lets no app keep a session as that, and reads '
      'an ended session back', () {
    final refused = DioException(
      requestOptions: RequestOptions(path: '/api/v1/auths/signin'),
      response: Response(
        requestOptions: RequestOptions(path: '/api/v1/auths/signin'),
        statusCode: 403,
        data: {'detail': 'Bearer sessions are disabled.'},
      ),
    );
    final words = safeLoginFailureMessage(refused, credentialRequest: true);
    check(classifySignInFailure('Exception: $words'))
        .equals(SignInFailure.openWebUiAppSessionsDisabled);
    check(classifySignInFailure(openWebUiSessionEndedMessage))
        .equals(SignInFailure.openWebUiSessionEnded);
  });

  // Open WebUI refuses to open a session for a request it takes for a
  // browser's (a proxy adding Origin, Referer or Sec-Fetch headers, or its
  // own cookie): the password was right, and trying it again changes nothing.
  test('a session request taken for a browser\'s is no wrong password', () {
    final refused = DioException(
      requestOptions: RequestOptions(path: '/api/v1/auths/sessions'),
      response: Response(
        requestOptions: RequestOptions(path: '/api/v1/auths/sessions'),
        statusCode: 403,
        data: {'detail': 'Use the browser session endpoints.'},
      ),
    );
    final words = safeLoginFailureMessage(refused, credentialRequest: true);
    check(classifySignInFailure('Exception: $words'))
        .equals(SignInFailure.failed);
  });

  group('jwtSignInTokenProblem', () {
    test('asks for a token when none was given', () {
      check(jwtSignInTokenProblem(null)).equals(JwtTokenProblem.missing);
      check(jwtSignInTokenProblem('')).equals(JwtTokenProblem.missing);
    });

    test('refuses API keys in any case', () {
      for (final key in [
        'sk-abcdefghijk',
        'SK-abcdefghijk',
        'api-0123456789',
        'Key-0123456789',
        '  sk-0123456789',
      ]) {
        check(
          because: key,
          jwtSignInTokenProblem(key),
        ).equals(JwtTokenProblem.apiKey);
      }
    });

    test('refuses a token too short to be a session', () {
      check(jwtSignInTokenProblem('eyJ.short'))
          .equals(JwtTokenProblem.tooShort);
      check(jwtSignInTokenProblem('   ')).equals(JwtTokenProblem.tooShort);
    });

    test('lets a session token through', () {
      check(jwtSignInTokenProblem('eyJhbGciOi.eyJzdWIi.c2lnbmF0dXJl')).isNull();
    });
  });
}
