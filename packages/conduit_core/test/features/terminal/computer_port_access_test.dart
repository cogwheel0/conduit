import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/computer_port_access.dart';
import 'package:conduit_core/features/terminal/services/computer_service.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// A terminal's ports in the Computer viewer, against a direct terminal on
/// loopback whose browser makes tabs `tab-1`, `tab-2`, … at the port asked
/// for. Every name is invented.
void main() {
  late HttpServer http;
  late ComputerService service;
  late List<(String, String)> requests;
  late List<String> made;
  late List<String> closed;
  late Set<String> moved;
  var setting = true;
  var failMaking = false;
  var failReading = false;

  setUp(() async {
    requests = [];
    made = [];
    closed = [];
    moved = {};
    setting = true;
    failMaking = failReading = false;
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final url = 'http://127.0.0.1:${http.port}';
    final api = ApiService(
      serverConfig: ServerConfig(id: 'fixture', name: 'Fixture', url: url),
      authToken: 'synthetic-webui-token',
      workerManager: WorkerManager(),
    );
    addTearDown(api.dispose);
    service = ComputerService(
      TerminalService(api),
      TerminalServerInfo(
        kind: TerminalServerKind.direct,
        selectionId: 'fixture',
        baseUrl: Uri.parse(url),
        apiKey: 'synthetic-terminal-key',
      ),
      'sidebar-terminal',
    );
    http.listen((request) async {
      await utf8.decoder.bind(request).join();
      final path = request.uri.path;
      requests.add((request.method, path));
      final id = path.split('/').last;
      final String body;
      if ((request.method == 'POST' && failMaking) ||
          (request.method == 'GET' && failReading)) {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        body = '{}';
      } else if (request.method == 'POST') {
        made.add('tab-${made.length + 1}');
        body = _tab(made.last);
      } else if (made.contains(id) && !closed.contains(id)) {
        if (request.method == 'DELETE') closed.add(id);
        body = _tab(id, port: moved.contains(id) ? 8080 : 5173);
      } else {
        request.response.statusCode = HttpStatus.notFound;
        body = '{}';
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(body);
      await request.response.close();
    });
  });
  tearDown(() => http.close(force: true));

  ComputerPortAccess access() => ComputerPortAccess(settingOn: () => setting);
  Future<ComputerPortOpen> open(ComputerPortAccess ports) => ports.open(
    service,
    terminal: 'pane-1',
    port: 5173,
    proceed: () {},
    mayCleanUp: () => true,
  );

  test('a second open of a port waits until the first is committed, then '
      'watches its tab', () async {
    final ports = access();
    final first = await open(ports);
    expect(first.made, 'tab-1');
    final asked = requests.length;
    var secondWent = false;
    final second = ports.open(
      service,
      terminal: 'pane-1',
      port: 5173,
      proceed: () => secondWent = true,
      mayCleanUp: () => true,
    );
    await pumpEventQueue();
    // Its turn would have come before any request of its own.
    expect(secondWent, isFalse, reason: 'the second went on early');
    expect(requests.length, asked);
    first.commit();
    final watched = await second;
    expect(watched.connection.browserSession!.id, 'tab-1');
    expect(watched.made, isNull);
    expect(made, ['tab-1']);
  });

  test("an abandoned open closes the tab it made, which no other open is "
      'offered', () async {
    final ports = access();
    final first = await open(ports);
    final second = open(ports);
    await first.abandon(mayCleanUp: () => true);
    expect(closed, ['tab-1']);
    final other = await second;
    expect(other.connection.browserSession!.id, 'tab-2');
    other.commit();
    expect(ports.isPortTab('pane-1', 'tab-2'), isTrue);
    expect(ports.isPortTab('pane-1', 'tab-1'), isFalse);
  });

  test('a tab found again is never closed when its open is abandoned, nor '
      'one made when cleanup may not reach the machine', () async {
    final ports = access();
    (await open(ports)).commit();
    final again = await open(ports);
    expect(again.made, isNull);
    await again.abandon(mayCleanUp: () => true);
    expect(closed, isEmpty);
    expect(ports.isPortTab('pane-1', 'tab-1'), isTrue);

    ports.clear();
    final unreachable = await open(ports);
    await unreachable.abandon(mayCleanUp: () => false);
    expect(closed, isEmpty);
  });

  test('an abandoned open that found the last tab gone leaves it no longer '
      "the port's", () async {
    final ports = access();
    (await open(ports)).commit();
    closed.add('tab-1');
    final replacing = await open(ports);
    expect(replacing.made, 'tab-2');
    await replacing.abandon(mayCleanUp: () => true);
    expect(ports.isPortTab('pane-1', 'tab-1'), isFalse);
    expect(ports.isPortTab('pane-1', 'tab-2'), isFalse);
    // Nothing is asked of the gone tab again.
    requests.clear();
    await open(ports);
    expect(requests.map((request) => request.$1), ['POST', 'PATCH']);
  });

  test('an open settles once, and commits nothing from before the account '
      'changed or once its tab was closed meanwhile', () async {
    final ports = access();
    // Abandoned twice at once: its tab is closed once.
    final twice = await open(ports);
    await Future.wait([
      twice.abandon(mayCleanUp: () => true),
      twice.abandon(mayCleanUp: () => true),
    ]);
    twice.commit();
    expect(requests.where((r) => r.$1 == 'DELETE'), hasLength(1));
    expect(ports.isPortTab('pane-1', 'tab-1'), isFalse);

    final stale = await open(ports);
    ports.clear();
    stale.commit();
    expect(ports.isPortTab('pane-1', 'tab-2'), isFalse);

    // A tab closed in its browser, through any terminal there; another
    // machine's tab of the same id is another tab.
    final shut = await open(ports);
    ComputerService direct(String id, String address, String scope) =>
        ComputerService(
          service.terminal,
          TerminalServerInfo(
            kind: TerminalServerKind.direct,
            selectionId: id,
            baseUrl: Uri.parse(address),
            apiKey: 'synthetic-terminal-key',
          ),
          scope,
        );
    final elsewhere = direct(
      'elsewhere',
      'http://127.0.0.1:9',
      'sidebar-terminal',
    );
    ports.forget(elsewhere, 'tab-3');
    expect(shut.closed, isFalse);
    // A saved chat's browser is its own; any other scope is the machine's
    // one browser, whatever the host calls it.
    final chat = ComputerService(service.terminal, service.server, 'chat-1');
    ports.forget(chat, 'tab-3');
    expect(shut.closed, isFalse);
    // The same address with a trailing slash, saved as another entry, and
    // a draft's scope: the same browser.
    final same = direct(
      'fixture-again',
      '${service.server.baseUrl}/',
      'local:draft-1',
    );
    ports.forget(same, 'tab-3');
    expect(shut.closed, isTrue);
    shut.commit();
    expect(ports.isPortTab('pane-1', 'tab-3'), isFalse);
    final next = await open(ports);
    expect(next.closed, isFalse);
    next.commit();

    // A close in the next account is not one in the last: an open of the
    // last still under way does not make it count for the next one's.
    final pending = await open(ports);
    final upcoming = 'tab-${made.length + 1}';
    // A close begun in the last account, which finishes in the next.
    final lastClosed = ports.closing(service, upcoming);
    ports.clear();
    ports.forget(service, upcoming);
    final fresh = await ports.open(
      service,
      terminal: 'pane-1',
      port: 3000,
      proceed: () {},
      mayCleanUp: () => true,
    );
    expect(fresh.connection.browserSession!.id, upcoming);
    expect(fresh.closed, isFalse);
    fresh.commit();
    expect(ports.isPortTab('pane-1', upcoming), isTrue);
    lastClosed();
    expect(ports.isPortTab('pane-1', upcoming), isTrue);
    pending.commit();
  });

  test("a port's tab found gone or off the port is no longer the port's, "
      'even when making its replacement fails; one the machine could not '
      'say of stays', () async {
    final ports = access();
    for (final how in ['moved', 'gone']) {
      (await open(ports)).commit();
      final tab = made.last;
      if (how == 'moved') {
        moved.add(tab);
      } else {
        closed.add(tab);
      }
      failMaking = true;
      await expectLater(open(ports), throwsA(isA<DioException>()));
      failMaking = false;
      expect(ports.isPortTab('pane-1', tab), isFalse, reason: how);
      setting = false;
      expect(ports.allowsClose('pane-1', tab), isFalse, reason: how);
      expect(ports.showsTab('pane-1', tab), isFalse, reason: how);
      setting = true;
    }
    (await open(ports)).commit();
    final kept = made.last;
    failReading = true;
    await expectLater(open(ports), throwsA(isA<DioException>()));
    failReading = false;
    expect(ports.isPortTab('pane-1', kept), isTrue);
  });

  test(
    "an open whose turn comes once it is no longer wanted asks nothing",
    () async {
      final ports = access();
      final first = await open(ports);
      final second = ports.open(
        service,
        terminal: 'pane-1',
        port: 5173,
        proceed: () => throw StateError('gone'),
        mayCleanUp: () => true,
      );
      final asked = requests.length;
      first.commit();
      await expectLater(second, throwsStateError);
      expect(requests.length, asked);
      // Its turn is over: the next open goes ahead.
      final next = await open(ports);
      expect(next.connection.browserSession!.id, 'tab-1');
    },
  );

  test(
    "with the Computer setting off a terminal shows its ports' tabs only",
    () async {
      final ports = access();
      (await open(ports)).commit();
      const desktop = ComputerSurface.desktop,
          browser = ComputerSurface.browser;
      for (final on in [true, false]) {
        setting = on;
        expect(ports.allowsSurface(desktop, newTab: false), on);
        expect(ports.allowsSurface(browser, newTab: true), on);
        expect(ports.allowsSurface(browser, newTab: false), isTrue);
        expect(ports.allowsListing, on);
        expect(ports.allowsClose('pane-1', 'tab-1'), isTrue);
        expect(ports.allowsClose('pane-1', 'tab-elsewhere'), on);
        expect(ports.showsTab('pane-1', 'tab-elsewhere'), on);
        expect(ports.offersDesktop(true), on);
      }
      expect(ports.needsSetting('pane-1', browser, 'tab-1'), isFalse);
      expect(ports.needsSetting('pane-1', browser, 'tab-elsewhere'), isTrue);
      expect(ports.needsSetting('pane-1', desktop, null), isTrue);
      expect(ports.needsSetting('pane-2', browser, 'tab-1'), isTrue);
      // A terminal named like another with more after it is another.
      final nested = await ports.open(
        service,
        terminal: 'pane-1|nested',
        port: 5173,
        proceed: () {},
        mayCleanUp: () => true,
      );
      nested.commit();
      expect(ports.isPortTab('pane-1', 'tab-2'), isFalse);
      setting = false;
      expect(ports.showsTab('pane-1', 'tab-2'), isFalse);
      // Both terminals are in one browser: a tab closed there is gone for
      // each of them.
      ports.forget(service, 'tab-1');
      expect(ports.isPortTab('pane-1', 'tab-1'), isFalse);
      expect(ports.isPortTab('pane-1|nested', 'tab-2'), isTrue);
      ports.forget(service, 'tab-2');
      expect(ports.isPortTab('pane-1|nested', 'tab-2'), isFalse);
    },
  );
}

String _tab(String id, {int port = 5173}) => jsonEncode({
  'id': id,
  'url': 'http://localhost:$port/',
  'token': 'synthetic-ticket',
  'chrome_available': true,
  'mode': 'chrome',
});
