import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/auth/sign_in_failure.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show
        kTailscaleNoRouteMessage,
        kTailscaleNotAllowedMessage,
        kSavedServersUnreadMessage,
        kTailscaleNotConnectedMessage,
        kTailscaleNotInBuildMessage;
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  test('a request that got no answer is a server out of reach, also as the '
      'app\'s client words it', () {
    final request = RequestOptions(path: '/api/v1/auths/sessions/requests');
    for (final (type, failure) in [
      (DioExceptionType.connectionError, SignInFailure.unreachable),
      (DioExceptionType.connectionTimeout, SignInFailure.timedOut),
      (DioExceptionType.badResponse, SignInFailure.failed),
    ]) {
      // No word of the socket's is in it.
      final error = DioException(
        requestOptions: request,
        type: type,
        error: 'ApiError(type: network)',
      );
      check(because: '$error', classifySignInFailure('$error')).equals(failure);
    }
  });

  test('only Open WebUI\'s own refusal ends a sign-in: JSON with its reason '
      'and nothing else', () {
    const own = {'detail': '401 Unauthorized'};
    final ownBytes = utf8.encode(jsonEncode(own));
    for (final (what, status, data, type, isOwn)
        in <(String, int, Object?, String?, bool)>[
          ('its own', 401, own, 'application/json', true),
          ('its own 403', 403, {'detail': 'Not allowed'}, null, true),
          ('no body', 401, null, null, false),
          (
            'an empty object',
            401,
            <String, dynamic>{},
            'application/json',
            false,
          ),
          ('plain text', 401, '401 Unauthorized', 'text/plain', false),
          ('no reason', 401, {'detail': null}, 'application/json', false),
          ('an empty reason', 401, {'detail': ''}, 'application/json', false),
          (
            'a problem in the standard form',
            401,
            {'title': 'Unauthorized', 'status': 401, 'detail': 'Sign in first'},
            'application/problem+json',
            false,
          ),
          (
            'one of that type alone',
            401,
            own,
            'application/problem+json',
            false,
          ),
          ('its own as bytes', 403, ownBytes, 'application/json', true),
          (
            'its own as bytes, the type given twice',
            403,
            ownBytes,
            'application/json,application/json',
            true,
          ),
          (
            'bytes of two types',
            403,
            ownBytes,
            'application/json,text/plain',
            false,
          ),
          ('its words as bytes of text', 403, ownBytes, 'text/plain', false),
          ('bytes of no type', 403, ownBytes, null, false),
          (
            'bytes that are no JSON',
            403,
            [0xff, 0x7b],
            'application/json',
            false,
          ),
          (
            'words of its own beside it',
            403,
            {'detail': 'Sign in first', 'error': 'forbidden'},
            'application/json',
            false,
          ),
        ]) {
      final request = RequestOptions(path: '/api/v1/auths/');
      final error = DioException(
        requestOptions: request,
        response: Response<Object?>(
          requestOptions: request,
          statusCode: status,
          data: data,
          headers: Headers.fromMap({
            if (type != null) Headers.contentTypeHeader: type.split(','),
          }),
        ),
      );
      check(because: what, isOpenWebUiError(error.response)).equals(isOwn);
      check(because: what, isConfirmedAuthFailure(error)).equals(isOwn);
      check(
        because: what,
        loginValidationMessage(error).startsWith('$status'),
      ).equals(isOwn);
    }
    check(isOpenWebUiError(null)).isFalse();
  });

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

  test('a sign-out unfinished on the device reads as that, worded or as '
      'thrown', () {
    const thrown = OpenWebUiWebSignInException(
      OpenWebUiWebSignInFailure.signOutUnfinished,
    );
    for (final text in [
      'Exception: ${safeLoginFailureMessage(thrown)}',
      '$thrown',
    ]) {
      check(classifySignInFailure(text))
          .equals(SignInFailure.signOutUnfinished);
    }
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
    check(classifySignInFailure('Exception: $kTailscaleNoRouteMessage'))
        .equals(SignInFailure.tailscaleAlwaysNoRoute);
    check(classifySignInFailure('Exception: $kTailscaleNotAllowedMessage'))
        .equals(SignInFailure.tailscaleNotAllowed);
    check(classifySignInFailure('Exception: $kSavedServersUnreadMessage'))
        .equals(SignInFailure.savedServersUnread);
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

  // Open WebUI 0.14.1 and later refuse an archived account's sign-in with
  // a 403 whose detail is its stock "access prohibited" sentence: on the
  // password and LDAP routes nothing else answers that. Every other route
  // answers an archived account as it answers a bad token, and stays so.
  test('reads each route\'s answer as Open WebUI words it', () {
    const prohibited =
        'You do not have permission to access this resource. Please contact '
        'your administrator for assistance.';
    const invalidCred =
        'The email or password provided is incorrect. Please check for typos '
        'and try logging in again.';
    const invalidToken =
        'Your session has expired or the token is invalid. Please sign in '
        'again.';
    const restricted =
        'The requested action has been restricted as a security measure.';
    for (final (path, status, detail, credentials, failure) in [
      // Archived, the right password or a directory that knows them.
      (
        '/api/v1/auths/signin',
        403,
        prohibited,
        true,
        SignInFailure.accountArchived,
      ),
      (
        '/api/v1/auths/ldap',
        403,
        prohibited,
        true,
        SignInFailure.accountArchived,
      ),
      // Under a server's own path.
      (
        '/owui/api/v1/auths/signin',
        403,
        prohibited,
        true,
        SignInFailure.accountArchived,
      ),
      // A wrong password, archived or not.
      (
        '/api/v1/auths/signin',
        400,
        invalidCred,
        true,
        SignInFailure.invalidCredentials,
      ),
      // Password sign-in turned off.
      (
        '/api/v1/auths/signin',
        403,
        restricted,
        true,
        SignInFailure.invalidCredentials,
      ),
      // A pasted token or API key, archived or not.
      (
        '/api/v1/auths/',
        401,
        invalidToken,
        false,
        SignInFailure.invalidCredentials,
      ),
      // An API key kept from a route it may not use: not archived.
      (
        '/api/v1/auths/',
        403,
        prohibited,
        false,
        SignInFailure.invalidCredentials,
      ),
      (
        '/api/v1/auths/',
        403,
        prohibited,
        true,
        SignInFailure.invalidCredentials,
      ),
      // A session's renewal or a browser sign-in's code, archived or not.
      (
        '/api/v1/sessions/refresh',
        401,
        'Sign in again.',
        true,
        SignInFailure.invalidCredentials,
      ),
      (
        '/api/v1/sessions/exchange',
        401,
        'Sign in again.',
        true,
        SignInFailure.invalidCredentials,
      ),
    ]) {
      final refused = DioException(
        requestOptions: RequestOptions(path: path),
        response: Response(
          requestOptions: RequestOptions(path: path),
          statusCode: status,
          data: {'detail': detail},
        ),
      );
      final words = safeLoginFailureMessage(
        refused,
        credentialRequest: credentials,
      );
      check(
        because: '$path $status $detail',
        classifySignInFailure('Exception: $words'),
      ).equals(failure);
    }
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
