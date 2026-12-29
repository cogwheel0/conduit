import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:test/test.dart';

/// Two files, and two folders, whose names differ by a space at an end: what is
/// done to one is never done to the other.
void main() {
  late TerminalService service;
  late TerminalServerInfo box;

  /// The machine's files, and its folders with a `/` at the end.
  late Set<String> disk;
  late List<String> cwds;

  setUp(() async {
    disk = {
      '/a/notes.txt',
      '/a/notes.txt ',
      '/a/ notes.txt',
      '/a/tides/',
      '/a/tides/low.txt',
      '/a/tides /',
      '/a/tides /high.txt',
      '/a/ /',
    };
    cwds = [];
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    http.listen((request) async {
      final asked = request.uri.queryParameters;
      final route = request.uri.pathSegments.last;
      final body = request.headers.contentType?.mimeType == 'application/json'
          ? jsonDecode(await utf8.decodeStream(request))
          : null;
      bool has(String path) => disk.contains(path) || disk.contains('$path/');
      Object? answer;
      switch (route) {
        case 'list':
          final folder = asked['directory']!;
          if (!disk.contains(folder) && folder != '/a/') break;
          final inside = disk
              .where((p) => p != folder && p.startsWith(folder))
              .map((p) => p.substring(folder.length))
              .where((p) => !p.contains('/') || p.indexOf('/') == p.length - 1);
          answer = {
            'entries': [
              for (final name in inside)
                {
                  'name': name.replaceAll('/', ''),
                  'type': name.endsWith('/') ? 'directory' : 'file',
                },
            ],
          };
        case 'delete' when has(asked['path']!):
          final path = asked['path']!;
          disk.removeWhere((p) => p == path || p.startsWith('$path/'));
          answer = <String, Object?>{};
        case 'move' when has((body as Map)['source'] as String):
          final from = body['source'] as String;
          final to = body['destination'] as String;
          disk = {
            for (final p in disk)
              p == from || p.startsWith('$from/')
                  ? '$to${p.substring(from.length)}'
                  : p,
          };
          answer = <String, Object?>{};
        case 'mkdir':
          disk.add('${(body as Map)['path']}/');
          answer = <String, Object?>{};
        case 'cwd':
          cwds.add((body as Map)['path'] as String);
          answer = <String, Object?>{};
        case 'view' when has(asked['path']!):
          answer = asked['path'];
      }
      request.response
        ..statusCode = answer == null ? HttpStatus.notFound : HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(answer));
      await request.response.close();
    });
    final url = 'http://127.0.0.1:${http.port}';
    final api = ApiService(
      serverConfig: ServerConfig(id: 'owui', name: 'Synthetic', url: url),
      authToken: 'account-token',
      workerManager: WorkerManager(),
    );
    addTearDown(api.dispose);
    service = TerminalService(api);
    box = TerminalServerInfo(
      kind: TerminalServerKind.direct,
      selectionId: url,
      baseUrl: Uri.parse(url),
    );
  });

  Future<List<TerminalFileEntry>> list(String folder) =>
      service.listFiles(box, folder, sessionScopeId: 'c1');
  Future<TerminalFileEntry> named(String name) async =>
      (await list('/a/')).singleWhere((entry) => entry.name == name);

  /// As the pages hand a folder over to be deleted or renamed.
  String bare(TerminalFileEntry entry) => entry.isDirectory
      ? entry.path.substring(0, entry.path.length - 1)
      : entry.path;

  test('a listing gives each entry its own path', () async {
    final entries = await list('/a/');
    check({for (final entry in entries) entry.name: entry.path}).deepEquals({
      'notes.txt': '/a/notes.txt',
      'notes.txt ': '/a/notes.txt ',
      ' notes.txt': '/a/ notes.txt',
      'tides': '/a/tides/',
      'tides ': '/a/tides /',
      ' ': '/a/ /',
    });
  });

  for (final name in ['notes.txt', 'notes.txt ', ' notes.txt']) {
    test('"$name": Delete takes that file alone', () async {
      final before = {...disk};
      final entry = await named(name);
      await service.deleteEntry(box, bare(entry), sessionScopeId: 'c1');
      check(disk).deepEquals(before.difference({'/a/$name'}));
    });

    test('"$name": Rename moves that file alone', () async {
      final before = {...disk};
      final entry = await named(name);
      await service.moveEntry(
        box,
        bare(entry),
        '/a/neap.txt',
        sessionScopeId: 'c1',
      );
      check(disk).deepEquals({
        ...before.difference({'/a/$name'}),
        '/a/neap.txt',
      });
    });

    test('"$name": Download fetches that file', () async {
      final entry = await named(name);
      final file = await service.downloadFile(
        box,
        entry.path,
        sessionScopeId: 'c1',
      );
      check(jsonDecode(utf8.decode(file.bytes))).equals('/a/$name');
    });
  }

  test('a folder whose name ends in a space opens, is left, and is the one '
      'deleted, renamed and gone on in', () async {
    final folder = await named('tides ');
    check((await list(folder.path)).single.path).equals('/a/tides /high.txt');
    check(parentTerminalPath('/a/tides /high.txt')).equals('/a/tides /');
    check(parentTerminalPath(folder.path)).equals('/a/');

    await service.setCwd(box, folder.path, sessionScopeId: 'c1');
    await service.setCwd(box, '/a/tides ', sessionScopeId: 'c1');
    check(cwds).deepEquals(['/a/tides /', '/a/tides ']);

    await service.createDirectory(
      box,
      joinTerminalPath(folder.path, 'neap'),
      sessionScopeId: 'c1',
    );
    check(disk).contains('/a/tides /neap/');

    await service.moveEntry(
      box,
      bare(folder),
      '/a/springs',
      sessionScopeId: 'c1',
    );
    check(disk).contains('/a/springs/high.txt');
    check(disk).contains('/a/tides/low.txt');

    await service.deleteEntry(
      box,
      bare(await named(' ')),
      sessionScopeId: 'c1',
    );
    check(disk).not((it) => it.contains('/a/ /'));
    check(disk).contains('/a/tides/low.txt');
  });
}
