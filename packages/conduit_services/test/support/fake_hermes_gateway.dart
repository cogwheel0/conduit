import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:web_socket_channel/web_socket_channel.dart'
    show WebSocketChannelException;

/// A Hermes Desktop Gateway on loopback: `/api/status` and the `/api/ws`
/// JSON-RPC socket, in the shapes a real one answers (Hermes 0.23.3).
///
/// Every request is kept in [calls], every REST request in [restCalls];
/// [rest] answers a REST route. [answers] answers a method with a
/// fixed result or a function of its params (a future, to answer later); a
/// method it does not name gets
/// the defaults (`session.resume` resumes into `rt-<stored id>` with
/// [contract], anything else an empty object). [event] sends an event to
/// every open socket.
final class FakeHermesGateway {
  FakeHermesGateway._(this._server, this.contract);

  final HttpServer _server;

  /// The `desktop_contract` a resumed session reports.
  final int contract;
  final List<(String, Map<String, dynamic>)> calls = [];
  final Map<String, Object? Function(Map<String, dynamic> params)> answers = {};

  /// REST routes by `METHOD /path`: the status and body each answers with,
  /// from the request's query and decoded body. Anything else answers 200
  /// with an empty object.
  final Map<String, FutureOr<(int, Object?)> Function(Uri uri, Object? body)>
  rest = {};

  /// Each REST request (`/api/status` aside) as its method, URI and body.
  final List<(String, Uri, Object?)> restCalls = [];

  /// How many of both are not answered yet.
  int unanswered = 0;

  /// What each new socket's `gateway.ready` says.
  Map<String, Object?> ready = <String, Object?>{};

  /// Holds by `METHOD /path`, or `METHOD /path?name=value` for requests
  /// with that query parameter: the next such request whose body [matches]
  /// completes `arrived` and is answered only once `release` completes
  /// (each hold is taken once).
  final Map<
    String,
    ({
      bool Function(Object? body) matches,
      Completer<void> arrived,
      Completer<void> release,
    })
  >
  holds = {};
  final List<WebSocket> _sockets = [];

  /// While true, no socket opens (the upgrade answers 503), as a gateway
  /// that is down.
  bool refuseSockets = false;

  /// While set, each connection ends before anything is answered, as behind a proxy
  /// whose Hermes is gone.
  bool away = false;

  /// Each time a socket was refused so.
  final refused = StreamController<void>.broadcast();

  /// What [ask] gives, once the gateway can be reached again ([refuseSockets]). The
  /// app tries by itself too: who asks while it still hears that an earlier try was
  /// refused fails with that one.
  Future<T> onceBack<T>(Future<T> Function() ask) async {
    for (var tries = 1; ; tries++) {
      try {
        return await ask();
      } on WebSocketChannelException {
        if (tries == 20) rethrow;
      }
    }
  }

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  static Future<FakeHermesGateway> start({int contract = 8}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = FakeHermesGateway._(server, contract);
    server.listen((request) => unawaited(fake._handle(request)));
    return fake;
  }

  Future<void> close() async {
    await dropSockets();
    await refused.close();
    await _server.close(force: true);
  }

  /// Closes every socket open now, as a gateway whose connection drops:
  /// a request still out gets no answer.
  Future<void> dropSockets() async {
    final open = List<WebSocket>.of(_sockets);
    _sockets.clear();
    for (final socket in open) {
      await socket.close();
    }
  }

  /// The params of each [method] request, oldest first.
  List<Map<String, dynamic>> paramsOf(String method) => [
    for (final (name, params) in calls)
      if (name == method) params,
  ];

  void event(String sessionId, String type, Map<String, Object?> payload) =>
      frame({'type': type, 'session_id': sessionId, 'payload': payload});

  /// Sends an event with these [params], as they are.
  void frame(Map<String, Object?> params) {
    final frame = jsonEncode({
      'jsonrpc': '2.0',
      'method': 'event',
      'params': params,
    });
    for (final socket in _sockets) {
      socket.add(frame);
    }
  }

  /// Asks the client [method] (`sudo`, `secret`, `clarify`…) as a server
  /// request [id], as Hermes does once the client takes them.
  void serverRequest(String id, String method, Map<String, Object?> params) {
    final frame = jsonEncode({
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    });
    for (final socket in _sockets) {
      socket.add(frame);
    }
  }

  Future<void> _handle(HttpRequest request) async {
    if (away) {
      (await request.response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    if (request.uri.path == '/api/ws' && refuseSockets) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
      if (!refused.isClosed) refused.add(null);
      return;
    }
    if (request.uri.path == '/api/ws' &&
        WebSocketTransformer.isUpgradeRequest(request)) {
      final socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': ready},
        }),
      );
      socket.listen((raw) => _answer(socket, raw));
      return;
    }
    final raw = await utf8.decodeStream(request);
    final sent = raw.isEmpty ? null : jsonDecode(raw);
    final counts = request.uri.path != '/api/status';
    if (counts) {
      restCalls.add((request.method, request.uri, sent));
      unanswered++;
    }
    try {
      await _answerRest(request, sent);
    } finally {
      if (counts) unanswered--;
    }
  }

  Future<void> _answerRest(HttpRequest request, Object? sent) async {
    final key = '${request.method} ${request.uri.path}';
    for (final held in [
      for (final MapEntry(key: name, value: value)
          in request.uri.queryParameters.entries)
        '$key?$name=$value',
      key,
    ]) {
      if (holds[held] case final hold? when hold.matches(sent)) {
        holds.remove(held);
        hold.arrived.complete();
        await hold.release.future;
        break;
      }
    }
    final route = rest[key];
    final (status, body) =
        await route?.call(request.uri, sent) ??
        (
          200,
          request.uri.path == '/api/status'
              ? {'auth_required': false, 'gateway_running': true}
              : <String, Object?>{},
        );
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
  }

  void _answer(WebSocket socket, Object? raw) {
    final frame = jsonDecode(raw as String) as Map<String, dynamic>;
    final id = frame['id'];
    final method = frame['method'];
    if (id == null || method is! String) return;
    final params = Map<String, dynamic>.from(
      (frame['params'] as Map?) ?? const {},
    );
    calls.add((method, params));
    final answer = answers[method];
    final answered = answer != null
        ? answer(params)
        : method == 'session.resume'
        ? {
            'session_id': 'rt-${params['session_id']}',
            'stored_session_id': params['session_id'],
            'running': false,
            'info': {'desktop_contract': contract},
          }
        : <String, Object?>{};
    // An answer may be a future: the method answers once it completes. A
    // [FakeRpcRefusal] is answered as Hermes's error.
    void send(Object? result) {
      // The client may have gone by the time a held answer completes, or
      // [dropSockets] may be closing it: a socket being closed still reads
      // as open until its incoming stream ends.
      if (!_sockets.contains(socket) || socket.readyState != WebSocket.open) {
        return;
      }
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          if (result is FakeRpcRefusal)
            'error': {
              'code': result.code,
              'message': result.message,
              'data': ?result.data,
            }
          else
            'result': result,
        }),
      );
    }

    if (answered is Future<Object?>) {
      unanswered++;
      unawaited(answered.then(send).whenComplete(() => unanswered--));
    } else {
      send(answered);
    }
  }
}

/// An answer that is Hermes's JSON-RPC error, not a result.
final class FakeRpcRefusal {
  const FakeRpcRefusal(this.code, this.message, [this.data]);

  final int code;
  final String message;

  /// The error's `data` (a session authority names its `reason` there).
  final Map<String, Object?>? data;
}
