import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A Hermes Desktop Gateway on loopback: `/api/status` and the `/api/ws`
/// JSON-RPC socket, in the shapes a real one answers (Hermes 0.23.3).
///
/// Every request is kept in [calls]. [answers] answers a method with a
/// fixed result or a function of its params; a method it does not name gets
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
  final List<WebSocket> _sockets = [];

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  static Future<FakeHermesGateway> start({int contract = 8}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = FakeHermesGateway._(server, contract);
    server.listen((request) => unawaited(fake._handle(request)));
    return fake;
  }

  Future<void> close() async {
    for (final socket in _sockets) {
      await socket.close();
    }
    await _server.close(force: true);
  }

  /// The params of each [method] request, oldest first.
  List<Map<String, dynamic>> paramsOf(String method) => [
    for (final (name, params) in calls)
      if (name == method) params,
  ];

  void event(String sessionId, String type, Map<String, Object?> payload) {
    final frame = jsonEncode({
      'jsonrpc': '2.0',
      'method': 'event',
      'params': {'type': type, 'session_id': sessionId, 'payload': payload},
    });
    for (final socket in _sockets) {
      socket.add(frame);
    }
  }

  Future<void> _handle(HttpRequest request) async {
    if (request.uri.path == '/api/ws' &&
        WebSocketTransformer.isUpgradeRequest(request)) {
      final socket = await WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      socket.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {'type': 'gateway.ready', 'payload': <String, Object?>{}},
        }),
      );
      socket.listen((raw) => _answer(socket, raw));
      return;
    }
    final body = request.uri.path == '/api/status'
        ? {'auth_required': false, 'gateway_running': true}
        : <String, Object?>{};
    request.response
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
    final result = answer != null
        ? answer(params)
        : method == 'session.resume'
        ? {
            'session_id': 'rt-${params['session_id']}',
            'stored_session_id': params['session_id'],
            'running': false,
            'info': {'desktop_contract': contract},
          }
        : <String, Object?>{};
    socket.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}));
  }
}
