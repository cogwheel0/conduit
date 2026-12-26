import 'dart:io';

import 'package:dio/dio.dart';

const _redirectStatusCodes = {
  HttpStatus.movedPermanently,
  HttpStatus.found,
  HttpStatus.seeOther,
  HttpStatus.temporaryRedirect,
  HttpStatus.permanentRedirect,
};
const _maximumHops = 5;
const _hopExtraKey = 'conduit.sameOriginRedirectHops';
const _startExtraKey = 'conduit.sameOriginRedirectStart';

int _effectiveHttpPort(Uri uri) {
  if (uri.hasPort) return uri.port;
  return uri.scheme.toLowerCase() == 'https' ? 443 : 80;
}

/// Whether a redirect target may retain credentials from the current request.
bool isCredentialSafeRedirectTarget(Uri from, Uri to) {
  final fromScheme = from.scheme.toLowerCase();
  final toScheme = to.scheme.toLowerCase();
  if (toScheme != 'http' && toScheme != 'https') return false;
  if (to.host.isEmpty || to.host.toLowerCase() != from.host.toLowerCase()) {
    return false;
  }
  if (toScheme == fromScheme) {
    return _effectiveHttpPort(to) == _effectiveHttpPort(from);
  }
  return fromScheme == 'http' &&
      toScheme == 'https' &&
      _effectiveHttpPort(from) == 80 &&
      _effectiveHttpPort(to) == 443;
}

/// The request that follows [response], a redirect of [options], with what it
/// carried; null when it is none, or not one that may keep credentials.
RequestOptions? nextSameOriginRedirectRequest({
  required RequestOptions options,
  required Response<dynamic> response,
}) {
  final status = response.statusCode;
  if (status == null || !_redirectStatusCodes.contains(status)) return null;

  final method = options.method.toUpperCase();
  final convertsToGet = status == HttpStatus.seeOther && method != 'HEAD';
  if (method != 'GET' && method != 'HEAD' && !convertsToGet) return null;

  final locations = response.headers[HttpHeaders.locationHeader];
  final location = locations?.length == 1
      ? Uri.tryParse(locations!.single)
      : null;
  if (location == null) return null;
  final target = options.uri.resolveUri(location);
  final hops = (options.extra[_hopExtraKey] as int?) ?? 0;
  if (hops >= _maximumHops ||
      !isCredentialSafeRedirectTarget(options.uri, target)) {
    return null;
  }

  final redirected = options.copyWith(
    path: target.toString(),
    queryParameters: const <String, dynamic>{},
    extra: Map<String, dynamic>.of(options.extra)
      ..[_hopExtraKey] = hops + 1
      ..putIfAbsent(_startExtraKey, () => options.uri.toString()),
    headers: Map<String, dynamic>.of(options.headers),
  );
  if (convertsToGet) {
    redirected.method = 'GET';
    redirected.data = null;
    redirected.headers.removeWhere((name, _) {
      final normalized = name.toLowerCase();
      return normalized == Headers.contentLengthHeader ||
          normalized == Headers.contentTypeHeader;
    });
  }
  return redirected;
}

/// Whether [response] sends an http address on to its https one: the same
/// host, path and query, both ports the default. Only a read follows that
/// ([nextSameOriginRedirectRequest]): whatever else is sent to such an address
/// never arrives. A redirect elsewhere, to a sign-in page say, is none.
bool redirectsToHttps(Response<dynamic>? response) {
  if (response?.statusCode == HttpStatus.seeOther) return false;
  final from = response?.requestOptions.uri;
  final to = _httpsOfItsHost(response);
  return to != null && to.path == from!.path && to.query == from.query;
}

/// Whether [error] is such an answer ([redirectsToHttps]): trying the address
/// again can't help.
bool failedForHttps(Object? error) =>
    error is DioException && redirectsToHttps(error.response);

/// Whether [response] sends an http address on to https on the same host, both
/// ports the default, wherever that leads there.
bool leadsToHttpsOfItsHost(Response<dynamic>? response) =>
    _httpsOfItsHost(response) != null;

Uri? _httpsOfItsHost(Response<dynamic>? response) {
  if (response == null || !_redirectStatusCodes.contains(response.statusCode)) {
    return null;
  }
  final from = response.requestOptions.uri;
  final locations = response.headers[HttpHeaders.locationHeader];
  final to = locations?.length == 1 ? Uri.tryParse(locations!.single) : null;
  return to != null &&
          to.isScheme('https') &&
          from.isScheme('http') &&
          isCredentialSafeRedirectTarget(from, to)
      ? to
      : null;
}

/// Whether [options] replays a redirect [SameOriginRedirectInterceptor]
/// followed.
bool isSameOriginRedirectReplay(RequestOptions options) =>
    options.extra.containsKey(_hopExtraKey);

/// Where the request [options] replays started, before the redirects
/// [SameOriginRedirectInterceptor] followed; its own address otherwise. A
/// replay can have moved from HTTP to HTTPS on the same host.
Uri sameOriginRedirectStart(RequestOptions options) {
  final start = options.extra[_startExtraKey];
  return (start is String ? Uri.tryParse(start) : null) ?? options.uri;
}

/// Replays only credential-safe, idempotent redirects surfaced by Dio.
///
/// It also holds back a file for each origin that sent the app on to https and
/// has not answered at http since: no file follows there, and each try would
/// leave unencrypted.
final class SameOriginRedirectInterceptor extends Interceptor {
  SameOriginRedirectInterceptor(this.dio, {required this.prepareReplay});

  final Dio dio;
  final void Function(RequestOptions options) prepareReplay;

  /// The http origins that sent a request on to https, until they answer one.
  final _sendOnToHttps = <String>{};

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final data = options.data;
    if (data is! FormData ||
        data.files.isEmpty ||
        !options.uri.isScheme('http') ||
        !_sendOnToHttps.contains(options.uri.origin)) {
      return handler.next(options);
    }
    // As the server would answer it.
    handler.reject(
      DioException.badResponse(
        statusCode: HttpStatus.movedPermanently,
        requestOptions: options,
        response: Response<void>(
          requestOptions: options,
          statusCode: HttpStatus.movedPermanently,
          headers: Headers.fromMap({
            HttpHeaders.locationHeader: [
              '${options.uri.replace(scheme: 'https')}',
            ],
          }),
        ),
      ),
    );
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    _answered(response);
    handler.next(response);
  }

  void _answered(Response<dynamic> response) {
    final asked = response.requestOptions.uri;
    if (!asked.isScheme('http')) return;
    if (redirectsToHttps(response)) {
      _sendOnToHttps.add(asked.origin);
    } else if (!_redirectStatusCodes.contains(response.statusCode)) {
      _sendOnToHttps.remove(asked.origin);
    }
  }

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    final response = err.response;
    if (response != null) _answered(response);
    final redirectedOptions = response == null
        ? null
        : nextSameOriginRedirectRequest(
            options: err.requestOptions,
            response: response,
          );
    if (err.type != DioExceptionType.badResponse || redirectedOptions == null) {
      return handler.next(err);
    }
    prepareReplay(redirectedOptions);
    try {
      handler.resolve(await dio.fetch<dynamic>(redirectedOptions));
    } on DioException catch (redirectError) {
      handler.next(redirectError);
    }
  }
}
