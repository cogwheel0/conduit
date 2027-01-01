import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_browser_controller.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_controller_gateways.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

/// The files show a change with the press, and as they were where it is refused.
void main() {
  late _Service service;
  late _Gateway gateway;
  late List<TerminalBrowserFailure> failures;
  late TerminalBrowserController browser;

  setUp(() async {
    service = _Service();
    gateway = _Gateway(service);
    failures = [];
    browser = TerminalBrowserController(
      gateway: gateway,
      platformGateway: _Platform(),
      isCurrentContext: (server, _) =>
          server.selectionId == gateway.selectedServer.selectionId,
      onFailure: failures.add,
    );
    addTearDown(browser.dispose);
    await browser.reload();
  });

  List<String> shown() => [for (final file in gateway.files.items) file.name];
  TerminalFileEntry named(String name) =>
      gateway.files.items.singleWhere((file) => file.name == name);
  TerminalBrowserOperationContext here() => browser.captureOperationContext()!;

  final changes =
      <String, (Future<void> Function(), List<String>, TerminalBrowserFailure)>{
        'a rename': (
          () => browser.renameEntry(here(), named('tides.md'), 'ebb.md'),
          ['docs', 'ebb.md', 'site', 'watch.md'],
          TerminalBrowserFailure.rename,
        ),
        'a delete': (
          () => browser.deleteEntry(here(), named('tides.md')),
          ['docs', 'site', 'watch.md'],
          TerminalBrowserFailure.delete,
        ),
        'a new folder': (
          () => browser.createFolder(here(), 'Logs'),
          ['Logs', 'docs', 'site', 'tides.md', 'watch.md'],
          TerminalBrowserFailure.createFolder,
        ),
      };
  for (final MapEntry(key: what, value: (ask, after, failure))
      in changes.entries) {
    test(
      '$what shows at once, over a list read meanwhile, and no longer once it '
      'is refused',
      () async {
        final before = shown();
        final asked = ask();
        check(shown()).deepEquals(after);
        await browser.reload();
        check(shown()).deepEquals(after);
        await service.answer(refused: true);
        await asked;
        check(shown()).deepEquals(before);
        check(failures).deepEquals([failure]);
      },
    );

    test('$what stays as made where the list cannot be read after it, and a '
        'list asked for before it changes nothing', () async {
      final asked = ask();
      final old = service.holdNextList();
      final reading = browser.reload();
      service.listFails = true;
      await service.answer();
      await asked;
      check(shown()).deepEquals(after);
      old.complete();
      await reading;
      check(shown()).deepEquals(after);
    });

    test('$what stays in view while the folder is read after it', () async {
      final asked = ask();
      await pumpEventQueue();
      final read = service.holdNextList();
      await service.answer();
      check(shown()).deepEquals(after);
      check(browser.filesState).equals(TerminalListState.read);
      read.complete();
      await asked;
    });

    test(
      '$what is there for who left the folder and comes back to a list asked '
      'for before it',
      () async {
        final asked = ask();
        await browser.navigateTo('/work/docs/');
        final old = service.holdNextList();
        final back = browser.navigateTo('/work/');
        await service.answer();
        await asked;
        old.complete();
        await back;
        check(shown()).deepEquals(after);
      },
    );
  }

  test('a folder whose last file was deleted stays empty where it cannot be '
      'read', () async {
    await browser.navigateTo('/work/docs/');
    final asked = browser.deleteEntry(here(), named('plan.md'));
    service.listFails = true;
    await service.answer();
    await asked;
    check(failures).isEmpty();
    await browser.reload();
    check(shown()).isEmpty();
    check(browser.filesState).equals(TerminalListState.read);
  });

  test('a name that is taken is asked for after the rename it is of, and not '
      'where that was refused; the other file of that name can go', () async {
    for (final refused in [false, true]) {
      service.asked.clear();
      final asked = [
        browser.renameEntry(here(), named('tides.md'), 'ebb.md'),
        browser.renameEntry(here(), named('ebb.md'), 'watch.md'),
        browser.deleteEntry(here(), named('watch.md')),
      ];
      await pumpEventQueue();
      check(service.asked).deepEquals(['move tides.md']);
      await service.answer(refused: refused);
      if (!refused) await service.answer(refused: true);
      await service.answer(refused: true);
      await asked.wait;
      check(service.asked).deepEquals([
        'move tides.md',
        if (!refused) 'move ebb.md',
        'delete watch.md',
      ]);
      await browser.reload();
    }
  });

  test('what waits is not asked of a terminal that was left, and nothing '
      'waits for what that one was asked', () async {
    final harbour = gateway.selectedServer;
    for (final reads in [false, true]) {
      service.asked.clear();
      final rename = browser.renameEntry(here(), named('tides.md'), 'ebb.md');
      final ebb = named('ebb.md');
      final read = browser.readEntry(here(), ebb);
      final delete = browser.deleteEntry(here(), ebb);
      await pumpEventQueue();
      gateway.selectedServer = _server('quay');
      if (reads) {
        browser.startReading();
        check(await read).isNull();
        await delete;
        gateway.selectedServer = harbour;
        browser.startReading();
        await browser.reload();
        check(shown()).deepEquals(['docs', 'site', 'tides.md', 'watch.md']);
      }
      await service.answer();
      gateway.selectedServer = harbour;
      await (rename, read, delete).wait;
      check(service.asked).deepEquals(['move tides.md']);
      check(failures).isEmpty();
      browser.startReading();
      await browser.reload();
    }
  });

  test('what waits is asked in another folder too, and its refusal is '
      'told there', () async {
    final rename = browser.renameEntry(here(), named('tides.md'), 'ebb.md');
    final delete = browser.deleteEntry(here(), named('ebb.md'));
    await browser.navigateTo('/work/docs/');
    await service.answer();
    await service.answer(refused: true);
    await (rename, delete).wait;
    check(service.asked).deepEquals(['move tides.md', 'delete ebb.md']);
    check(failures).deepEquals([TerminalBrowserFailure.delete]);
    check(shown()).deepEquals(['plan.md']);
  });

  test(
    'what is asked of a name still on its way waits for it, and is not asked '
    'where that was refused',
    () async {
      for (final refused in [false, true]) {
        service.asked.clear();
        failures.clear();
        final rename = browser.renameEntry(here(), named('tides.md'), 'ebb.md');
        final delete = browser.deleteEntry(here(), named('ebb.md'));
        check(shown()).deepEquals(['docs', 'site', 'watch.md']);
        await pumpEventQueue();
        check(service.asked).deepEquals(['move tides.md']);
        await service.answer(refused: refused);
        if (refused) {
          await (rename, delete).wait;
          check(service.asked).deepEquals(['move tides.md']);
          check(shown()).deepEquals(['docs', 'site', 'tides.md', 'watch.md']);
          check(failures).deepEquals([
            TerminalBrowserFailure.rename,
            TerminalBrowserFailure.delete,
          ]);
        } else {
          await service.answer(refused: true);
          await (rename, delete).wait;
          check(service.asked).deepEquals(['move tides.md', 'delete ebb.md']);
          await browser.reload();
        }
      }
    },
  );

  test('a file still being renamed is read and downloaded once it is '
      'there', () async {
    for (final refused in [false, true]) {
      service.asked.clear();
      final rename = browser.renameEntry(here(), named('tides.md'), 'ebb.md');
      final ebb = named('ebb.md');
      final (read, downloaded) = (
        browser.readEntry(here(), ebb),
        browser.downloadEntry(here(), ebb),
      );
      await pumpEventQueue();
      check(service.asked).deepEquals(['move tides.md']);
      await service.answer(refused: refused);
      await rename;
      if (!refused) {
        await service.answer(refused: true);
        await service.answer(refused: true);
      }
      await (read, downloaded).wait;
      check(service.asked).deepEquals([
        'move tides.md',
        if (!refused) ...['read ebb.md', 'download ebb.md'],
      ]);
      await browser.reload();
    }
  });

  test('a folder still being made is opened once it is there', () async {
    final made = browser.createFolder(here(), 'logs');
    final opened = browser.navigateTo(named('logs').path);
    await pumpEventQueue();
    check(gateway.currentPath).equals('/work/');
    await service.answer();
    await (made, opened).wait;
    check(gateway.currentPath).equals('/work/logs/');
  });
}

final class _Service extends Mock implements TerminalService {
  final asked = <String>[];
  final _out = <Completer<void>>[];
  Completer<void>? _heldList;
  var listFails = false;

  Future<void> answer({bool refused = false}) async {
    await pumpEventQueue();
    final out = _out.removeAt(0);
    refused ? out.completeError(StateError('refused')) : out.complete();
    await pumpEventQueue();
  }

  Completer<void> holdNextList() => _heldList = Completer<void>();

  Future<void> _ask(String what, String path) {
    asked.add('$what ${path.split('/').last}');
    final out = Completer<void>();
    _out.add(out);
    return out.future;
  }

  @override
  Future<List<TerminalFileEntry>> listFiles(
    TerminalServerInfo server,
    String directory, {
    required String sessionScopeId,
  }) async {
    final held = _heldList;
    _heldList = null;
    if (held == null && listFails) throw StateError('away');
    await held?.future;
    if (directory == '/work/docs/') {
      return const [
        TerminalFileEntry(
          name: 'plan.md',
          path: '/work/docs/plan.md',
          isDirectory: false,
        ),
      ];
    }
    if (directory != '/work/') return const [];
    return [
      for (final folder in ['docs', 'site'])
        TerminalFileEntry(
          name: folder,
          path: '/work/$folder/',
          isDirectory: true,
        ),
      for (final file in ['tides.md', 'watch.md'])
        TerminalFileEntry(name: file, path: '/work/$file', isDirectory: false),
    ];
  }

  @override
  Future<List<TerminalListeningPort>> getListeningPorts(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async => const [];

  @override
  Future<void> setCwd(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) async {}

  @override
  Future<TerminalFileReadResult> readFile(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) => _ask('read', path).then((_) => throw StateError('not read here'));

  @override
  Future<TerminalDownloadedFile> downloadFile(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) => _ask('download', path).then((_) => throw StateError('not read here'));

  @override
  Future<void> moveEntry(
    TerminalServerInfo server,
    String source,
    String destination, {
    required String sessionScopeId,
  }) => _ask('move', source);

  @override
  Future<void> deleteEntry(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) => _ask('delete', path);

  @override
  Future<void> createDirectory(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) => _ask('make', path);
}

TerminalServerInfo _server(String id) => TerminalServerInfo(
  kind: TerminalServerKind.direct,
  selectionId: id,
  baseUrl: Uri.parse('https://terminal.example.test'),
);

final class _Platform extends Mock implements TerminalBrowserPlatformGateway {}

final class _Gateway extends Mock implements TerminalBrowserGateway {
  _Gateway(this.service);

  @override
  final TerminalService service;

  @override
  TerminalServerInfo selectedServer = _server('harbour');

  @override
  final sessionScopeId = 'scope';

  @override
  var currentPath = '/work/';

  @override
  var currentPathChosen = false;

  @override
  void setCurrentPath(String path, {bool chosen = false}) {
    currentPath = path;
    currentPathChosen = chosen;
  }

  @override
  TerminalList<TerminalFileEntry> files = const TerminalList();

  @override
  TerminalList<TerminalListeningPort> ports = const TerminalList();
}
