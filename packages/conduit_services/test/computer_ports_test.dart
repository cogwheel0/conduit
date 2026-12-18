@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A terminal's listening ports on the Mac: a preview where the server has
/// its port proxy, else (Open WebUI 0.14.2) the machine's own browser in the
/// Computer view. The server answers from loopback; every name is invented.
void main() {
  late _Server server;
  late ProviderContainer container;
  late TerminalsService terminals;
  late ComputerRpcService computer;

  Future<void> start({
    String? version,
    bool browser = true,
    bool late = false,
  }) async {
    server = await _Server.start(browser: browser);
    addTearDown(server.close);
    final api = ApiService(
      serverConfig: ServerConfig(id: 'home', name: 'Home', url: server.url),
      workerManager: WorkerManager(),
      authToken: 'token-a',
    );
    addTearDown(api.dispose);
    final account = Object();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => api),
        primaryAccountKindProvider.overrideWith(
          (ref) => PrimaryAccountKind.openWebUi,
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => account),
        // Off: it governs a chat's Computer, not a terminal's ports.
        computerEnabledProvider.overrideWithValue(false),
        activeServerProvider.overrideWith(
          (ref) async =>
              ServerConfig(id: 'home', name: 'Home', url: server.url),
        ),
        backendConfigProvider.overrideWith(
          () => _Config(
            BackendConfig(version: version, serverId: 'home'),
            late: late,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    await container.read(backendConfigProvider.future);
    terminals = TerminalsService(container);
    addTearDown(terminals.dispose);
    computer = ComputerRpcService(container, terminals: terminals);
    addTearDown(computer.dispose);
  }

  Future<String> attach([String serverId = 'bench']) async =>
      (await terminals.attach(TerminalAttach(serverId: serverId))).handle;

  test("a port opens in what the server version and the machine's browser "
      'allow', () async {
    for (final (version, browser, serverId, expected) in [
      ('0.14.2', true, 'bench', TerminalPortsOpen.computer),
      ('0.15.0', true, 'bench', TerminalPortsOpen.computer),
      ('0.14.2', false, 'bench', TerminalPortsOpen.listed),
      ('0.14.1', true, 'bench', TerminalPortsOpen.preview),
      (null, true, 'bench', TerminalPortsOpen.preview),
      // A direct terminal's own port proxy is not Open WebUI's.
      ('0.14.2', false, _Server.directId, TerminalPortsOpen.preview),
    ]) {
      await start(version: version, browser: browser);
      final attached = await terminals.attach(
        TerminalAttach(serverId: serverId.replaceAll('{url}', server.url)),
      );
      check(
        because: '$version, browser $browser, $serverId',
        attached.portsOpenIn,
      ).equals(expected);
      if (expected == TerminalPortsOpen.preview) {
        final preview = await terminals.previewPort(
          TerminalPortRef(handle: attached.handle, port: 5173),
        );
        check(preview.url).startsWith('http://127.0.0.1:');
      }
    }
  });

  test('a port opens in the Computer view when the server version is read '
      'only after sign-in', () async {
    await start(version: '0.14.2', late: true);
    final attached = await terminals.attach(
      const TerminalAttach(serverId: 'bench'),
    );
    check(attached.portsOpenIn).equals(TerminalPortsOpen.computer);
  });

  test("a port opens a new tab at its address in the machine's browser, "
      "in the terminal's own scope", () async {
    await start(version: '0.14.2');
    final handle = await attach();

    final view = await computer.open(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.browser,
        port: 5173,
      ),
    );

    check(view.state).equals(ComputerViewState.live);
    check(view.tabId).equals('tab-new');
    check(view.streamUrl).isNotNull().startsWith('ws://127.0.0.1:');
    check(server.created).deepEquals([
      {'url': 'http://localhost:5173/'},
    ]);
    // The pane's scope is no saved chat, so its browser names none.
    check(server.sessionIds.toSet()).deepEquals({null});

    // The same port again watches the same tab: none is made.
    await computer.close(view.handle!);
    final again = await computer.open(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.browser,
        port: 5173,
      ),
    );
    check(again.tabId).equals('tab-new');
    check(server.created).length.equals(1);

    // Open Terminal 0.19 lists no tabs; the call still goes to the handle's
    // machine.
    await check(computer.tabs('', terminalHandle: handle)).throws<RpcError>();
    check(server.browserRequests).contains('browser/tabs');
    await computer.closeTab(
      ComputerTabRef(terminalHandle: handle, tabId: 'tab-new'),
    );
    check(server.closed).deepEquals(['tab-new']);
    final status = await computer.status('', terminalHandle: handle);
    check(status.browser).isTrue();
  });

  test('a port open that names no valid port or terminal asks nothing of '
      'the machine', () async {
    await start(version: '0.14.2');
    final handle = await attach();
    final detached = await attach();
    await terminals.detach(detached);
    Future<void> refused(ComputerOpen request, String code) async {
      await check(computer.open(request))
          .throws<RpcError>((e) => e.has((e) => e.code, 'code').equals(code));
    }

    const browser = ComputerSurfaceKind.browser;
    const invalid = ConduitErrorCodes.invalidParams;
    for (final port in [0, -1, 65536]) {
      await refused(
        ComputerOpen(terminalHandle: handle, surface: browser, port: port),
        invalid,
      );
    }
    await refused(
      ComputerOpen(
        terminalHandle: handle,
        surface: ComputerSurfaceKind.desktop,
        port: 5173,
      ),
      invalid,
    );
    await refused(
      ComputerOpen(
        terminalHandle: handle,
        surface: browser,
        port: 5173,
        newTab: true,
      ),
      invalid,
    );
    await refused(
      ComputerOpen(
        chatId: 'chat-harbour',
        terminalHandle: handle,
        surface: browser,
      ),
      invalid,
    );
    await refused(
      ComputerOpen(terminalHandle: detached, surface: browser, port: 5173),
      ConduitErrorCodes.notFound,
    );
    check(server.browserRequests).isEmpty();
  });
}

final class _Config extends BackendConfigNotifier {
  _Config(this._config, {this.late = false});

  final BackendConfig _config;

  /// Nothing until refreshed, as a first sign-in's cache has.
  final bool late;

  @override
  Future<BackendConfig?> build() async => late ? null : _config;

  @override
  Future<void> refresh() async => state = AsyncData(_config);
}

/// Open WebUI with one machine ("bench"), and a direct terminal of the
/// account's own at `/direct`.
final class _Server {
  _Server._(this._http, this.browser);

  /// The direct terminal's id: its address.
  static const String directId = '{url}/direct';

  final HttpServer _http;
  final bool browser;

  /// The bodies of the tabs made, in order.
  final List<Object?> created = <Object?>[];

  /// The tabs closed, in order.
  final List<String> closed = <String>[];

  /// The chat each request to the machine's browser named
  /// (`X-Session-Id`).
  final List<String?> sessionIds = <String?>[];

  /// The paths of the requests to the machine's browser.
  final List<String> browserRequests = <String>[];

  String get url => 'http://127.0.0.1:${_http.port}';

  static Future<_Server> start({required bool browser}) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = _Server._(http, browser);
    http.listen((request) => unawaited(server._handle(request)));
    return server;
  }

  Future<void> close() => _http.close(force: true);

  Map<String, dynamic> _tab(String id) => <String, dynamic>{
    'id': id,
    'token': 'view-ticket',
    'chrome_available': true,
    'mode': 'chrome',
    'url': 'http://localhost:5173/',
  };

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final response = request.response;
    final text = await utf8.decoder.bind(request).join();
    const machine = '/api/v1/machines/bench/';
    Object? body;
    if (path.startsWith(machine)) {
      final rest = path.substring(machine.length);
      if (rest.startsWith('browser/')) {
        browserRequests.add(rest);
        sessionIds.add(request.headers.value('x-session-id'));
      }
      body = switch ((request.method, rest)) {
        ('GET', 'api/config') => <String, dynamic>{
          'features': <String, dynamic>{'terminal': true, 'browser': browser},
        },
        ('GET', 'files/cwd') => <String, dynamic>{'cwd': '/home/bench'},
        ('POST', 'browser/sessions') => () {
          created.add(jsonDecode(text));
          return <String, dynamic>{..._tab('tab-new'), 'mode': 'proxy'};
        }(),
        ('GET' || 'PATCH', 'browser/sessions/tab-new')
            when !closed.contains('tab-new') =>
          _tab('tab-new'),
        ('DELETE', 'browser/sessions/tab-new') => () {
          closed.add('tab-new');
          return <String, dynamic>{};
        }(),
        _ => null,
      };
    } else {
      body = switch ((request.method, path)) {
        ('GET', '/api/v1/users/user/settings') => <String, dynamic>{
          'ui': <String, dynamic>{
            'terminalServers': [
              <String, dynamic>{'url': '$url/direct', 'name': 'Pocket'},
            ],
          },
        },
        ('GET', '/api/v1/machines/') => [
          <String, dynamic>{'id': 'bench', 'name': 'Bench'},
        ],
        ('GET', '/direct/api/config') => <String, dynamic>{
          'features': <String, dynamic>{'terminal': true},
        },
        ('GET', '/direct/files/cwd') => <String, dynamic>{'cwd': '/'},
        _ => null,
      };
    }
    if (body == null) {
      response.statusCode = HttpStatus.notFound;
    } else {
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode(body));
    }
    await response.close();
  }
}
