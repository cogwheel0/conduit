import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// The artifact routes of an Open WebUI 0.14.3, as it answers them.
final class ArtifactsServer {
  ArtifactsServer._(this._http);

  final HttpServer _http;

  static const pageSize = 60;

  /// What it keeps, last changed first.
  final List<Map<String, Object?>> artifacts = [];

  /// Who asks.
  String user = 'user-wren';
  bool admin = false;

  /// Artifacts are switched off, or the account has no right to them.
  bool refuses = false;

  /// No answer gets through: the connection is cut.
  bool offline = false;

  /// Before 0.14.1: it has no such routes, and answers its web page.
  bool older = false;

  /// Holds the answers to searches [holds] takes, until completed.
  Completer<void>? gate;
  bool Function(Uri search)? holds;

  /// Runs as a search arrives, before it is answered.
  void Function(Uri search)? onSearch;

  /// Ends as the next search arrives.
  Future<void> nextSearch() {
    final arrived = Completer<void>();
    onSearch = (_) {
      onSearch = null;
      arrived.complete();
    };
    return arrived.future;
  }

  final asked = <String>[];

  String get origin => 'http://127.0.0.1:${_http.port}';

  static String idOf(int n) =>
      '0b6f2c1e-6a53-4f0e-8f55-${n.toRadixString(16).padLeft(12, '0')}';

  static Map<String, Object?> artifact(
    int n, {
    String? title,
    String owner = 'user-wren',
    String name = 'Wren',
  }) => {
    'id': idOf(n),
    'user_id': owner,
    'title': title ?? 'Tide table $n',
    'data': <String, Object?>{},
    'version_id': '835b913b-b233-4221-abae-0c36f313ecc9',
    'meta': <String, Object?>{},
    'folder_id': null,
    'access_grants': <Object?>[],
    'write_access': false,
    'user': {
      'id': owner,
      'name': name,
      'role': 'user',
      'email': '$owner@example.test',
    },
    'created_at': 1798507867203414000,
    'updated_at': 1798507867203414000 - n * 1000000000,
  };

  static Future<ArtifactsServer> start() async {
    final server = ArtifactsServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    server._http.listen((request) => unawaited(server._answer(request)));
    return server;
  }

  Future<void> close() => _http.close(force: true);

  Future<void> _answer(HttpRequest request) async {
    await request.drain<void>();
    final uri = request.uri;
    asked.add('${request.method} $uri');
    final response = request.response;
    Future<void> json(int status, Object? body) async {
      if (offline) {
        (await response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
      response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      return response.close();
    }

    if (older) {
      response
        ..headers.contentType = ContentType.html
        ..write('<!doctype html>\n<html lang="en"></html>');
      return response.close();
    }
    if (refuses) {
      return json(403, {
        'detail': 'Artifacts is disabled. Please contact your administrator.',
      });
    }
    final path = uri.path.replaceFirst('/api/v1/artifacts/', '');
    if (path == 'search') {
      onSearch?.call(uri);
      final found = _found(uri.queryParameters);
      final page = int.parse(uri.queryParameters['page'] ?? '1');
      final answer = {
        'items': [...found.skip((page - 1) * pageSize).take(pageSize)],
        'total': found.length,
      };
      if (gate case final gate? when holds?.call(uri) ?? true) {
        await gate.future;
      }
      return json(200, answer);
    }
    final id = path.split('/').first;
    final artifact = artifacts.where((a) => a['id'] == id).firstOrNull;
    if (artifact == null) {
      return json(404, {
        'detail': "We could not find what you're looking for :/",
      });
    }
    final mine = artifact['user_id'] == user;
    if (!mine && !admin && artifact['shared'] != true) {
      return json(403, {
        'detail':
            'You do not have permission to access this resource. Please '
            'contact your administrator for assistance.',
      });
    }
    if (request.method == 'DELETE') {
      artifacts.remove(artifact);
      return json(200, true);
    }
    return json(200, {...artifact, 'write_access': mine});
  }

  List<Map<String, Object?>> _found(Map<String, String> query) => [
    for (final artifact in artifacts)
      if ((query['query'] ?? '')
              .split(' ')
              .every(
                (word) => '${artifact['title']}'.toLowerCase().contains(
                  word.toLowerCase(),
                ),
              ) &&
          switch (query['view_option']) {
            'created' => artifact['user_id'] == user,
            'shared' => artifact['user_id'] != user,
            _ => true,
          })
        artifact,
  ];
}
