part of 'api_service.dart';

/// The endpoint that says who is signed in.
const _sessionEndpoint = '/api/v1/auths/';

/// Reports [response] when it is a proxy in front of [server] turning the
/// request away, its session there having expired, and tells the client who
/// answered.
void _noteWhoAnswered(
  _ApiServiceBase api,
  Response<dynamic> response,
  Uri? server,
) {
  final options = response.requestOptions;
  // A replay is judged by where it started: an upgrade to HTTPS on the same
  // host is still the server's own address.
  final asked = sameOriginRedirectStart(options);
  if (!requestUsesServerConnectivityOrigin(asked, server)) return;
  final refused = _isProxyRefusal(response);
  // A replay's refusal passes here inside the replay and again on the way
  // out of the request it replays; it is one refusal.
  if (refused && options.extra[_proxyRefusalReportedKey] != true) {
    options.extra[_proxyRefusalReportedKey] = true;
    ConnectivityService.reportRouteRejected(
      server,
      connection: api.serverConfig,
    );
  }
  final onAnswered = api.onAnswered;
  if (onAnswered == null) return;
  final status = response.statusCode ?? 0;
  // A body still to be read can't be told.
  final byProxy =
      refused ||
      ((status == 401 || status == 403) &&
          response.data is! ResponseBody &&
          !isOpenWebUiError(response));
  if (byProxy ||
      isOpenWebUiError(response) ||
      (status >= 200 &&
          status < 300 &&
          (response.data is Map || response.data is List<dynamic>))) {
    onAnswered(
      byProxy: byProxy,
      onSession: asked.path.endsWith(_sessionEndpoint),
    );
  }
}

/// Whether [response] is a proxy in front of the server turning the request
/// away.
///
/// Open WebUI answers its API with JSON, its refusals included. A proxy
/// asking for a sign-in answers with a redirect the client does not follow,
/// with a page it redirected to elsewhere on the same address, or with a
/// page refusing access -- as [ApiService.checkHealthWithProxyDetection]
/// tells one. A page answered without a redirect is left out: Open WebUI's
/// web app answers an address it does not know, as an older server does a
/// newer endpoint. So is one after a redirect that kept its path, up to
/// HTTPS say: that is the same address, and a file's content can be a page.
bool _isProxyRefusal(Response<dynamic> response) {
  final options = response.requestOptions;
  final status = response.statusCode ?? 0;
  final page = answeredWithWebPage(response.headers);
  // Unless the request takes a redirect as its answer: Open WebUI redirects
  // an image it has no copy of to its default image. Accepting a redirect's
  // status is not enough -- some requests accept every status only to read
  // an error's body.
  return (publicHealthRedirectStatusCodes.contains(status) &&
          options.extra[_redirectIsAnswerKey] != true) ||
      (page && (status == 401 || status == 403)) ||
      // Taken elsewhere, to a sign-in.
      (page &&
          status >= 200 &&
          status < 300 &&
          isSameOriginRedirectReplay(options) &&
          !sameUrlPath(sameOriginRedirectStart(options), options.uri));
}

const _proxyRefusalReportedKey = 'conduit.proxyRefusalReported';
