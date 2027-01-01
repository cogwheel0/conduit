import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_knowledge_files.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(id: 's', name: 'S', url: 'http://localhost:0');
final _files = workspaceKnowledgeFilesProvider('kb-1');

/// A base of Open WebUI's: files by folder, newest first, and folders by name.
/// Each change waits in [held] until the test answers it.
class _Base implements HttpClientAdapter {
  final files = <String, ({String name, String folder, int at})>{
    'f1': (name: 'route.txt', folder: '', at: 30),
    'f2': (name: 'gear.md', folder: '', at: 20),
    'f3': (name: 'tides.csv', folder: '', at: 10),
    'f4': (name: 'peak.txt', folder: 'd1', at: 15),
  };
  final folders = <String, String>{'d1': 'Maps', 'd2': 'Trips'};
  final pending = <String>[];
  final held = <({String request, void Function({int status}) answer})>[];

  /// Reads of a folder wait here, once set; what they bring is of their start.
  Completer<void>? reading;
  bool unreadable = false;
  int pageSize = 30;
  int reads = 0;
  int _now = 100;

  Iterable<String> get asked => held.map((change) => change.request);

  /// The server takes the change at [at], or refuses it with [status].
  Future<void> answer(int at, {int status = 200}) async {
    held[at].answer(status: status);
    await pumpEventQueue();
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.path;
    if (path.endsWith('/files/pending')) {
      return _json([
        for (final id in pending) {'id': id, 'status': 'processing'},
      ]);
    }
    if (path.endsWith('/kb-1/files')) {
      reads++;
      final folder = '${options.queryParameters['directory_id'] ?? ''}';
      final page = int.parse('${options.queryParameters['page'] ?? 1}');
      final away = unreadable;
      final body = _listing(folder, page);
      await reading?.future;
      return away ? _json({'detail': 'down'}, 500) : _json(body);
    }
    final data = options.data is Map ? options.data as Map : const {};
    final folder = RegExp('/dirs/([^/]+)/').firstMatch(path)?.group(1);
    void Function()? change;
    if (path.endsWith('/rename')) {
      final id = path.split('/').reversed.elementAt(1);
      change = () => files[id] = (
        name: '${data['filename']}',
        folder: files[id]!.folder,
        at: ++_now,
      );
    } else if (path.endsWith('/file/move')) {
      final id = '${data['file_id']}';
      change = () => files[id] = (
        name: files[id]!.name,
        folder: '${data['directory_id'] ?? ''}',
        at: files[id]!.at,
      );
    } else if (path.endsWith('/file/remove')) {
      change = () => files.remove('${data['file_id']}');
    } else if (path.endsWith('/dirs/create')) {
      change = () => folders['new'] = '${data['name']}';
    } else if (folder != null && path.endsWith('/update')) {
      change = () => folders[folder] = '${data['name']}';
    } else if (folder != null && path.endsWith('/delete')) {
      change = () {
        folders.remove(folder);
        files.updateAll(
          (_, file) => file.folder != folder
              ? file
              : (name: file.name, folder: '', at: file.at),
        );
      };
    }
    if (change == null) return _json(const <String, Object>{});
    final answered = Completer<int>();
    held.add((
      request: '${path.split('/').skip(4).join('/')} $data',
      answer: ({int status = 200}) {
        if (status == 200) change!();
        answered.complete(status);
      },
    ));
    final status = await answered.future;
    return _json({
      'id': 'x',
      'name': 'x',
      'user_id': 'owner',
      'status': true,
    }, status);
  }

  Map<String, Object> _listing(String folder, int page) {
    final here = files.entries.where((f) => f.value.folder == folder).toList()
      ..sort((a, b) => b.value.at.compareTo(a.value.at));
    return {
      'total': here.length,
      'items': [
        for (final file in here.skip((page - 1) * pageSize).take(pageSize))
          {
            'id': file.key,
            'filename': file.value.name,
            'updated_at': file.value.at,
            'directory_id': folder.isEmpty ? null : folder,
          },
      ],
      'directories': [
        if (folder.isEmpty)
          for (final d
              in folders.entries.toList()
                ..sort((a, b) => a.value.compareTo(b.value)))
            {'id': d.key, 'name': d.value, 'user_id': 'owner'},
      ],
      'breadcrumbs': [
        if (folder.isNotEmpty)
          {'id': folder, 'name': folders[folder], 'user_id': 'owner'},
      ],
    };
  }

  ResponseBody _json(Object body, [int status = 200]) => ResponseBody(
    Stream.value(Uint8List.fromList(utf8.encode(jsonEncode(body)))),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

final class _Rig {
  _Rig(this.base, this.container);

  final _Base base;
  final ProviderContainer container;

  WorkspaceKnowledgeFiles get files => container.read(_files.notifier);
  WorkspaceKnowledgeBrowserState get shown =>
      container.read(_files).requireValue;
  List<String> get names => [
    for (final folder in shown.directories) '${folder.name}/',
    for (final file in shown.files) file.filename,
  ];
}

/// Whom the session is of; a test changes it to switch accounts.
String _token = 'token';

Future<_Rig> _open({int pageSize = 30}) async {
  _token = 'token';
  final base = _Base()..pageSize = pageSize;
  final api = ApiService(serverConfig: _server, workerManager: WorkerManager())
    ..dio.httpClientAdapter = base;
  api.dio.interceptors.clear();
  final container = ProviderContainer(
    overrides: [
      apiServiceProvider.overrideWithValue(api),
      activeServerProvider.overrideWith((ref) async => _server),
      currentUserProvider2.overrideWithValue(
        const User(id: 'owner', username: 'o', email: 'o@e.com', role: 'user'),
      ),
      authTokenProvider3.overrideWith((ref) => _token),
    ],
  );
  addTearDown(container.dispose);
  await container.read(activeServerProvider.future);
  container.listen(_files, (_, _) {});
  await container.read(_files.future);
  return _Rig(base, container);
}

/// How [change] ended: null where it was made.
Future<Object?> _end(Future<void> change) =>
    change.then<Object?>((_) => null, onError: (Object error) => error);

const _all = ['Maps/', 'Trips/', 'route.txt', 'gear.md', 'tides.csv'];

typedef _Case = ({
  String what,
  Future<void> Function(WorkspaceKnowledgeFiles files) press,
  List<String> shows,
  List<String> then,
});

final _cases = <_Case>[
  (
    what: 'a file renamed, which is the newest then',
    press: (files) => files.rename('f2', 'kit.md'),
    shows: ['Maps/', 'Trips/', 'kit.md', 'route.txt', 'tides.csv'],
    then: ['Maps/', 'Trips/', 'kit.md', 'route.txt', 'tides.csv'],
  ),
  (
    what: 'a file moved',
    press: (files) => files.move('f2', 'd1'),
    shows: ['Maps/', 'Trips/', 'route.txt', 'tides.csv'],
    then: ['Maps/', 'Trips/', 'route.txt', 'tides.csv'],
  ),
  (
    what: 'a file removed',
    press: (files) => files.detach('f1', deleteUnderlying: false),
    shows: ['Maps/', 'Trips/', 'gear.md', 'tides.csv'],
    then: ['Maps/', 'Trips/', 'gear.md', 'tides.csv'],
  ),
  (
    what: 'a folder renamed, among the others by its name',
    press: (files) => files.updateDirectory('d1', 'Walks'),
    shows: ['Trips/', 'Walks/', 'route.txt', 'gear.md', 'tides.csv'],
    then: ['Trips/', 'Walks/', 'route.txt', 'gear.md', 'tides.csv'],
  ),
  (
    what: 'a folder deleted, whose files come up once the server moved them',
    press: (files) => files.deleteDirectory('d1'),
    shows: ['Trips/', 'route.txt', 'gear.md', 'tides.csv'],
    then: ['Trips/', 'route.txt', 'gear.md', 'peak.txt', 'tides.csv'],
  ),
];

void main() {
  for (final change in _cases) {
    test('${change.what} shows at once, and is back where refused', () async {
      for (final refused in [false, true]) {
        final rig = await _open();
        final ended = _end(change.press(rig.files));
        check(rig.names).deepEquals(change.shows);
        check(rig.shown.isBusy).isFalse();
        check(rig.shown.isLoading).isFalse();
        check(rig.shown.hasMore).isFalse();
        await pumpEventQueue();
        check(rig.names).deepEquals(change.shows);
        await rig.base.answer(0, status: refused ? 400 : 200);
        final error = await ended;
        check(rig.names).deepEquals(refused ? _all : change.then);
        refused ? check(error).isA<DioException>() : check(error).isNull();
      }
    });
  }

  test(
    'several are under way, and one refused brings back itself alone',
    () async {
      final rig = await _open();
      final first = _end(rig.files.detach('f1', deleteUnderlying: true));
      final second = _end(rig.files.rename('f3', 'high-water.csv'));
      final third = _end(rig.files.move('f2', 'd1'));
      await pumpEventQueue();
      check(rig.base.held).length.equals(3);
      check(rig.names).deepEquals(['Maps/', 'Trips/', 'high-water.csv']);

      await rig.base.answer(0, status: 403);
      check(rig.names)
          .deepEquals(['Maps/', 'Trips/', 'high-water.csv', 'route.txt']);
      await rig.base.answer(2);
      await rig.base.answer(1);
      check(await first).isA<DioException>();
      check([await second, await third]).deepEquals([null, null]);
      check(rig.names)
          .deepEquals(['Maps/', 'Trips/', 'high-water.csv', 'route.txt']);
    },
  );

  test(
    'what concerns one file goes out in turn, also after a refusal',
    () async {
      final rig = await _open();
      final first = _end(rig.files.rename('f2', 'kit.md'));
      final second = _end(rig.files.rename('f2', 'pack.md'));
      await pumpEventQueue();
      check(rig.base.held).length.equals(1);
      check(rig.names).contains('pack.md');
      await rig.base.answer(0, status: 400);
      check(rig.names).contains('pack.md');
      check(rig.base.held).length.equals(2);
      await rig.base.answer(1);
      check(await first).isA<DioException>();
      check(await second).isNull();
      check(rig.names).contains('pack.md');
    },
  );

  test('a folder takes the name another one leaves, in turn', () async {
    final rig = await _open();
    final gone = _end(rig.files.deleteDirectory('d1'));
    final renamed = _end(rig.files.updateDirectory('d2', 'Maps'));
    final made = _end(rig.files.createDirectory('Trips'));
    await pumpEventQueue();
    check(rig.base.held).length.equals(1);
    check(rig.names.first).equals('Maps/');
    await rig.base.answer(0);
    check(rig.base.held).length.equals(2);
    await rig.base.answer(1);
    check(rig.base.held).length.equals(3);
    await rig.base.answer(2);
    check([await gone, await renamed, await made])
        .deepEquals([null, null, null]);
    check(rig.names.take(2)).deepEquals(['Maps/', 'Trips/']);
  });

  test('a name another folder has is the server\'s to refuse', () async {
    final rig = await _open();
    final renamed = _end(rig.files.updateDirectory('d2', 'Maps'));
    await pumpEventQueue();
    check(rig.names).deepEquals(_all);
    await rig.base.answer(0, status: 400);
    check(await renamed).isA<DioException>();
    check(rig.names).deepEquals(_all);
  });

  test('a list read meanwhile brings nothing back', () async {
    final rig = await _open();
    final removed = _end(rig.files.detach('f1', deleteUnderlying: false));
    await rig.files.refresh();
    check(rig.names).not((it) => it.contains('route.txt'));
    // One asked for before the server took it, and there after.
    final reading = rig.base.reading = Completer<void>();
    final read = rig.files.refresh();
    await pumpEventQueue();
    await rig.base.answer(0);
    rig.base.reading = null;
    reading.complete();
    await read;
    check(rig.names).not((it) => it.contains('route.txt'));
    check(await removed).isNull();
    check(rig.names).not((it) => it.contains('route.txt'));
  });

  test(
    'a folder whose files are known is not loading as it is read again',
    () async {
      final rig = await _open();
      final renamed = _end(rig.files.rename('f2', 'kit.md'));
      final reading = rig.base.reading = Completer<void>();
      final again = rig.files.refresh();
      await pumpEventQueue();
      check(rig.shown.isLoading).isFalse();
      check(rig.names).contains('kit.md');

      // Another folder's are not known, and the first one's still are.
      final opened = rig.files.openDirectory('d1');
      check(rig.shown.isLoading).isTrue();
      final back = rig.files.openDirectory('');
      check(rig.shown.isLoading).isFalse();
      check(rig.names).contains('kit.md');
      rig.base.reading = null;
      reading.complete();
      await (again, opened, back).wait;
      await rig.base.answer(0);
      check(await renamed).isNull();
      check(rig.names).contains('kit.md');
    },
  );

  test('the files still read in say nothing of one that was removed', () async {
    final rig = await _open();
    rig.base.pending.add('f9');
    await rig.files.refreshPending();
    check(rig.shown.pendingIds).deepEquals({'f9'});
    final removed = _end(rig.files.detach('f9', deleteUnderlying: false));
    await rig.files.refreshPending();
    check(rig.shown.pendingIds).isEmpty();
    await rig.base.answer(0, status: 400);
    await removed;
    check(rig.shown.pendingIds).deepEquals({'f9'});
  });

  test('a moved file is in the folder opened meanwhile', () async {
    final rig = await _open();
    final moved = _end(rig.files.move('f2', 'd1'));
    await rig.files.openDirectory('d1');
    check(rig.names).deepEquals(['gear.md', 'peak.txt']);
    await rig.base.answer(0, status: 400);
    await moved;
    check(rig.names).deepEquals(['peak.txt']);
    await rig.files.openDirectory('');
    check(rig.names).deepEquals(_all);
  });

  test(
    'a folder being opened is not filled with the last one\'s files',
    () async {
      final rig = await _open();
      final renamed = _end(rig.files.rename('f2', 'kit.md'));
      final reading = rig.base.reading = Completer<void>();
      final opened = rig.files.openDirectory('d1');
      await pumpEventQueue();
      await rig.base.answer(0);
      rig.base.reading = null;
      reading.complete();
      await opened;
      check(rig.shown.directoryId).equals('d1');
      check(rig.names).deepEquals(['peak.txt']);
      check(await renamed).isNull();
      check(rig.names).deepEquals(['peak.txt']);
    },
  );

  test('a made change stays where the folder can\'t be read again', () async {
    final rig = await _open();
    final removed = _end(rig.files.detach('f1', deleteUnderlying: false));
    await pumpEventQueue();
    rig.base.unreadable = true;
    await rig.base.answer(0);
    check(await removed).isNull();
    check(rig.names).not((it) => it.contains('route.txt'));
    check(rig.shown.error).isNull();
  });

  test('what was settled is without the changes on their way', () async {
    final rig = await _open();
    final removed = _end(rig.files.detach('f1', deleteUnderlying: false));
    final renamed = _end(rig.files.rename('f2', 'kit.md'));
    await pumpEventQueue();
    List<String> settled() => [
      for (final file in rig.files.settled.files) file.filename,
    ];
    check(settled()).deepEquals(['route.txt', 'gear.md', 'tides.csv']);
    await rig.base.answer(0);
    await removed;
    check(settled()).deepEquals(['gear.md', 'tides.csv']);
    await rig.base.answer(1);
    await renamed;
    check(settled()).deepEquals(['kit.md', 'tides.csv']);
  });

  test('a change leaves an upload its busy mark', () async {
    final rig = await _open();
    // Any of those that stay as they were: the folder is made in its turn.
    final made = _end(rig.files.createDirectory('Summits'));
    final removed = _end(rig.files.detach('f1', deleteUnderlying: false));
    await pumpEventQueue();
    check(rig.shown.isBusy).isTrue();
    await rig.base.answer(1);
    check(await removed).isNull();
    check(rig.shown.isBusy).isTrue();
    await rig.base.answer(0);
    check(await made).isNull();
    check(rig.shown.isBusy).isFalse();
  });

  test('more files wait for the list they go behind', () async {
    for (final afterChange in [false, true]) {
      final rig = await _open(pageSize: 2);
      final change = afterChange
          ? _end(rig.files.rename('f1', 'way.txt'))
          : null;
      await pumpEventQueue();
      rig.base.files['f0'] = (name: 'new.txt', folder: '', at: 200);
      final reading = rig.base.reading = Completer<void>();
      final again = afterChange ? rig.base.answer(0) : rig.files.refresh();
      await pumpEventQueue();
      final more = rig.files.loadMore();
      check(rig.shown.isLoadingMore).isTrue();
      await pumpEventQueue();
      rig.base.reading = null;
      reading.complete();
      await (again, more).wait;
      await change;
      check([for (final file in rig.shown.files) file.id])
          .deepEquals(['f0', 'f1', 'f2', 'f3']);
      check(rig.shown.hasMore).isFalse();
      check(rig.shown.isLoadingMore).isFalse();
    }
  });

  test('more files asked for before a change are left out', () async {
    final rig = await _open(pageSize: 2);
    final removed = _end(rig.files.detach('f1', deleteUnderlying: false));
    await pumpEventQueue();
    final reading = rig.base.reading = Completer<void>();
    final more = rig.files.loadMore();
    await pumpEventQueue();
    await rig.base.answer(0);
    // The folder can't be read after it.
    rig.base
      ..reading = null
      ..unreadable = true;
    reading.complete();
    await more;
    check(await removed).isNull();
    check([for (final file in rig.shown.files) file.id]).deepEquals(['f2']);
    check(rig.shown.total).equals(2);
    check(rig.shown.isLoadingMore).isFalse();

    rig.base.unreadable = false;
    await rig.files.loadMore();
    check([for (final file in rig.shown.files) file.id])
        .deepEquals(['f2', 'f3']);
    check(rig.shown.hasMore).isFalse();
  });

  test('a file is moved with the name its server gave it', () async {
    for (final refused in [false, true]) {
      final rig = await _open();
      final renamed = _end(rig.files.rename('f2', 'kit.md'));
      final moved = _end(rig.files.move('f2', 'd1'));
      await pumpEventQueue();
      await rig.base.answer(0, status: refused ? 400 : 200);
      await renamed;
      await rig.files.openDirectory('d1');
      check(rig.base.held).length.equals(2);
      check(rig.names)
          .unorderedEquals([refused ? 'gear.md' : 'kit.md', 'peak.txt']);
      await rig.base.answer(1);
      check(await moved).isNull();
    }
  });

  test('a refused name is not kept in the folder opened meanwhile', () async {
    final rig = await _open();
    final renamed = _end(rig.files.rename('f2', 'kit.md'));
    final moved = _end(rig.files.move('f2', 'd1'));
    await rig.files.openDirectory('d1');
    check(rig.names).contains('kit.md');
    await rig.base.answer(0, status: 400);
    check(await renamed).isA<DioException>();
    check(rig.names).deepEquals(['peak.txt']);
    await rig.base.answer(1);
    check(await moved).isNull();
    check(rig.names).deepEquals(['gear.md', 'peak.txt']);
  });

  test('another account waits for no read of the last one', () async {
    final rig = await _open();
    final reading = rig.base.reading = Completer<void>();
    final old = _end(rig.files.refresh());
    await pumpEventQueue();
    rig.base.reading = null;
    _token = 'another';
    rig.container.invalidate(authTokenProvider3);
    rig.container.invalidate(_files);
    await rig.container.read(_files.future);
    var ended = false;
    final renamed = _end(rig.files.rename('f2', 'kit.md'))
        .whenComplete(() => ended = true);
    await pumpEventQueue();
    await rig.base.answer(0);
    check(ended).isTrue();
    check(await renamed).isNull();
    reading.complete();
    await old;
    check(rig.names).contains('kit.md');
  });

  test('another account is asked and shown nothing of it', () async {
    final rig = await _open();
    final sent = _end(rig.files.rename('f2', 'kit.md'));
    final waits = _end(rig.files.detach('f2', deleteUnderlying: true));
    await pumpEventQueue();
    _token = 'another';
    rig.container.invalidate(authTokenProvider3);
    rig.container.invalidate(_files);
    await rig.container.read(_files.future);
    check(rig.names).deepEquals(_all);
    await rig.base.answer(0, status: 400);
    check(await sent).isA<DioException>();
    check(await waits).isA<WorkspaceSessionChanged>();
    check(rig.base.held).length.equals(1);
    check(rig.names).deepEquals(_all);
  });
}
