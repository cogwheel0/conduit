import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'fake_openwebui_sessions.dart';

typedef ProxyAnswer = ({
  int status,
  String? type,
  String? location,
  String body,
});

const _page = '<html><body>Sign in to the proxy</body></html>';

/// What proxies answer an app without a session there.
const proxyAnswers = <String, ProxyAnswer>{
  'a redirect to another host': (
    status: 302,
    type: null,
    location: 'https://idp.example/authorize',
    body: '',
  ),
  'a page that refuses': (
    status: 403,
    type: 'text/html',
    location: null,
    body: _page,
  ),
  'a page in place of the answer': (
    status: 200,
    type: 'text/html',
    location: null,
    body: _page,
  ),
  'a 401 with an empty object': (
    status: 401,
    type: 'application/json',
    location: null,
    body: '{}',
  ),
  'a 403 with its own words in JSON': (
    status: 403,
    type: 'application/json',
    location: null,
    body: '{"error":"forbidden"}',
  ),
  'a 401 that gives its type twice': (
    status: 401,
    type: 'application/json,application/json',
    location: null,
    body: '{}',
  ),
  'a 401 in plain text': (
    status: 401,
    type: 'text/plain; charset=utf-8',
    location: null,
    body: '401 Unauthorized',
  ),
  "a refusal in plain text with Open WebUI's words": (
    status: 403,
    type: 'text/plain',
    location: null,
    body: '{"detail":"Forbidden"}',
  ),
  'a 404 of its own': (
    status: 404,
    type: 'text/plain',
    location: null,
    body: 'no such route',
  ),
};

/// Open WebUI, unless [proxy] answers in its place.
final class BehindProxy implements HttpClientAdapter {
  final openWebUi = FakeOpenWebUiSessions();
  ProxyAnswer? proxy;

  /// The addresses, and the host, [proxy] answers for: all when null.
  bool Function(String path)? proxied;
  String? proxiedHost;

  /// What answers in [proxy]'s place who doesn't ask for JSON, or `/health`.
  ProxyAnswer? forPages, forHealth;

  /// The cookie [proxy] lets through.
  String? admitted;

  /// While set, what [proxy] answers waits for it.
  Completer<void>? held;

  /// What each `/health` was asked with.
  final healthHeaders = <Map<String, dynamic>>[];

  /// Each request, whoever answered, as `METHOD /path`.
  final openWebUiAndProxyRequests = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    openWebUiAndProxyRequests.add('${options.method} $path');
    if (path == '/health') healthHeaders.add(options.headers);
    final answer = proxy;
    if (answer == null ||
        (admitted != null && options.headers['Cookie'] == admitted) ||
        !(proxied?.call(path) ?? true) ||
        (proxiedHost != null && proxiedHost != options.uri.host)) {
      return openWebUi.fetch(options, requestStream, cancelFuture);
    }
    await held?.future;
    return _said(switch (options.headers['Accept']) {
      _ when forHealth != null && path == '/health' => forHealth!,
      'application/json' => answer,
      _ => forPages ?? answer,
    });
  }

  ResponseBody _said(ProxyAnswer answer) => ResponseBody.fromString(
    answer.body,
    answer.status,
    headers: {
      if (answer.type case final type?)
        Headers.contentTypeHeader: type.split(','),
      if (answer.location case final location?) 'location': location.split(','),
    },
  );

  @override
  void close({bool force = false}) {}
}
