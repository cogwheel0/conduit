import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
  late String cwd;
  String? says;
  late HttpServer http;
  late TerminalService service;
  late List<HttpRequest> reads;

  setUp(() async {
    reads = [];
    cwd = '/home/demo/tides';
    says = null;
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    http.listen((request) async {
      final path = request.uri.path;
      final Object? body;
      if (path.contains('/files/')) {
        // As Open Terminal 0.19 answers: `read` gives a PDF's text and
        // refuses other binary files but pictures, `view` any as it is.
        reads.add(request);
        if (path.endsWith('/cwd')) {
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'cwd': cwd}));
          return request.response.close();
        }
        final file = request.uri.queryParameters['path']!;
        final kind = switch (file.split('.').last) {
          'pdf' => ContentType('application', 'pdf'),
          'mp4' => ContentType('video', 'mp4'),
          'png' => ContentType('image', 'png'),
          'zip' => ContentType('application', 'zip'),
          _ => null,
        };
        final view = path.endsWith('/view');
        if (view || kind?.primaryType == 'image') {
          request.response.headers.contentType = kind;
          if (file.contains('huge')) {
            // Never ends: only a client that leaves by itself is done.
            final unsaid = file.contains('unsaid');
            if (!unsaid) {
              request.response.contentLength = kTerminalPreviewMaxBytes + 1;
            }
            final part = Uint8List(1024 * 1024);
            final parts = unsaid ? kTerminalPreviewMaxBytes ~/ part.length : 0;
            for (var sent = 0; sent <= parts; sent++) {
              request.response.add(part);
              await request.response.flush();
            }
            return;
          }
          final real = file.endsWith('.pdf') && !file.contains('saved-as');
          request.response.add(
            file.contains('saved-as-binary')
                ? [0x00, 0xff, 0xfe]
                : file.contains('saved-as-zeros')
                // Valid UTF-8, and no text.
                ? List.filled(64, 0)
                : utf8.encode('${real ? '%PDF-1.7 ' : ''}bytes of $file'),
          );
          return request.response.close();
        }
        if (file.contains('saved-as')) {
          // Its PDF reader fails on what is no PDF.
          request.response.statusCode = HttpStatus.internalServerError;
          return request.response.close();
        }
        if (kind != null && !file.endsWith('.pdf')) {
          request.response.statusCode = HttpStatus.unsupportedMediaType;
          return request.response.close();
        }
        body = {'content': 'High water 06:12', 'path': ?says};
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
      final head = path.endsWith('.pdf') ? '%PDF-1.7 ' : '';
      expect(await read(path), (null, type, '${head}bytes of $path'));
      expect([for (final r in reads) r.uri.pathSegments.last], routes);
    }
    // A text saved under a PDF's name is a text, and what is neither is not
    // shown: its bytes say so, with no other read that could fail.
    reads.clear();
    expect(await read('/a/saved-as.pdf'), (
      'bytes of /a/saved-as.pdf',
      'text/plain',
      null,
    ));
    for (final path in ['/a/saved-as-binary.pdf', '/a/saved-as-zeros.pdf']) {
      expect(await read(path), (null, 'application/octet-stream', null));
    }
    expect(
      [for (final r in reads) r.uri.pathSegments.last],
      ['view', 'view', 'view'],
    );
  });

  test('a preview loads no file no viewer shows, and none over its limit',
      () async {
    final box = (await find('box'))!;
    for (final path in [
      '/a/huge.zip',
      '/a/huge.mp4',
      '/a/huge.png',
      '/a/huge.pdf',
    ]) {
        final file = await service.readFile(box, path, sessionScopeId: 'c1');
      expect(file.bytes, isNull, reason: path);
      expect(file.text, isNull, reason: path);
    }
    // A size the server does not say is counted.
    final unsaid = await service.readFile(
      box,
      '/a/huge-unsaid.mp4',
      sessionScopeId: 'c1',
    );
    expect(unsaid.bytes, isNull);
    final small = await service.readFile(box, '/a/a.zip', sessionScopeId: 'c1');
    expect(small.bytes, isNull);
    expect(small.contentType, 'application/zip');
  });

  test("a relative path is the session's folder's, whatever reads it",
      () async {
    final box = (await find('box'))!;
    for (final path in [
      'a/tides.pdf',
      'pier.mp4',
      'notes.txt',
      '../b.png',
      r'pier\log.txt',
      r'\notes.txt',
    ]) {
      reads.clear();
      final read = await service.readFile(box, path, sessionScopeId: 'c1');
      expect(read.path, '/home/demo/tides/$path');
      await service.downloadFile(box, path, sessionScopeId: 'c1');
      final files = reads.where((r) => !r.uri.path.endsWith('/cwd'));
      expect(files, isNotEmpty);
      expect(
        {for (final r in files) r.uri.queryParameters['path']},
        {'/home/demo/tides/$path'},
      );
      expect(
        {for (final r in reads) r.headers.value('X-Session-Id')},
        {'c1'},
      );
    }

    // A folder's name may end in a space.
    cwd = '/home/demo/tides ';
    reads.clear();
    final spaced = await service.readFile(box, 'notes.txt', sessionScopeId: 'c1');
    expect(spaced.path, '/home/demo/tides /notes.txt');
    await service.downloadFile(box, 'notes.txt', sessionScopeId: 'c1');
    expect(
      {
        for (final r in reads)
          if (!r.uri.path.endsWith('/cwd')) r.uri.queryParameters['path'],
      },
      {'/home/demo/tides /notes.txt'},
    );

    // On Windows a leading `\` is the drive's root.
    cwd = r'C:\Users\demo';
    for (final (path, read) in [
      (r'pier\log.txt', 'C:/Users/demo/pier/log.txt'),
      (r'\notes.txt', 'C:/notes.txt'),
      // A share has no drive: which folder it is asked from may matter.
      (r'\\pier\share\log.txt', null),
      (r'D:\notes.txt', 'D:/notes.txt'),
    ]) {
      expect(
        (await service.readFile(box, path, sessionScopeId: 'c1')).path,
        read,
      );
    }

    // The folder isn't known: each name is asked for as it is, and nothing
    // says which file it was.
    cwd = '';
    for (final name in ['notes.txt', r'\notes.txt', r'\\pier\share\log.txt']) {
      reads.clear();
      final read = await service.readFile(box, name, sessionScopeId: 'c1');
      expect(read.path, isNull);
      expect(reads.last.uri.queryParameters['path'], name);
    }
    // Unless the terminal does.
    says = '/srv/notes.txt';
    expect(
      (await service.readFile(box, 'notes.txt', sessionScopeId: 'c1')).path,
      says,
    );
  });
}
