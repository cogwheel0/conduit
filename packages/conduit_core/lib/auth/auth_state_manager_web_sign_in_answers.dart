part of 'auth_state_manager.dart';

// What a refused web sign-in request or exchange means.

/// [error], a refused web sign-in request or exchange, as its failure, or
/// null for one a later try may answer (no answer, 5xx, 429).
OpenWebUiWebSignInFailure? _webSignInFailureFrom(Object error) {
  if (error is! DioException) return null;
  final response = error.response;
  if (response == null) return null;
  final data = response.data;
  final detail = data is Map ? data['detail'] : null;
  return switch (response.statusCode) {
    403 when detail == 'Bearer sessions are disabled.' =>
      OpenWebUiWebSignInFailure.disabled,
    404 || 405 => OpenWebUiWebSignInFailure.unsupported,
    400 || 401 || 403 || 422 => OpenWebUiWebSignInFailure.refused,
    _ => null,
  };
}

/// Whether [error] is a sign-in proxy turning a request away, not Open
/// WebUI: a redirect to somewhere else, a web page in place of the answer, or
/// a refusal without the `detail` Open WebUI gives with each of its own. A
/// page that says the server is broken or the address is wrong (404, 5xx) is
/// not, nor is a redirect to the same path, a trailing slash aside: that
/// address is written another way (http to https).
bool _turnedAwayByProxy(Object error) {
  final response = error is DioException ? error.response : null;
  final status = response?.statusCode;
  if (response == null || status == null) return false;
  if (status >= 300 && status < 400) return _redirectsElsewhere(response);
  final page = answeredWithWebPage(response.headers);
  if (status == 200) return page;
  final data = response.data;
  return (status == 401 || status == 403) &&
      (page || !(data is Map && data.containsKey('detail')));
}

bool _redirectsElsewhere(Response<dynamic> redirect) {
  final asked = redirect.requestOptions.uri;
  final location = Uri.tryParse(redirect.headers.value('location') ?? '');
  return location != null &&
      location.toString().isNotEmpty &&
      !sameUrlPath(asked, asked.resolveUri(location));
}
