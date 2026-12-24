/// A sign-in proxy (Authelia, oauth2-proxy, Cloudflare Access) in front of
/// [server]: a request without a live session cookie never reaches it. A
/// page is sent to the proxy's own sign-in page; a `POST` is not followed
/// there, so its redirect is the answer.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';

final class FakeSignInProxy implements HttpClientAdapter {
  FakeSignInProxy(this.server);

  static const cookie = 'proxy_session';

  final HttpClientAdapter server;

  /// The session that is let through; any other has run out.
  var live = 'first';

  /// What it answers a `POST` it turns away: its redirect, or, as some do
  /// for a request that is not a page, a bare 401.
  var refusesPlainly = false;

  /// When set, what every request is answered instead, its session or not:
  /// a redirect goes to the same address on another host, as one that moved
  /// does.
  ({int status, bool page})? answers;

  /// Where such a redirect goes instead; empty for one that says nowhere.
  String? redirectsTo;

  /// `/api/config` reaches the server whatever the session.
  var letsConfigThrough = false;

  /// Lets every request through: no proxy in front of the server at all.
  var open = false;

  /// While set, a request it turns away waits for it; [asked] completes when
  /// one does.
  Completer<void>? hold;
  var asked = Completer<void>();

  /// Each request that arrived, let through or not: its host and `Cookie`.
  final sent = <({String host, String? cookie})>[];

  /// Each request the proxy turned away, as `METHOD /path`.
  final turnedAway = <String>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final cookie = options.headers['Cookie'] as String?;
    sent.add((host: options.uri.host, cookie: cookie));
    final cookies = (cookie ?? '').split('; ');
    if (open ||
        (letsConfigThrough && options.uri.path == '/api/config') ||
        (answers == null && cookies.contains('${FakeSignInProxy.cookie}=$live'))) {
      return server.fetch(options, requestStream, cancelFuture);
    }
    turnedAway.add('${options.method} ${options.uri.path}');
    if (hold case final held?) {
      if (!asked.isCompleted) asked.complete();
      await held.future;
    }
    if (answers case final answer?) {
      return ResponseBody.fromString(
        answer.page ? '<html><body>Back soon</body></html>' : '',
        answer.status,
        headers: {
          if (answer.page)
            Headers.contentTypeHeader: ['text/html; charset=utf-8'],
          if (answer.status >= 300 && answer.status < 400 && redirectsTo != '')
            'location': [
              redirectsTo ?? '${options.uri.replace(host: 'moved.example')}',
            ],
        },
      );
    }
    return options.method == 'GET'
        ? ResponseBody.fromString(
            '<html><body>Sign in to the proxy</body></html>',
            200,
            headers: {
              Headers.contentTypeHeader: ['text/html; charset=utf-8'],
            },
          )
        : refusesPlainly
        ? ResponseBody.fromString('Unauthorized', 401)
        : ResponseBody.fromString(
            '',
            302,
            headers: {
              'location': ['https://proxy.example/sign-in'],
            },
          );
  }

  @override
  void close({bool force = false}) {}
}
