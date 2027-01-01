import 'dart:async';
import 'dart:io';

import 'package:conduit_core/network/network_address.dart';
import 'package:conduit_core/network/unanswered.dart'
    show askedAheadOf, noteHandedOver;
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
const _dataExtraKey = 'conduit.sameOriginRedirectStart-data';

int _effectiveHttpPort(Uri uri) {
  if (uri.hasPort) return uri.port;
  return uri.scheme.toLowerCase() == 'https' ? 443 : 80;
}

/// Whether a redirect target may retain credentials from the current request.
bool isCredentialSafeRedirectTarget(Uri from, Uri to) {
  final fromScheme = from.scheme.toLowerCase();
  final toScheme = to.scheme.toLowerCase();
  if (toScheme != 'http' && toScheme != 'https') return false;
  if (to.host.isEmpty || !sameNetworkHost(to.host, from.host)) {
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
    redirected.extra.putIfAbsent(_dataExtraKey, () => options.data);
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
/// host, path and query, at any port. That gives nothing leave to go there:
/// what may is [isCredentialSafeRedirectTarget]'s to say. Only a read follows
/// it ([nextSameOriginRedirectRequest]): whatever else is sent to such an address
/// never arrives. A redirect elsewhere, to a sign-in page say, is none.
///
/// Nor is a 303, which says that what was sent has arrived.
bool redirectsToHttps(Response<dynamic>? response) =>
    response?.statusCode != HttpStatus.seeOther &&
    sameAddressAtHttps(response);

/// [redirectsToHttps] for an answer to a read, to which a 303 says no more than
/// the other redirects.
bool sameAddressAtHttps(Response<dynamic>? response) {
  final from = response?.requestOptions.uri;
  final to = _httpsOfItsHost(response);
  return to != null && to.path == from!.path && to.query == from.query;
}

/// Whether [response] is such an answer with both ports the default: what the
/// request carried may go along ([isCredentialSafeRedirectTarget]).
bool redirectsToDefaultHttps(Response<dynamic>? response) =>
    redirectsToHttps(response) && leadsToHttpsOfItsHost(response);

/// Whether [error] is such an answer ([redirectsToHttps]): trying the address
/// again can't help.
bool failedForHttps(Object? error) =>
    error is DioException && redirectsToHttps(error.response);

/// Whether [response] sends an http address on to https on the same host, both
/// ports the default, wherever that leads there: what the request carried may
/// go there, too.
bool leadsToHttpsOfItsHost(Response<dynamic>? response) {
  final to = _httpsOfItsHost(response);
  return to != null &&
      isCredentialSafeRedirectTarget(response!.requestOptions.uri, to);
}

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
          sameNetworkHost(to.host, from.host)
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

/// What [options] carried before a redirect made it a read; null when none did.
Object? dataBeforeRedirect(RequestOptions options) =>
    options.extra[_dataExtraKey];

/// The http origins seen sending a request on to https, for every client there
/// is and will be: an account saved again, or routed another way, gets a new
/// client, and its server is the same.
abstract final class HttpsOnlyOrigins {
  /// By its origin, the https port that the last such request of each server
  /// there was sent on to, by the server's own path: one server can stand below
  /// the path of another, and go to a port of its own.
  static final Map<String, Map<String, int>> _seen = {};

  /// [url], a server's address, at the https one its requests were last sent on
  /// to; null when none was. Another route may be sent on than one asked now.
  static String? httpsOf(String url) {
    final from = Uri.parse(url.split(RegExp('[?#]')).first);
    if (!from.hasAuthority) return null;
    final port = _seen[from.origin]?[_pathOf(from)];
    return port == null
        ? null
        : from.replace(scheme: 'https', port: port).toString();
  }

  static String _pathOf(Uri server) =>
      '${server.path.replaceFirst(RegExp(r'/+$'), '')}/';

  /// Notes the origin of [response] if that sends the request on, and its server
  /// if the request is under the address its client was made for. For a client
  /// without a [SameOriginRedirectInterceptor], which does it by itself: a check
  /// of its own may be all the app asks a server before a file.
  static void note(Response<dynamic> response) {
    final method = response.requestOptions.method.toUpperCase();
    if (method == 'GET' || method == 'HEAD'
        ? sameAddressAtHttps(response)
        : redirectsToHttps(response)) {
      final asked = response.requestOptions.uri;
      final ports = _seen[asked.origin] ??= {};
      final server = Uri.tryParse(response.requestOptions.baseUrl);
      if (server == null ||
          !server.isScheme('http') ||
          !server.hasAuthority ||
          server.origin != asked.origin) {
        return;
      }
      final path = _pathOf(server);
      if (asked.path.startsWith(path)) {
        ports[path] = _httpsOfItsHost(response)!.port;
      }
    }
  }

  static void debugReset() => _seen.clear();
}

/// Replays only credential-safe, idempotent redirects surfaced by Dio.
///
/// It also asks before it sends a file to one of [HttpsOnlyOrigins] at http: no
/// file follows on to https, and each try would leave unencrypted.
final class SameOriginRedirectInterceptor extends Interceptor {
  SameOriginRedirectInterceptor(this.dio, {required this.prepareReplay});

  final Dio dio;
  final void Function(RequestOptions options) prepareReplay;

  static const _questionTimeout = Duration(seconds: 20);

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    final data = options.data;
    if (data is! FormData || data.files.isEmpty) return handler.next(options);
    noteHandedOver(options);
    if (!options.uri.isScheme('http') ||
        !HttpsOnlyOrigins._seen.containsKey(options.uri.origin)) {
      return handler.next(options);
    }
    final Response<void> answer;
    try {
      answer = await _answerWithoutFile(options);
    } on DioException catch (error) {
      return handler.reject(_beforeTheFile(error, options));
    }
    if (!_redirectStatusCodes.contains(answer.statusCode)) {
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

  /// [error] of the question, as one of [upload]. A wait for the answer that ran
  /// out, or was cut off, counts as no connection: after the file itself that
  /// would leave open whether the server has it, but nothing of it has left.
  static DioException _beforeTheFile(
    DioException error,
    RequestOptions upload,
  ) {
    final unanswered = switch (error.type) {
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.transformTimeout => true,
      DioExceptionType.unknown =>
        error.error is IOException || error.error is TimeoutException,
      _ => false,
    };
    return error.copyWith(
      requestOptions: askedAheadOf(upload),
      type: unanswered ? DioExceptionType.connectionError : null,
    );
  }

  /// What the address of [upload] answers now, asked with nothing in it. Only
  /// that says where the file would go: another address may be sent on while
  /// this one is not, or the other way round, and an answer still under way may
  /// be out of date.
  Future<Response<void>> _answerWithoutFile(RequestOptions upload) {
    final question =
        upload.copyWith(
            method: 'HEAD',
            headers: {
              for (final MapEntry(:key, :value) in upload.headers.entries)
                if (!key.toLowerCase().startsWith('content-')) key: value,
            },
            responseType: ResponseType.plain,
            sendTimeout: _questionTimeout,
            receiveTimeout: _questionTimeout,
            followRedirects: false,
            validateStatus: (_) => true,
          )
          ..data = null
          ..onSendProgress = null;
    // Past the interceptors: nothing is renewed, replayed or told of it.
    return (Dio()..httpClientAdapter = dio.httpClientAdapter).fetch<void>(
      question,
    );
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    HttpsOnlyOrigins.note(response);
    handler.next(response);
  }

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    final response = err.response;
    if (response != null) HttpsOnlyOrigins.note(response);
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
