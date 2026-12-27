import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A server that writes down and says whatever it is given, and tells what
/// that was.
final class ListeningService {
  ListeningService._(this._server);

  final HttpServer _server;
  final asked = <String>[];

  /// Runs once it was given something, before it answers.
  void Function()? onAsked;

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<ListeningService> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final listener = ListeningService._(server);
    server.listen(listener._answer);
    return listener;
  }

  Future<void> _answer(HttpRequest request) async {
    final path = request.uri.path;
    final given = path.contains('/audio/') || path.contains('/speech/');
    if (given) asked.add(path);
    await request.drain<void>();
    if (given) onAsked?.call();
    request.response
      ..headers.contentType = ContentType.json
      ..write(
        jsonEncode({
          'ok': true,
          'text': 'Heard.',
          'transcript': 'Heard.',
          'data_url': 'data:audio/mpeg;base64,AQID',
          'data': <Object>[],
          'auth_required': false,
        }),
      );
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}
