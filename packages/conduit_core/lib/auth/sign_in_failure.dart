import 'dart:convert';

import 'package:conduit_core/network/network_address.dart';
import 'package:dio/dio.dart';

import 'package:conduit_core/auth/openwebui_web_sign_in.dart'
    show OpenWebUiWebSignInException, OpenWebUiWebSignInFailure;
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show isSameOriginRedirectReplay, sameOriginRedirectStart;
import 'package:conduit_core/services/api_service.dart' show sameUrlPath;
import 'package:conduit_core/services/chat_completion_transport.dart'
    show
        kSavedServersUnreadMessage,
        kTailscaleNotConnectedMessage,
        kTailscaleNoRouteMessage,
        kTailscaleNotAllowedMessage,
        kTailscaleNotInBuildMessage,
        tailscaleAlwaysRefusalMessage;
import 'package:conduit_core/services/connectivity_service.dart'
    show answeredWithWebPage;

/// Why an Open WebUI sign-in failed, read from the message the auth state
/// manager publishes (`AuthState.error`) or throws for it.
///
/// The manager words its failures as fixed English phrases and a few codes
/// (`accountPendingApproval`, `apiKeyNotSupported`, ...), never server prose,
/// and each app shows its own words for them. Reading them here, beside the
/// phrases the manager uses, keeps an app from looking for words the manager
/// never says.
enum SignInFailure {
  /// A browser sign-in's renewal failed for good: continue in the browser to
  /// sign in again.
  browserSignInSessionExpired,

  /// Open WebUI (0.14.2 and later) ended the session this app renews: it
  /// expired, was revoked or signed out elsewhere, or its renewal was spent
  /// twice. Sign in again.
  openWebUiSessionEnded,

  /// Open WebUI lets no app keep a session (`ENABLE_BEARER_SESSIONS=false`,
  /// 0.14.2 and later): no sign-in from an app can work until an
  /// administrator turns it on.
  openWebUiAppSessionsDisabled,

  /// The server wants a sign-in from the last few minutes for this, and the
  /// one it has is older (403 `reauthentication_required`): sign in again.
  openWebUiSignInTooOld,

  /// Saved credentials met an account that now asks for a second step:
  /// sign in again by hand to answer it.
  twoStepRequired,

  /// The second step was answered, but the session it issued was refused.
  twoStepSessionRejected,

  /// The account waits for an administrator's approval.
  accountPendingApproval,

  /// An administrator archived the account (Open WebUI 0.14.1 and later):
  /// it cannot sign in until it is restored.
  accountArchived,

  /// An API key (`sk-…`) was given where a session token is needed.
  apiKeyNotSupported,

  /// A saved API key can no longer sign in.
  apiKeyNoLongerSupported,

  /// The server does not offer LDAP sign-in.
  ldapNotEnabled,

  /// The server refused the credentials or the token.
  invalidCredentials,

  /// The server answered with a redirect.
  serverRedirect,

  /// Not sent: the server is set to Always use Tailscale, and Tailscale
  /// isn't connected (#1860).
  tailscaleAlwaysNotConnected,

  /// Not sent: the server is set to Always use Tailscale, which this build
  /// lacks.
  tailscaleAlwaysNotInBuild,

  /// Not sent: the server is set to Always use Tailscale, which has no route
  /// to its address.
  tailscaleAlwaysNoRoute,

  /// The server's device turned this one away on the tailnet: nothing of it
  /// reached the server.
  tailscaleNotAllowed,

  /// Not sent: a list of saved servers could not be read, so this may be a
  /// server set to Always use Tailscale (#1864).
  savedServersUnread,

  /// The request never reached the server.
  unreachable,

  /// The server took too long to answer.
  timedOut,

  /// Not tried: an earlier sign-out is unfinished on this device, and what
  /// it left can't be cleared.
  signOutUnfinished,

  /// Anything else.
  failed,
}

/// The message the manager gives a sign-in that never reached the server.
const String signInUnreachableMessage = 'Unable to connect to server';

/// The message the manager gives a sign-in the server was too slow for.
const String signInTimedOutMessage = 'Sign-in request timed out';

/// The message the manager gives an Open WebUI session the server ended.
const String openWebUiSessionEndedMessage = 'openWebUiSessionEnded';

/// The message the manager gives a sign-in Open WebUI refused because it
/// lets no app keep a session.
const String openWebUiAppSessionsDisabledMessage =
    'openWebUiAppSessionsDisabled';

/// The message the manager gives a sign-in Open WebUI refused for being
/// older than its few minutes allow.
const String openWebUiSignInTooOldMessage = 'openWebUiSignInTooOld';

/// The message the manager gives a sign-in Open WebUI refused because an
/// administrator archived the account.
const String openWebUiAccountArchivedMessage = 'accountArchived';

/// Open WebUI's `ERROR_MESSAGES.ACCESS_PROHIBITED` (`constants.py`), which
/// its password and LDAP sign-in answer (403) for an archived account only
/// (`create_signin_response`, `ldap_auth`, 0.14.1 and later). Other routes
/// answer it for other refusals, such as an API key kept from a route.
const String _openWebUiAccessProhibited =
    'You do not have permission to access this resource. Please contact your '
    'administrator for assistance.';

/// Whether [response] is Open WebUI refusing every password sign-in
/// (`ENABLE_PASSWORD_AUTH=false`, 0.13.5 to 0.14.3), whatever was sent.
bool openWebUiTakesNoPasswords(Response<dynamic> response) =>
    response.statusCode == 403 &&
    switch (response.data) {
      {'detail': final detail} =>
        detail ==
            'The requested action has been restricted as a security measure.',
      _ => false,
    } &&
    _passwordSignInPaths.any(response.requestOptions.uri.path.endsWith);

/// The routes whose 403 [_openWebUiAccessProhibited] is an archived account.
const List<String> _passwordSignInPaths = [
  '/api/v1/auths/signin',
  '/api/v1/auths/ldap',
];

/// Reads a failed sign-in's [error]: an `AuthState.error`, or the text of
/// the exception a sign-in threw (a raw `SocketException` or timeout reads
/// as the manager's own phrase for it would).
SignInFailure classifySignInFailure(String error) {
  if (error.contains(OpenWebUiWebSignInFailure.signOutUnfinished.name)) {
    return SignInFailure.signOutUnfinished;
  }
  if (error.contains('browserSignInSessionExpired')) {
    return SignInFailure.browserSignInSessionExpired;
  }
  if (error.contains(openWebUiSessionEndedMessage)) {
    return SignInFailure.openWebUiSessionEnded;
  }
  if (error.contains(openWebUiAppSessionsDisabledMessage)) {
    return SignInFailure.openWebUiAppSessionsDisabled;
  }
  if (error.contains(openWebUiSignInTooOldMessage)) {
    return SignInFailure.openWebUiSignInTooOld;
  }
  if (error.contains('twoStepVerificationRequired')) {
    return SignInFailure.twoStepRequired;
  }
  if (error.contains('twoStepSessionRejected')) {
    return SignInFailure.twoStepSessionRejected;
  }
  if (error.contains('accountPendingApproval')) {
    return SignInFailure.accountPendingApproval;
  }
  if (error.contains(openWebUiAccountArchivedMessage)) {
    return SignInFailure.accountArchived;
  }
  if (error.contains('apiKeyNotSupported')) {
    return SignInFailure.apiKeyNotSupported;
  }
  if (error.contains('apiKeyNoLongerSupported')) {
    return SignInFailure.apiKeyNoLongerSupported;
  }
  if (error.contains('LDAP authentication is not enabled')) {
    return SignInFailure.ldapNotEnabled;
  }
  if (error.contains(kTailscaleNotConnectedMessage)) {
    return SignInFailure.tailscaleAlwaysNotConnected;
  }
  if (error.contains(kTailscaleNotInBuildMessage)) {
    return SignInFailure.tailscaleAlwaysNotInBuild;
  }
  if (error.contains(kTailscaleNoRouteMessage)) {
    return SignInFailure.tailscaleAlwaysNoRoute;
  }
  if (error.contains(kTailscaleNotAllowedMessage)) {
    return SignInFailure.tailscaleNotAllowed;
  }
  if (error.contains(kSavedServersUnreadMessage)) {
    return SignInFailure.savedServersUnread;
  }
  if (error.contains('401') || error.contains('Unauthorized')) {
    return SignInFailure.invalidCredentials;
  }
  if (error.contains('redirect')) return SignInFailure.serverRedirect;
  // In the manager's order and case: a timeout before a lost connection.
  final lower = error.toLowerCase();
  if (lower.contains('timeout') || error.contains(signInTimedOutMessage)) {
    return SignInFailure.timedOut;
  }
  if (lower.contains('socketexception') ||
      lower.contains('[connection error]') ||
      error.contains(signInUnreachableMessage)) {
    return SignInFailure.unreachable;
  }
  return SignInFailure.failed;
}

/// The fixed English words the auth state manager gives a sign-in that
/// failed with [error], which [classifySignInFailure] reads back: never the
/// server's own text. A request refused because its server is set to Always
/// use Tailscale is told as that (#1860).
String safeLoginFailureMessage(Object error, {bool credentialRequest = false}) {
  if (tailscaleAlwaysRefusalMessage(error) case final refused?) return refused;
  if (error is OpenWebUiWebSignInException &&
      error.failure == OpenWebUiWebSignInFailure.signOutUnfinished) {
    return error.failure.name;
  }
  final statusCode = error is DioException ? error.response?.statusCode : null;

  // Only recognize the one server response that has a dedicated, safe UI
  // message. Never surface arbitrary response text here: credential errors
  // can reflect request data, headers, or upstream diagnostics.
  final responseData = error is DioException ? error.response?.data : null;
  final responseDetail = responseData is Map
      ? responseData['detail']
      : responseData;
  final text = error.toString().toLowerCase();
  final ldapDisabled =
      responseDetail is String &&
          responseDetail.trim().toLowerCase() ==
              'ldap authentication is not enabled' ||
      text.contains('ldap authentication is not enabled');
  if (ldapDisabled) {
    return 'LDAP authentication is not enabled';
  }
  // Open WebUI 0.14.2 with ENABLE_BEARER_SESSIONS=false refuses every
  // sign-in from an app.
  if (responseDetail == 'Bearer sessions are disabled.') {
    return openWebUiAppSessionsDisabledMessage;
  }
  // Its session request was taken for a browser's (a proxy adding Origin,
  // Referer or Sec-Fetch headers, or the server's own cookie): not the
  // password, which a retry would only repeat.
  if (responseDetail == 'Use the browser session endpoints.') {
    return _genericSignInFailure;
  }
  if (statusCode == 403 && responseDetail == 'reauthentication_required') {
    return openWebUiSignInTooOldMessage;
  }
  if (statusCode == 403 &&
      responseDetail == _openWebUiAccessProhibited &&
      error is DioException &&
      _passwordSignInPaths.any(error.requestOptions.uri.path.endsWith)) {
    return openWebUiAccountArchivedMessage;
  }
  if (text.contains('twostepverificationrequired')) {
    return 'twoStepVerificationRequired';
  }
  if (text.contains('accountpendingapproval')) {
    return 'accountPendingApproval';
  }

  if (statusCode == 401 ||
      statusCode == 403 ||
      (credentialRequest && statusCode == 400)) {
    return '401 Unauthorized: sign-in rejected by server';
  }

  if (text.contains('apikeynolongersupported')) {
    return 'apiKeyNoLongerSupported';
  }
  if (text.contains('apikeynotsupported')) {
    return 'apiKeyNotSupported';
  }
  if (text.contains('authentication failed')) {
    return '401 Unauthorized: sign-in rejected by server';
  }
  if (text.contains('token cannot be empty')) {
    return 'Token cannot be empty';
  }
  if (text.contains('invalid token format')) {
    return 'Invalid token format';
  }
  if (text.contains('no server connection available')) {
    return 'No server connection available';
  }
  if (text.contains('redirect')) {
    return 'Server redirect detected. Please check your server URL configuration.';
  }

  final timedOut =
      error is DioException &&
      (error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.sendTimeout ||
          error.type == DioExceptionType.receiveTimeout);
  if (timedOut || text.contains('timeout')) {
    return signInTimedOutMessage;
  }

  final connectionFailed =
      error is DioException &&
      (error.type == DioExceptionType.connectionError ||
          error.type == DioExceptionType.unknown);
  if (connectionFailed ||
      text.contains('socketexception') ||
      text.contains('connection')) {
    return signInUnreachableMessage;
  }
  return _genericSignInFailure;
}

const String _genericSignInFailure = 'Sign-in failed. Please try again.';

/// What is wrong with a session token typed or pasted to sign in.
enum JwtTokenProblem {
  /// Nothing was entered.
  missing,

  /// An API key (`sk-`, `api-`, `key-`), which cannot sign in.
  apiKey,

  /// Too short to be a session token.
  tooShort,
}

/// The problem with [value] as a session token to sign in with, or null when
/// it may be one. API keys do not work with the socket's authentication,
/// whatever their case.
JwtTokenProblem? jwtSignInTokenProblem(String? value) {
  if (value == null || value.isEmpty) return JwtTokenProblem.missing;
  final trimmed = value.trim();
  final lower = trimmed.toLowerCase();
  if (lower.startsWith('sk-') ||
      lower.startsWith('api-') ||
      lower.startsWith('key-')) {
    return JwtTokenProblem.apiKey;
  }
  if (trimmed.length < 10) return JwtTokenProblem.tooShort;
  return null;
}

/// Whether [response], an error, is Open WebUI's own: JSON with a reason as
/// its `detail`, and nothing else, as FastAPI writes every one. A sign-in
/// proxy in front of it answers in its place with a page, plain text or JSON
/// of its own (RFC 9457's has a `detail` too, under a type of its own), which
/// says nothing of the account's session or password: neither is ever ended
/// for it. A body taken as bytes is read where its type is JSON, as Dio reads
/// any other.
bool isOpenWebUiError(Response<dynamic>? response) {
  if (response == null) return false;
  final types = response.headers[Headers.contentTypeHeader] ?? const <String>[];
  Object? data = response.data;
  if (data is List<int>) {
    if (types.isEmpty || !types.every(Transformer.isJsonMimeType)) return false;
    try {
      data = jsonDecode(utf8.decode(data));
    } on FormatException {
      return false;
    }
  }
  if (data is! Map || data.length != 1) return false;
  final reason = data['detail'];
  return reason is String &&
      reason.isNotEmpty &&
      !types.any((type) => type.toLowerCase().contains('problem+json'));
}

/// Whether an answer with [status] may be a sign-in proxy's in the server's
/// place: a refusal, or a redirect to its sign-in page, which is not followed.
bool mayBeProxyAnswer(int? status) =>
    status == 401 ||
    status == 403 ||
    (status != null && status >= 300 && status < 400);

/// Whether [error] is a sign-in proxy turning a request away, not Open
/// WebUI: a redirect to somewhere else, a web page in place of the answer, or
/// a refusal without the `detail` Open WebUI gives with each of its own. A
/// page that says the server is broken or the address is wrong (404, 5xx) is
/// not, nor is a redirect to the same path, a trailing slash aside: that
/// address is written another way (http to https).
bool turnedAwayByProxy(Object error) {
  final response = error is DioException ? error.response : null;
  final status = response?.statusCode;
  if (response == null || status == null) return false;
  if (status >= 300 && status < 400) return _redirectsElsewhere(response);
  final page = answeredWithWebPage(response.headers);
  if (status == 200) return page;
  return (status == 401 || status == 403) &&
      (page || !isOpenWebUiError(response));
}

bool _redirectsElsewhere(Response<dynamic> redirect) {
  final asked = redirect.requestOptions.uri;
  final location = Uri.tryParse(redirect.headers.value('location') ?? '');
  return location != null &&
      location.toString().isNotEmpty &&
      !sameUrlPath(asked, asked.resolveUri(location));
}

/// Whether [error] shows that a sign-in proxy stands in front of the server,
/// though the app has no session there: [turnedAwayByProxy], by being sent to
/// a sign-in that leads back. One on the server's own host does, and one that
/// names that host as where to go afterwards. A server that moved sends the
/// app on for good, or to the same path, or names no way back; a page without
/// a redirect can be anybody's.
///
/// Says nothing of who answered: only an address nobody else can answer for
/// is worth asking about.
bool sentToProxySignIn(Object error) {
  final response = error is DioException ? error.response : null;
  if (response == null || !turnedAwayByProxy(error)) return false;
  final options = response.requestOptions;
  final server = sameOriginRedirectStart(options);
  if (response.statusCode == 200) {
    // Followed there on the same host.
    return isSameOriginRedirectReplay(options) &&
        !sameUrlPath(server, options.uri);
  }
  if (!const {302, 303, 307}.contains(response.statusCode)) return false;
  final to = options.uri.resolve(response.headers.value('location')!);
  return (to.isScheme('https') || server.isScheme('http')) &&
      (sameNetworkHost(to.host, server.host) ||
          _namesInItsRest(to, networkHost(server.host)));
}

/// Whether [host] stands in [address] past its own host, however often it was
/// encoded there.
bool _namesInItsRest(Uri address, String host) {
  var rest = '${address.path}?${address.query}';
  final named = RegExp(
    '(?<![a-z0-9.-])${RegExp.escape(host)}(?![a-z0-9.-])',
    caseSensitive: false,
  );
  for (var i = 0; i < 3; i++) {
    if (named.hasMatch(rest)) return true;
    try {
      rest = Uri.decodeComponent(rest);
    } on ArgumentError {
      return false;
    } on FormatException {
      return false;
    }
  }
  return named.hasMatch(rest);
}

/// Whether [error] is the server refusing a session or a sign-in (401 or
/// 403), not a connection that failed, nor a proxy turning the app away
/// ([isOpenWebUiError]).
bool isConfirmedAuthFailure(Object error) {
  if (error is DioException) {
    final statusCode = error.response?.statusCode;
    return (statusCode == 401 || statusCode == 403) &&
        isOpenWebUiError(error.response);
  }

  final text = error.toString();
  return text.contains('401') ||
      text.contains('403') ||
      text.contains('Unauthorized') ||
      text.contains('Forbidden');
}

const String _tokenRejected = 'Unauthorized: sign-in token rejected by server';

/// Whether [error] is the server refusing a token, as it came or in the words
/// of [loginValidationMessage].
bool isRefusedToken(Object error) => error is DioException
    ? isConfirmedAuthFailure(error)
    : error.toString().contains(_tokenRejected);

/// What a sign-in whose issued token the server then refused shows.
String loginValidationMessage(Object error) {
  if (error is DioException) {
    return isConfirmedAuthFailure(error)
        ? '${error.response?.statusCode} $_tokenRejected'
        : 'Unable to validate sign-in session';
  }

  final text = error.toString();
  if (text.contains('401') || text.contains('Unauthorized')) {
    return '401 $_tokenRejected';
  }
  return 'Unable to validate sign-in session';
}
