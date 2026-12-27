import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'fake_openwebui_sessions.dart';

/// A sign-in proxy on loopback in front of [server]. Each cookie it takes
/// is one person's session ([people]), whose address it sends as a trusted
/// header; a request without one is sent to its sign-in page. Open WebUI
/// refuses a token of another user than that header names, word for word
/// as 0.14.3 does.
final class CookieProxy {
  CookieProxy._(this._http, this.server);

  final HttpServer _http;
  final FakeOpenWebUiSessions server;
  final people = <String, String>{'proxy_session=old': 'a@example.test'};

  /// Whether Open WebUI takes the person the proxy names for the one signed in,
  /// whosever token it gets, rather than refusing another's.
  var signsInItsOwn = false;

  /// While set, a request for this path gets the proxy's own error.
  String? unanswered;

  /// Run, and waited for, when the next request for that path arrives,
  /// before it is answered: something else happening at that moment.
  final hooks = <String, Future<void> Function()>{};

  /// The cookies of every request for a path, as they arrived.
  final cookiesFor = <String, List<String?>>{};

  /// The tokens of all requests, as they arrived.
  final tokens = <String>{};

  /// Every request as it arrived: its path, the token and the cookie it
  /// carried, and the account whose client was asked ([askedBy]).
  final received =
      <({String path, String? token, String? cookie, String? account})>[];

  /// The header in which a test names the account whose client it asks.
  static const askedBy = 'x-asked-by';

  int get port => _http.port;

  String get url => 'http://127.0.0.1:${_http.port}';

  /// While set, the address of a renewal only leads to its https one.
  var refreshLeadsToHttps = false;

  /// How often that address was asked before a renewal.
  var askedBeforeRenewal = 0;

  static Future<CookieProxy> start(FakeOpenWebUiSessions server) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = CookieProxy._(http, server);
    http.listen(proxy._answer);
    return proxy;
  }

  Future<void> _answer(HttpRequest request) async {
    if (request.headers.value(HttpHeaders.authorizationHeader)
        case final auth?) {
      tokens.add(auth.replaceFirst('Bearer ', ''));
    }
    (cookiesFor[request.uri.path] ??= []).add(
      request.headers.value(HttpHeaders.cookieHeader),
    );
    received.add((
      path: request.uri.path,
      token: request.headers
          .value(HttpHeaders.authorizationHeader)
          ?.replaceFirst('Bearer ', ''),
      cookie: request.headers.value(HttpHeaders.cookieHeader),
      account: request.headers.value(askedBy),
    ));
    await hooks.remove('${request.method} ${request.uri.path}')?.call();
    if (request.uri.path == unanswered) {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      return;
    }
    if (request.uri.path == '/api/v1/auths/sessions/refresh') {
      if (request.method == 'GET') askedBeforeRenewal++;
      if (refreshLeadsToHttps) {
        request.response
          ..statusCode = HttpStatus.movedPermanently
          ..headers.set(
            HttpHeaders.locationHeader,
            'https://chat.example${request.uri.path}',
          );
        await request.response.close();
        return;
      }
    }
    final cookie = request.headers.value(HttpHeaders.cookieHeader) ?? '';
    final person = cookie
        .split(';')
        .map((c) => people[c.trim()])
        .nonNulls
        .firstOrNull;
    if (person == null) {
      request.response
        ..statusCode = HttpStatus.found
        ..headers.set(HttpHeaders.locationHeader, 'https://proxy.invalid/');
      await request.response.close();
      return;
    }
    final headers = <String, dynamic>{};
    request.headers.forEach((name, values) => headers[name] = values.join(','));
    if (headers['authorization'] case final String auth) {
      headers['Authorization'] = auth;
    }
    if (headers['cookie'] case final String cookies) {
      headers['Cookie'] = cookies;
    }
    final body = await request.fold<List<int>>(
      [],
      (all, part) => all..addAll(part),
    );
    ResponseBody answer;
    try {
      answer = await server.fetch(
        RequestOptions(
          method: request.method,
          path: request.uri.toString(),
          baseUrl: url,
          headers: headers,
        ),
        Stream.value(Uint8List.fromList(body)),
        null,
      );
    } on DioException {
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
      return;
    }
    var bytes = await answer.stream.fold<List<int>>(
      [],
      (all, part) => all..addAll(part),
    );
    if (request.method == 'GET' &&
        request.uri.path == '/api/v1/auths/' &&
        answer.statusCode == 200 &&
        (jsonDecode(utf8.decode(bytes)) as Map)['email'] != person) {
      if (signsInItsOwn) {
        final id = server.users[person]!.id;
        bytes = utf8.encode(
          jsonEncode({'id': id, 'email': person, 'name': id, 'role': 'user'}),
        );
      } else {
      answer = ResponseBody.fromString('', 401);
      bytes = utf8.encode(
        jsonEncode({'detail': 'User mismatch. Please sign in again.'}),
      );
      }
    }
    request.response
      ..statusCode = answer.statusCode
      ..headers.contentType = ContentType.json
      ..add(bytes);
    await request.response.close();
  }

  Future<void> close() => _http.close(force: true);
}

/// Every client's own connection to loopback.
final class Loopback implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    final adapter = HttpClientAdapter();
    return adapter
        .fetch(options, requestStream, cancelFuture)
        .whenComplete(adapter.close);
  }

  @override
  void close({bool force = false}) {}
}

/// Leads every http client to [proxy], whatever address it was given.
final class AtPort80 extends HttpOverrides {
  AtPort80(this.proxy);

  final CookieProxy proxy;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (_, _, _) => Socket.startConnect(
          InternetAddress.loopbackIPv4,
          proxy.port,
        );
}
