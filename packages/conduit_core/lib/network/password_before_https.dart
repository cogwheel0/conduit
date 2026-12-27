import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import 'package:conduit_core/network/io/public_health_probe.dart'
    show publicHealthRedirectStatusCodes;
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart';

/// A password, or what renews a session, that was not sent: what is asked before
/// one goes to an http address refused it, or got no answer.
class PasswordNotSent extends DioException {
  PasswordNotSent(DioException why)
    : super(
        requestOptions: why.requestOptions,
        response: why.response,
        type: why.type,
        error: why.error,
        stackTrace: why.stackTrace,
        message: why.message,
      );

  PasswordNotSent.redirected(Response<dynamic> response)
    : super(
        requestOptions: response.requestOptions,
        response: response,
        type: DioExceptionType.badResponse,
      );
}

/// The http address a password was for sends the app on to [address], its https
/// one. Such a redirect is never followed with a password, so it would only have
/// gone out in the clear.
final class PasswordNeedsHttps extends PasswordNotSent {
  PasswordNeedsHttps(this.address, super.response) : super.redirected();

  final String address;
}

const _passwordQuestionTimeout = Duration(seconds: 20);

/// Redirects on the address's own origin that are looked behind.
const _passwordQuestionHops = 5;

/// A client for the server at [url], reached through [adapter], that sends no
/// session and no header of its own but [headers].
Dio askingWithNothing(
  String url,
  HttpClientAdapter adapter, {
  required Map<String, dynamic> headers,
}) => Dio(
  BaseOptions(
    baseUrl: url,
    followRedirects: false,
    validateStatus: (_) => true,
    headers: headers,
  ),
)..httpClientAdapter = adapter;

/// The refusal of a password for [path] at the server [asking] is for
/// ([askingWithNothing]), or null where it can be sent: the one answer for a
/// sign-in page and for what sends a password or renews a session, whatever the
/// backend. Asked anew each time, at [path] itself and wherever that leads on
/// its own origin, with nothing of the user's; only the head of each answer is read. Without an
/// answer within [_passwordQuestionTimeout], or at the end of the redirects,
/// nothing is sent either ([PasswordNotSent]).
///
/// At any port but the default ones only the same address at https counts: what
/// else answers at the host may be another app.
///
/// Without the headers a server has of its own ([hasHeaders]) a proxy may lead
/// to its page, which they would pass. Such a redirect elsewhere counts only
/// once the server itself, as [isServer] tells it by its `/api/config`,
/// answered at https without them.
Future<PasswordNeedsHttps?> passwordNeedsHttps(
  Dio asking,
  String path, {
  required bool hasHeaders,
  required bool Function(Response<dynamic> config) isServer,
}) async {
  final url = asking.options.baseUrl;
  final server = Uri.parse(url);
  if (!server.isScheme('http')) return null;
  final overdue = CancelToken();
  final deadline = Timer(_passwordQuestionTimeout, overdue.cancel);
  try {
    var response = await asking.get<dynamic>(
      path,
      options: Options(responseType: ResponseType.stream),
      cancelToken: overdue,
    );
    final asked = response.requestOptions.uri;
    for (var hop = 0; ; hop++) {
      unawaited(dropUnread(response));
      HttpsOnlyOrigins.note(response);
      if (leadsToHttpsOfItsHost(response) || sameAddressAtHttps(response)) {
        break;
      }
      final next = nextSameOriginRedirectRequest(
        options: response.requestOptions,
        response: response,
      );
      if (next == null) {
        if (hop < _passwordQuestionHops ||
            !publicHealthRedirectStatusCodes.contains(response.statusCode)) {
          return null;
        }
        throw PasswordNotSent.redirected(response);
      }
      response = await asking.fetch<dynamic>(next);
    }
    final to = Uri.parse(response.headers.value('location')!);
    final address = Uri(
      scheme: 'https',
      host: server.host,
      port: to.port,
      path: server.path.replaceFirst(RegExp(r'/+$'), ''),
    ).toString();
    final samePlace =
        response.statusCode != HttpStatus.seeOther &&
        to.path == asked.path &&
        to.query == asked.query;
    if (hasHeaders && !samePlace) {
      // A client certificate would be shown there.
      if (!leadsToHttpsOfItsHost(response)) return null;
      final config = await asking.get<dynamic>(
        '$address/api/config',
        cancelToken: overdue,
      );
      if (!isServer(config)) return null;
    }
    return PasswordNeedsHttps(address, response);
  } on PasswordNotSent {
    rethrow;
  } on DioException catch (error) {
    if (overdue.isCancelled) {
      throw PasswordNotSent(
        DioException.connectionTimeout(
          timeout: _passwordQuestionTimeout,
          requestOptions: error.requestOptions,
        ),
      );
    }
    // What is at https can't be asked: a page of the proxy's, as far as known.
    if (error.requestOptions.uri.isScheme('https')) return null;
    throw PasswordNotSent(error);
  } finally {
    deadline.cancel();
  }
}

/// Ends [response] with its body unread.
Future<void> dropUnread(Response<dynamic>? response) async {
  final body = response?.data;
  if (body is! ResponseBody) return;
  try {
    final subscription = body.stream.listen(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    await subscription.cancel();
  } catch (_) {
    // The request client may already have closed the native response stream.
  }
}
