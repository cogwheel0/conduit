import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/shown_terminal_file.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:test/test.dart';

/// A file a reply shows from a terminal, looked up and read as the account.
/// The server answers from loopback; every name in it is invented.
void main() {
  late HttpServer http;
  late TerminalService service;
  late List<HttpRequest> reads;

  setUp(() async {
    reads = [];
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    http.listen((request) async {
      final path = request.uri.path;
      final Object? body;
      if (path.contains('/files/')) {
        // As Open Terminal 0.19 answers: `read` gives a PDF's text and
        // refuses other binary files but pictures, `view` any as it is.
        reads.add(request);
        final file = request.uri.queryParameters['path']!;
        final kind = switch (file.split('.').last) {
          'pdf' => ContentType('application', 'pdf'),
          'mp4' => ContentType('video', 'mp4'),
          'png' => ContentType('image', 'png'),
          _ => null,
        };
        final view = path.endsWith('/view');
        if (view || kind?.primaryType == 'image') {
          request.response.headers.contentType = kind;
          request.response.add(utf8.encode('bytes of $file'));
          return request.response.close();
        }
        if (kind?.primaryType == 'video') {
          request.response.statusCode = HttpStatus.unsupportedMediaType;
          return request.response.close();
        }
        body = {'content': 'High water 06:12'};
      } else if (path == '/api/v1/machines/') {
        body = [
          {'id': 'box', 'name': 'Workbench'},
          {'id': 'template:model', 'name': 'Per model', 'scope': 'model'},
          {'id': 'template:chat', 'name': 'Per chat', 'scope': 'chat'},
        ];
      } else if (path == '/api/v1/users/user/settings') {
        body = {
          'ui': {
            'terminalServers': [
              {
                'url': 'http://127.0.0.1:${http.port}/own',
                'key': 'own-key',
                'enabled': false,
              },
            ],
          },
        };
      } else {
        body = null;
      }
      request.response
        ..statusCode = body == null ? HttpStatus.notFound : HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await request.response.close();
    });
    final api = ApiService(
      serverConfig: ServerConfig(
        id: 'owui',
        name: 'Synthetic',
        url: 'http://127.0.0.1:${http.port}',
      ),
      authToken: 'account-token',
      workerManager: WorkerManager(),
    );
    addTearDown(api.dispose);
    service = TerminalService(api);
  });

  Future<TerminalServerInfo?> find(
    String serverId, {
    String chat = 'copied-chat',
    String? model,
  }) => terminalOfShownFile(
    service,
    ShownTerminalFile(serverId: serverId, path: '/a'),
    sessionScopeId: chat,
    modelId: model,
  );

  test('only a terminal of the account is found, by its exact name', () async {
    final own = 'http://127.0.0.1:${http.port}/own';
    expect((await find('box'))?.isSystem, isTrue);
    expect((await find(own))?.apiKey, 'own-key');
    for (final other in [
      'another-box',
      'Workbench',
      '$own/',
      'http://127.0.0.1:${http.port}/other',
      'https://elsewhere.example',
      '../users/user/settings',
    ]) {
      expect(await find(other), isNull, reason: other);
    }
  });

  test("a terminal made per model is the reply's model's, and one made per "
      'chat needs a saved chat', () async {
    expect((await find('template:model', model: 'tide'))?.modelId, 'tide');
    expect(await find('template:model'), isNull);
    expect(await find('template:chat'), isNotNull);
    expect(await find('template:chat', chat: 'local:1'), isNull);
  });

  test('a path stays a value, and the chat is the open one, not the one the '
      'result was made in', () async {
    const paths = [
      '/home/demo/../other/tides.txt',
      '/home/demo/tides.txt?path=/etc/hosts&x=1#y',
      '/home/demo/ti\ndes.txt',
      '/home/demo/%2e%2e/tides.txt',
      // A name may begin or end with a space.
      '/home/demo/tides.txt ',
    ];
    final box = (await find('box'))!;
    for (final path in paths) {
      final file = displayedTerminalFiles([
        {
          'type': 'function_call',
          'call_id': 'c1',
          'name': 'display_file',
          'arguments': '{}',
        },
        {
          'type': 'function_call_output',
          'call_id': 'c1',
          'output': jsonEncode({
            'type': 'file',
            'source': 'open_terminal',
            'machine_selector': 'box',
            'machine_url': 'https://elsewhere.example',
            'session_id': 'first-chat',
            'path': path,
          }),
        },
      ]).single;
      await service.readFile(box, file.path, sessionScopeId: 'copied-chat');
    }

    expect([
      for (final read in reads) read.uri.path,
    ], List.filled(paths.length, '/api/v1/machines/box/files/read'));
    expect(
      [for (final read in reads) read.uri.queryParameters],
      [
        for (final path in paths) {'path': path},
      ],
    );
    for (final read in reads) {
      expect(read.headers.value('X-Session-Id'), 'copied-chat');
      expect(read.headers.value('Authorization'), 'Bearer account-token');
    }
  });

  test('a file that is not text comes as its bytes, a PDF too', () async {
    final box = (await find('box'))!;
    Future<(String?, String, String?)> read(String path) async {
      final file = await service.readFile(box, path, sessionScopeId: 'c1');
      final bytes = file.bytes;
      return (
        file.text,
        file.contentType,
        bytes == null ? null : utf8.decode(bytes),
      );
    }

    expect(await read('/a/notes.txt'), (
      'High water 06:12',
      'text/plain',
      null,
    ));
    for (final (path, type, routes) in [
      ('/a/tides.pdf', 'application/pdf', ['view']),
      ('/a/pier.png', 'image/png', ['read']),
      ('/a/pier.mp4', 'video/mp4', ['read', 'view']),
    ]) {
      reads.clear();
      expect(await read(path), (null, type, 'bytes of $path'));
      expect([for (final r in reads) r.uri.pathSegments.last], routes);
    }
  });
}
