import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/computer_service.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  test('only explicit boolean capability flags enable Computer', () {
    for (final value in [
      null,
      {},
      {
        'features': {'terminal': true},
      },
      {
        'features': {'browser': 'true', 'desktop': 1},
      },
    ]) {
      expect(ComputerCapabilities.fromJson(value).available, isFalse);
    }
    expect(
      ComputerCapabilities.fromJson({
        'features': {'browser': true},
      }).preferred,
      ComputerSurface.browser,
    );
  });

  late HttpServer http;
  late ComputerService service;
  final requests =
      <
        ({
          String path,
          String method,
          String? scope,
          String? auth,
          Object? data,
        })
      >[];
  late Future<void> Function(HttpRequest) respond;

  setUp(() async {
    requests.clear();
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final url = 'http://127.0.0.1:${http.port}/nested';
    final api = ApiService(
      serverConfig: ServerConfig(
        id: 'fixture',
        name: 'Fixture',
        url: url,
        customHeaders: {
          'Cookie':
              'CF_Authorization=synthetic-proxy; token=private-webui-cookie',
          'X-Proxy-Credential': 'synthetic-header',
        },
      ),
      authToken: 'synthetic-webui-token',
      workerManager: WorkerManager(),
    );
    service = ComputerService(
      TerminalService(api),
      TerminalServerInfo(
        kind: TerminalServerKind.direct,
        selectionId: 'fixture',
        baseUrl: Uri.parse(url),
        apiKey: 'synthetic-terminal-key',
      ),
      'chat-fixture',
    );
    respond = (request) async {
      request.response.write('{}');
    };
    http.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add((
        path: request.uri.path,
        method: request.method,
        scope: request.headers.value('X-Session-Id'),
        auth: request.headers.value('Authorization'),
        data: body.isEmpty ? null : jsonDecode(body),
      ));
      request.response.headers.contentType = ContentType.json;
      await respond(request);
      await request.response.close();
    });
  });
  tearDown(() => http.close(force: true));

  test(
    'desktop uses scoped HTTP and first-message auth, preserving base path',
    () async {
      respond = (request) async {
        request.response.write('{"transport":"frames"}');
      };
      final connection = (await service.open(ComputerSurface.desktop))!;
      expect(requests.single.path, '/nested/desktop');
      expect(requests.single.scope, 'chat-fixture');
      expect(requests.single.auth, 'Bearer synthetic-terminal-key');
      expect(connection.streamUri.path, '/nested/desktop/stream');
      expect(connection.streamUri.scheme, 'ws');
      expect(connection.streamUri.query, isEmpty);
      expect(connection.token, 'synthetic-terminal-key');
      expect(connection.chatId, 'chat-fixture');
      expect(connection.proxyCookies, isEmpty);
      expect(connection.proxyHeaders, isEmpty);
    },
  );

  test(
    'legacy terminals are hidden; authentication failures are not capabilities',
    () async {
      respond = (request) async {
        request.response.statusCode = 404;
      };
      expect((await service.capabilities()).available, isFalse);
      respond = (request) async {
        request.response.statusCode = 401;
      };
      await expectLater(service.capabilities(), throwsA(isA<DioException>()));
      expect(
        requests.every((request) => request.path == '/nested/api/config'),
        isTrue,
      );
    },
  );

  test('system desktop uses the authenticated Open WebUI proxy', () async {
    final proxy = ComputerService(
      service.terminal,
      TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'terminal-fixture',
        systemServerId: 'terminal-fixture',
        baseUrl: Uri.parse(
          'http://127.0.0.1:${http.port}/nested/api/v1/terminals/terminal-fixture',
        ),
      ),
      'chat-fixture',
    );
    respond = (request) async {
      request.response.write('{"transport":"frames"}');
    };
    final connection = (await proxy.open(ComputerSurface.desktop))!;
    expect(
      requests.single.path,
      '/nested/api/v1/terminals/terminal-fixture/desktop',
    );
    expect(requests.single.auth, 'Bearer synthetic-webui-token');
    expect(requests.single.scope, 'chat-fixture');
    expect(connection.token, 'synthetic-webui-token');
    expect(connection.proxyCookies, {'CF_Authorization': 'synthetic-proxy'});
    expect(connection.proxyHeaders, {'X-Proxy-Credential': 'synthetic-header'});
    expect(
      connection.toViewerConfig().toString(),
      isNot(contains('synthetic-header')),
    );
    expect(connection.toViewerConfig(), isNot(contains('proxyCookies')));
    // The relay authenticates the stream: the viewer holds no account token.
    expect(connection.toViewerConfig(), isNot(contains('token')));
    expect(
      jsonEncode(connection.toViewerConfig()),
      isNot(contains('synthetic-webui-token')),
    );
    expect(connection.streamUri.query, isEmpty);
    expect(
      connection.streamUri.path,
      '/nested/api/v1/terminals/terminal-fixture/desktop/stream',
    );
  });

  test('browser stream gets only its own system proxy cookies', () async {
    final proxy = ComputerService(
      service.terminal,
      TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'terminal-fixture',
        systemServerId: 'terminal-fixture',
        baseUrl: Uri.parse('http://127.0.0.1:${http.port}/nested'),
      ),
      'chat-fixture',
    );
    respond = (request) async => request.response.write(
      request.uri.path.endsWith('/tabs')
          ? '{"current_session_id":"tab"}'
          : '{"id":"tab","token":"ticket","chrome_available":true}',
    );
    final connection = (await proxy.open(ComputerSurface.browser))!;
    expect(connection.proxyCookies, {'CF_Authorization': 'synthetic-proxy'});
    expect(connection.proxyHeaders, {'X-Proxy-Credential': 'synthetic-header'});
    expect(
      connection.toViewerConfig().toString(),
      isNot(contains('synthetic-header')),
    );
    expect(connection.token, isNull);
    expect(
      connection.toViewerConfig().toString(),
      isNot(contains('synthetic-proxy')),
    );
  });

  test('watching an empty browser never creates a session', () async {
    respond = (request) async =>
        request.response.write('{"tabs":[],"current_session_id":null}');
    expect(await service.open(ComputerSurface.browser), isNull);
    expect(requests.map((request) => request.method), ['GET']);
  });

  test('watching a proxy tab does not activate or select it', () async {
    respond = (request) async => request.response.write(
      request.uri.path.endsWith('/tabs')
          ? '{"current_session_id":"proxy-tab"}'
          : '{"id":"proxy-tab","token":"synthetic-ticket","chrome_available":true,"mode":"proxy"}',
    );
    final connection = (await service.open(ComputerSurface.browser))!;
    expect(connection.requiresBrowserActivation, isTrue);
    expect(requests.map((request) => request.method), ['GET', 'GET']);
  });

  for (final outcome in [
    'empty',
    'replacement',
    'removed',
    'unauthorized',
    'missing',
    // Refused once its tab answers 404: the listing is not read again.
    'refused',
  ]) {
    test('a tab closed during attachment handles $outcome', () async {
      var lists = 0;
      respond = (request) async {
        if (request.uri.path.endsWith('/tabs')) {
          lists++;
          if (lists > 1 && outcome == 'removed') {
            request.response.statusCode = 404;
          } else {
            request.response.write(
              jsonEncode({
                'current_session_id': lists == 1
                    ? 'closed'
                    : (outcome == 'empty' ? null : 'next'),
              }),
            );
          }
        } else if (request.uri.path.endsWith('/next') &&
            outcome == 'replacement') {
          request.response.write(
            jsonEncode({
              'id': 'next',
              'token': 'synthetic-ticket',
              'chrome_available': true,
              'mode': 'chrome',
            }),
          );
        } else {
          request.response.statusCode = outcome == 'unauthorized' ? 401 : 404;
        }
      };
      if (outcome == 'refused') {
        var asked = 0;
        await expectLater(
          service.open(
            ComputerSurface.browser,
            proceed: () {
              if (++asked == 2) throw StateError('gone');
            },
          ),
          throwsStateError,
        );
        expect(asked, 2);
        expect(lists, 1);
        expect(requests, hasLength(2));
        return;
      }
      if (outcome == 'empty') {
        expect(await service.open(ComputerSurface.browser), isNull);
      } else if (outcome == 'replacement') {
        final connection = await service.open(ComputerSurface.browser);
        expect(connection?.browserSession?.id, 'next');
      } else {
        await expectLater(
          service.open(ComputerSurface.browser),
          throwsA(
            isA<DioException>().having(
              (error) => error.response?.statusCode,
              'status',
              outcome == 'unauthorized' ? 401 : 404,
            ),
          ),
        );
      }
      expect(lists, outcome == 'unauthorized' ? 1 : 2);
      // Reads only: a listing gone is asked of `browser/manage`'s view, which
      // changes nothing.
      expect(
        requests.every(
          (request) =>
              request.method == 'GET' ||
              (request.path.endsWith('/browser/manage') &&
                  (request.data as Map)['method'] == 'view'),
        ),
        isTrue,
      );
      expect(requests.length, lessThanOrEqualTo(4));
    });
  }

  test('on Open Terminal 0.19.3 and later, which has no `browser/tabs`, the '
      "tabs and the current one come from `browser/manage`'s view, asked "
      'first from then on', () async {
    var listing = true;
    var empty = false;
    respond = (request) async {
      final path = request.uri.path;
      if (path.endsWith('/browser/tabs')) {
        if (listing) {
          request.response.write(
            '{"current_session_id":"tab-b","tabs":[{"session_id":"tab-b",'
            '"url":"http://localhost:5173/","title":"Bench","selected":true}]}',
          );
        } else {
          request.response.statusCode = 404;
        }
      } else if (path.endsWith('/browser/manage')) {
        if (listing) {
          request.response.statusCode = 404;
        } else {
          request.response.write(
            empty
                ? '{"tabs":[]}'
                : '{"tabs":[{"session_id":"tab-a","url":"http://localhost:3000/",'
                      '"title":"Notes","active":false},{"session_id":"tab-b",'
                      '"url":"http://localhost:5173/","title":"Bench",'
                      '"active":true}],"session_id":"tab-b","url":'
                      '"http://localhost:5173/","title":"Bench","snapshot":"- main"}',
          );
        }
      } else {
        request.response.write(
          '{"id":"tab-b","token":"synthetic-ticket","chrome_available":true,'
          '"mode":"chrome"}',
        );
      }
    };
    String asked(int from) => [
      for (final request in requests.skip(from))
        '${request.method} ${request.path.replaceFirst('/nested/', '')}',
    ].join(', ');

    // An older machine: `browser/tabs`, as before.
    var tabs = await service.browserTabs();
    expect(tabs.single.id, 'tab-b');
    expect(asked(0), 'GET browser/tabs');

    // Upgraded: the view, then only the view.
    listing = false;
    var from = requests.length;
    tabs = await service.browserTabs();
    expect(
      [for (final tab in tabs) (tab.id, tab.title, tab.url, tab.selected)],
      [
        ('tab-a', 'Notes', 'http://localhost:3000/', false),
        ('tab-b', 'Bench', 'http://localhost:5173/', true),
      ],
    );
    expect(asked(from), 'GET browser/tabs, POST browser/manage');
    expect(requests.last.data, {'method': 'view'});
    expect(requests.last.scope, 'chat-fixture');
    from = requests.length;
    final connection = await service.open(ComputerSurface.browser);
    expect(connection?.browserSession?.id, 'tab-b');
    expect(asked(from), 'POST browser/manage, GET browser/sessions/tab-b');
    // Its heartbeat renews the watched tab by its id, never by the view,
    // which reads the whole page.
    from = requests.length;
    await service.keepAlive(connection!);
    expect(asked(from), 'GET browser/sessions/tab-b');
    empty = true;
    expect(await service.open(ComputerSurface.browser), isNull);
    expect(await service.browserTabs(), isEmpty);

    // Downgraded again: `browser/tabs` once the view is gone.
    listing = true;
    from = requests.length;
    expect((await service.browserTabs()).single.id, 'tab-b');
    expect(asked(from), 'POST browser/manage, GET browser/tabs');
  });

  test('a heartbeat that finds no `browser/tabs` renews the watched tab by '
      'its id, then and from then on', () async {
    respond = (request) async {
      if (request.uri.path.endsWith('/browser/tabs')) {
        request.response.statusCode = 404;
      } else {
        request.response.write(
          '{"id":"tab-b","token":"synthetic-ticket","chrome_available":true,'
          '"mode":"chrome"}',
        );
      }
    };
    final connection = await service.selectBrowserTab('tab-b');
    requests.clear();
    await service.keepAlive(connection);
    await service.keepAlive(connection);
    expect(
      [for (final request in requests) '${request.method} ${request.path}'],
      [
        'GET /nested/browser/tabs',
        'GET /nested/browser/sessions/tab-b',
        'GET /nested/browser/sessions/tab-b',
      ],
    );
  });

  test('machines behind one address keep a route each: one per model, per '
      "chat for a chat's machine, and per account", () async {
    // The machine at the address lists no tabs at `browser/tabs`.
    respond = (request) async {
      final path = request.uri.path;
      if (path.endsWith('/browser/tabs')) {
        request.response.statusCode = 404;
      } else if (path.endsWith('/browser/manage')) {
        request.response.write('{"tabs":[]}');
      } else {
        request.response.write(
          '{"id":"tab-b","token":"synthetic-ticket","chrome_available":true,'
          '"mode":"chrome"}',
        );
      }
    };
    TerminalServerInfo machine({String? model, bool perChat = false}) =>
        TerminalServerInfo(
          kind: TerminalServerKind.direct,
          selectionId: 'fixture',
          baseUrl: service.server.baseUrl,
          apiKey: 'synthetic-terminal-key',
          requiresModelContext: model != null,
          modelId: model,
          requiresSavedChatContext: perChat,
        );
    // One learns the view; each other instance still asks `browser/tabs`
    // first, as its Open Terminal may be another version.
    await ComputerService(
      service.terminal,
      machine(model: 'model-a'),
      'chat-fixture',
    ).browserTabs();
    await ComputerService(
      service.terminal,
      machine(perChat: true),
      'chat-fixture',
    ).browserTabs();
    final connection = await service.selectBrowserTab('tab-b');
    for (final (name, other) in [
      (
        'another model',
        ComputerService(
          service.terminal,
          machine(model: 'model-b'),
          'chat-fixture',
        ),
      ),
      (
        "another chat's",
        ComputerService(service.terminal, machine(perChat: true), 'chat-other'),
      ),
      (
        'another account',
        ComputerService(
          TerminalService(service.terminal.api),
          machine(model: 'model-a'),
          'chat-fixture',
        ),
      ),
    ]) {
      requests.clear();
      await other.keepAlive(connection);
      expect(requests.first.path, '/nested/browser/tabs', reason: name);
    }
    // The same instance remembers it.
    requests.clear();
    await ComputerService(
      service.terminal,
      machine(model: 'model-a'),
      'chat-other',
    ).keepAlive(connection);
    expect(requests.single.path, '/nested/browser/sessions/tab-b');
  });

  test("a heartbeat's late answer does not undo a newer decision on where "
      'the machine lists its tabs', () async {
    var hasTabs = false, hasView = true, held = false;
    final release = Completer<void>();
    final heldAsked = Completer<void>();
    respond = (request) async {
      final path = request.uri.path;
      if (path.endsWith('/browser/tabs')) {
        // Decided as asked, answered once released.
        final missing = !hasTabs;
        if (!held) {
          held = true;
          heldAsked.complete();
          await release.future;
        }
        if (missing) {
          request.response.statusCode = 404;
        } else {
          request.response.write('{"current_session_id":null,"tabs":[]}');
        }
      } else if (path.endsWith('/browser/manage')) {
        if (hasView) {
          request.response.write('{"tabs":[]}');
        } else {
          request.response.statusCode = 404;
        }
      } else {
        request.response.write(
          '{"id":"tab-b","token":"synthetic-ticket","chrome_available":true,'
          '"mode":"chrome"}',
        );
      }
    };
    final connection = await service.selectBrowserTab('tab-b');
    // A heartbeat asks `browser/tabs`, which the machine (0.19.3) has not.
    final late = service.keepAlive(connection);
    await heldAsked.future;
    // Meanwhile a list learns the view, then the machine is downgraded and
    // the next list learns `browser/tabs` again.
    await service.browserTabs();
    hasTabs = true;
    hasView = false;
    await service.browserTabs();
    // The heartbeat's 404 comes now, after that decision.
    release.complete();
    await late;
    requests.clear();
    await service.keepAlive(connection);
    expect(
      [for (final request in requests) '${request.method} ${request.path}'],
      ['GET /nested/browser/tabs'],
    );
  });

  test('a heartbeat whose view has gone while `browser/tabs` was on its way '
      'renews nothing by id', () async {
    respond = (request) async {
      if (request.uri.path.endsWith('/browser/tabs')) {
        request.response.statusCode = 404;
      } else {
        request.response.write(
          '{"id":"tab-b","token":"synthetic-ticket","chrome_available":true,'
          '"mode":"chrome"}',
        );
      }
    };
    final connection = await service.selectBrowserTab('tab-b');
    requests.clear();
    await expectLater(
      service.keepAlive(
        connection,
        proceed: () => throw StateError('the view has closed'),
      ),
      throwsStateError,
    );
    expect(
      [for (final request in requests) '${request.method} ${request.path}'],
      ['GET /nested/browser/tabs'],
    );
  });

  test('a watch, and a Tabs list, that find no `browser/tabs` ask whether '
      "they may go on before they ask `browser/manage`'s view", () async {
    respond = (request) async {
      if (request.uri.path.endsWith('/browser/tabs')) {
        request.response.statusCode = 404;
      } else {
        request.response.write('{"tabs":[]}');
      }
    };
    for (final (name, list) in [
      (
        'watch',
        (void Function() proceed) =>
            service.open(ComputerSurface.browser, proceed: proceed),
      ),
      // The Tabs sheet closed while `browser/tabs` was on its way.
      (
        'tabs',
        (void Function() proceed) => service.browserTabs(proceed: proceed),
      ),
    ]) {
      requests.clear();
      var asked = 0;
      await expectLater(
        list(() {
          asked++;
          throw StateError('gone');
        }),
        throwsStateError,
        reason: name,
      );
      expect(asked, 1, reason: name);
      expect(
        [for (final request in requests) request.path],
        ['/nested/browser/tabs'],
        reason: name,
      );
    }
  });

  test('watching needs only the current tab: a tab the list cannot read does '
      'not stop it', () async {
    respond = (request) async => request.response.write(
      request.uri.path.endsWith('/tabs')
          ? '{"current_session_id":"agent-tab","tabs":[{"title":"no id"}]}'
          : '{"id":"agent-tab","token":"scoped-capability",'
                '"chrome_available":true,"mode":"chrome"}',
    );
    final connection = await service.open(ComputerSurface.browser);
    expect(connection?.browserSession?.id, 'agent-tab');
    // The Tabs list itself is refused, as before.
    await expectLater(service.browserTabs(), throwsFormatException);
  });

  test('a listing that fails for another reason than a missing route is not '
      'asked of the other route', () async {
    for (final (tabsStatus, manageStatus, expected, asked) in [
      (500, 200, 500, ['GET browser/tabs']),
      (401, 200, 401, ['GET browser/tabs']),
      // The current tab's Chrome is gone (Open Terminal 0.19.4's view).
      (404, 409, 409, ['GET browser/tabs', 'POST browser/manage']),
      // Neither route: the machine's own answer for the first.
      (404, 404, 404, ['GET browser/tabs', 'POST browser/manage']),
    ]) {
      requests.clear();
      respond = (request) async {
        request.response.statusCode = request.uri.path.endsWith('/tabs')
            ? tabsStatus
            : manageStatus;
        request.response.write('{"tabs":[]}');
      };
      await expectLater(
        service.browserTabs(),
        throwsA(
          isA<DioException>().having(
            (error) => error.response?.statusCode,
            'status',
            expected,
          ),
        ),
        reason: '$tabsStatus then $manageStatus',
      );
      expect(
        [
          for (final request in requests)
            '${request.method} ${request.path.replaceFirst('/nested/', '')}',
        ],
        asked,
        reason: '$tabsStatus then $manageStatus',
      );
    }
  });

  test(
    'reattaches the selected browser without spawning or closing a tab',
    () async {
      respond = (request) async {
        request.response.write(
          request.uri.path.endsWith('/tabs')
              ? '{"current_session_id":"agent-tab"}'
              : '{"id":"agent-tab","token":"scoped-capability","chrome_available":true,"mode":"chrome"}',
        );
      };
      final connection = (await service.open(ComputerSurface.browser))!;
      expect(
        connection.streamUri.path,
        '/nested/browser/view/agent-tab/scoped-capability/stream',
      );
      expect(connection.token, isNull);
      expect(requests.map((request) => request.method), ['GET', 'GET']);
      await service.keepAlive(connection);
      expect(requests.last.method, 'GET');
      expect(requests.last.path, '/nested/browser/tabs');
      // A tab watched by its id is renewed by its id: Open Terminal 0.19
      // lists no tabs.
      await service.keepAlive(connection, byId: true);
      expect(requests.last.method, 'GET');
      expect(requests.last.path, '/nested/browser/sessions/agent-tab');
      expect(
        requests.every((request) => request.scope == 'chat-fixture'),
        isTrue,
      );
    },
  );

  test(
    'new browser belongs to current chat and closes a tab Chrome cannot '
    'run, or one whose answer it cannot read, keeping the open\'s error',
    () async {
      const tab = '"id":"new-tab","token":"scoped-capability"';
      Matcher unavailable({required bool installed}) =>
          isA<ComputerBrowserUnavailable>().having(
            (error) => error.installed,
            'installed',
            installed,
          );
      for (final (post, patch, cleanUp, error, methods) in [
        // No Chrome at all, then an activation that still answers a proxy.
        (
          '{$tab,"chrome_available":false}',
          '',
          true,
          unavailable(installed: false),
          ['POST', 'DELETE'],
        ),
        (
          '{$tab,"chrome_available":true}',
          '{$tab,"chrome_available":true,"mode":"proxy"}',
          true,
          unavailable(installed: true),
          ['POST', 'PATCH', 'DELETE'],
        ),
        // Made, with an answer that is not a session: closed by its id.
        ('{"id":"new-tab"}', '', true, isFormatException, ['POST', 'DELETE']),
        // A cleanup check that throws: not closed, and the open's own error.
        (
          '{$tab,"chrome_available":false}',
          '',
          null,
          unavailable(installed: false),
          ['POST'],
        ),
      ]) {
        requests.clear();
        respond = (request) async {
          request.response.write(switch (request.method) {
            'PATCH' => patch,
            'DELETE' => '{}',
            _ => post,
          });
        };
        await expectLater(
          service.createBrowserTab(
            mayCleanUp: () => cleanUp ?? (throw StateError('cleanup')),
          ),
          throwsA(error),
          reason: post,
        );
        expect(requests.first.scope, 'chat-fixture');
        expect(
          requests.map((request) => request.method),
          methods,
          reason: post,
        );
        if (methods.last == 'DELETE') {
          expect(requests.last.path, '/nested/browser/sessions/new-tab');
        }
      }
    },
  );

  test('a port watches the tab made for it while it is still there, else '
      'makes one there, without listing tabs; refused before a later '
      'request, it stops, and closes what it made only while it may still '
      'clean up', () async {
    // Open Terminal 0.19 has no tab listing; a tab is asked for by its id.
    const here = 'http://localhost:5173/';
    const refused = 'refused', refused404 = 'refused like a 404';
    const refusedLater = 'refused at the second check';
    for (final (known, url, gone, mode, stop, cleanUp, methods) in [
      ('t3', '${here}docs', null, 'chrome', null, true, ['GET', 'PATCH']),
      // Gone elsewhere, or only mentioning the port: a new tab.
      (
        't3',
        'https://evil.example/$here',
        null,
        'chrome',
        null,
        true,
        ['GET', 'POST', 'PATCH'],
      ),
      (
        't3',
        'http://localhost:51730/',
        null,
        'chrome',
        null,
        true,
        ['GET', 'POST', 'PATCH'],
      ),
      ('t3', '', 'lookup', 'chrome', null, true, ['GET', 'POST', 'PATCH']),
      // Closed between its lookup and its activation: a new tab.
      (
        't3',
        here,
        'activation',
        'chrome',
        null,
        true,
        ['GET', 'PATCH', 'POST', 'PATCH'],
      ),
      // Taken off the port between its lookup and its activation, as its
      // activation answers: a new tab, and the old one left as it is.
      (
        't3',
        here,
        'moved',
        'chrome',
        null,
        true,
        ['GET', 'PATCH', 'POST', 'PATCH'],
      ),
      (null, '', null, 'chrome', null, true, ['POST', 'PATCH']),
      // Its activation still answers a proxy: unavailable, and kept, since
      // the tab may be in use.
      ('t3', here, null, 'proxy', null, true, ['GET', 'PATCH']),
      // An activation that answers for another tab: refused. A tab made is
      // closed by the id its making answered; a tab found again is kept.
      (null, '', null, 'other', null, true, ['POST', 'PATCH', 'DELETE']),
      ('t3', here, null, 'other', null, true, ['GET', 'PATCH']),
      // A lookup that answers for another tab: nothing is activated.
      ('t3', here, null, 'misread', null, true, ['GET']),
      // Refused after the lookup: the tab found is not activated, and none
      // is made in place of one gone.
      ('t3', here, null, 'chrome', refused, true, ['GET']),
      ('t3', '', 'lookup', 'chrome', refused, true, ['GET']),
      // Refused once the tab found is gone at its activation: none made.
      (
        't3',
        here,
        'activation',
        'chrome',
        refusedLater,
        true,
        ['GET', 'PATCH'],
      ),
      // A refusal shaped like the machine's 404 is still the caller's.
      ('t3', here, null, 'chrome', refused404, true, ['GET']),
      // A tab made: closed again, unless cleanup may not reach the machine
      // (another account is in use, say) or cannot say.
      (null, '', null, 'chrome', refused, true, ['POST', 'DELETE']),
      (null, '', null, 'chrome', refused, false, ['POST']),
      (null, '', null, 'chrome', refused, null, ['POST']),
    ]) {
      requests.clear();
      respond = (request) async {
        final id = request.method == 'POST'
            ? 'new-tab'
            : request.uri.pathSegments.last;
        if (id == 't3' &&
            ((gone == 'lookup' && request.method == 'GET') ||
                (gone == 'activation' && request.method == 'PATCH'))) {
          request.response.statusCode = 404;
          return;
        }
        final activation = request.method == 'PATCH';
        final misread =
            (activation && mode == 'other') ||
            (request.method == 'GET' && mode == 'misread');
        final at = gone == 'moved' && activation && id == 't3'
            ? 'http://localhost:3000/'
            : url;
        request.response.write(
          '{"id":"${misread ? 'other-tab' : id}",'
          '"url":"$at","token":"synthetic-ticket","chrome_available":true,'
          '"mode":"${activation && mode == 'proxy' ? 'proxy' : 'chrome'}"}',
        );
      };
      final reason = '$known $url $gone $mode $stop $cleanUp';
      // The 404-shaped refusal comes once: read as the machine's answer, the
      // open would go on to make a tab.
      var asked = 0;
      var gones = 0;
      final missing = DioException(
        requestOptions: RequestOptions(),
        response: Response(requestOptions: RequestOptions(), statusCode: 404),
      );
      final opening = service.openBrowserAt(
        5173,
        known: known,
        proceed: () {
          asked++;
          if (stop == refused || (stop == refusedLater && asked == 2)) {
            throw StateError(refused);
          }
          if (stop == refused404 && asked == 1) throw missing;
        },
        mayCleanUp: () => cleanUp ?? (throw StateError('cleanup')),
        onGone: () => gones++,
      );
      if (stop != null || mode != 'chrome') {
        await expectLater(
          opening,
          throwsA(switch ((stop, mode)) {
            (refused404, _) => same(missing),
            (null, 'proxy') => isA<ComputerBrowserUnavailable>(),
            (null, _) => isFormatException,
            _ => isA<StateError>().having((e) => e.message, 'message', refused),
          }),
          reason: reason,
        );
        expect(
          requests.map((request) => request.method),
          methods,
          reason: reason,
        );
        final deletes = requests.where((r) => r.method == 'DELETE');
        if (deletes.isNotEmpty) {
          expect(deletes.single.path, '/nested/browser/sessions/new-tab');
        }
        continue;
      }
      final opened = await opening;
      expect(
        requests.map((request) => request.method),
        methods,
        reason: reason,
      );
      // No longer the port's, whatever became of it.
      if (gone == 'activation' || gone == 'moved') {
        expect(gones, 1, reason: reason);
      }
      final post = requests.where((request) => request.method == 'POST');
      expect(opened.made, post.isNotEmpty, reason: reason);
      expect(
        opened.connection.browserSession!.id,
        post.isEmpty ? 't3' : 'new-tab',
        reason: reason,
      );
      if (post.isNotEmpty) expect(post.single.data, {'url': here});
    }
  });

  test('every browser operation that asks the machine more than once asks '
      'before each later request whether it may go on, and closes what it '
      'made only while it may still clean up', () async {
    Future<Object?> watch(void Function() proceed, bool Function() _) =>
        service.open(ComputerSurface.browser, proceed: proceed);
    Future<Object?> select(void Function() proceed, bool Function() _) =>
        service.selectBrowserTab('t3', proceed: proceed);
    Future<Object?> create(void Function() p, bool Function() c) =>
        service.createBrowserTab(proceed: p, mayCleanUp: c);
    // A port's open (openBrowserAt) has its rows in the port table.
    for (final (name, _Operation operation, mayCleanUp, methods) in [
      // The current tab is not read once it may not go on.
      ('watch', watch, true, ['GET']),
      // Nor activated (Retry and Reconnect name it).
      ('select', select, true, ['GET']),
      // A tab made: closed again, unless cleanup may not reach the machine
      // (another account is in use, say).
      ('create', create, true, ['POST', 'DELETE']),
      ('create', create, false, ['POST']),
    ]) {
      requests.clear();
      respond = (request) async => request.response.write(
        '{"current_session_id":"t3","id":"t3","url":"http://localhost:5173/",'
        '"token":"synthetic-ticket","chrome_available":true,"mode":"chrome"}',
      );
      await expectLater(
        operation(() => throw StateError('gone'), () => mayCleanUp),
        throwsStateError,
        reason: name,
      );
      expect(
        requests.map((request) => request.method),
        methods,
        reason: '$name, clean up $mayCleanUp',
      );
    }
  });

  test('a read that answers for another tab than the one asked for is '
      'refused, and nothing more is sent', () async {
    respond = (request) async => request.response.write(
      '{"current_session_id":"t3","id":"other-tab","url":"",'
      '"token":"synthetic-ticket","chrome_available":true,"mode":"chrome"}',
    );
    await expectLater(
      service.open(ComputerSurface.browser),
      throwsFormatException,
    );
    expect(requests.map((r) => '${r.method} ${r.path}'), [
      'GET /nested/browser/tabs',
      'GET /nested/browser/sessions/t3',
    ]);
    requests.clear();
    await expectLater(service.selectBrowserTab('t3'), throwsFormatException);
    expect(requests.map((r) => r.method), ['GET']);
  });

  test('a port outside 1-65535 asks nothing of the terminal', () async {
    for (final port in [0, -1, 65536]) {
      await expectLater(service.openBrowserAt(port), throwsArgumentError);
    }
    expect(requests, isEmpty);
  });

  test('draft identifiers are never sent as saved chat scopes', () async {
    final draft = ComputerService(
      service.terminal,
      service.server,
      'local:unsaved',
    );
    respond = (request) async {
      request.response.write('{"transport":"vnc"}');
    };
    final connection = (await draft.open(ComputerSurface.desktop))!;
    expect(connection.chatId, isEmpty);
    expect(requests.single.scope, isNull);
  });

  test(
    'tab listing, selection, creation and closure retain the chat scope',
    () async {
      respond = (request) async {
        request.response.write(
          request.uri.path.endsWith('/tabs')
              ? '{"current_session_id":"second","tabs":[{"session_id":"first","title":"Sketches","url":"https://studio.example","selected":false},{"session_id":"second","title":"Materials","selected":true}]}'
              : '{"id":"first","token":"synthetic-viewer-capability","chrome_available":true,"mode":"chrome"}',
        );
      };
      final tabs = await service.browserTabs();
      expect(tabs.map((tab) => tab.title), ['Sketches', 'Materials']);
      expect(tabs.last.selected, isTrue);
      final selected = await service.selectBrowserTab('first');
      expect(selected.browserSession!.id, 'first');
      expect(requests.last.data, {'mode': 'chrome', 'active': true});
      await service.createBrowserTab();
      expect(requests[3].method, 'POST');
      expect(requests[3].data, {'url': ''});
      await service.closeBrowserTab('first');
      expect(requests.last.path, '/nested/browser/sessions/first');
      expect(requests.last.method, 'DELETE');
      expect(
        requests.every((request) => request.scope == 'chat-fixture'),
        isTrue,
      );
      expect(
        requests.every(
          (request) => request.auth == 'Bearer synthetic-terminal-key',
        ),
        isTrue,
      );
    },
  );

  test('failed new-tab startup removes only the newly created session', () async {
    respond = (request) async {
      if (request.method == 'PATCH') {
        request.response.statusCode = 409;
        request.response.write('{}');
      } else {
        // A tab read answers for itself; one made is `new-tab`.
        final id = request.method == 'GET'
            ? request.uri.pathSegments.last
            : 'new-tab';
        request.response.write(
          '{"id":"$id","token":"synthetic-capability","chrome_available":true}',
        );
      }
    };
    await expectLater(service.createBrowserTab(), throwsA(isA<DioException>()));
    expect(requests.map((request) => request.method), [
      'POST',
      'PATCH',
      'DELETE',
    ]);
    expect(requests.last.path, '/nested/browser/sessions/new-tab');
    requests.clear();
    await expectLater(
      service.selectBrowserTab('existing'),
      throwsA(isA<DioException>()),
    );
    expect(requests.map((request) => request.method), ['GET', 'PATCH']);
  });

  test(
    'shortcuts target the displayed tab and validate before sending',
    () async {
      final connection = ComputerConnection(
        surface: ComputerSurface.browser,
        streamUri: Uri.parse('ws://computer.example/browser/stream'),
        browserSession: const ComputerBrowserSession(
          id: 'displayed-tab',
          token: 'synthetic-capability',
          chromeAvailable: true,
        ),
      );
      await service.sendShortcut(connection, 'Ctrl+Shift+Z');
      expect(requests.single.path, '/nested/browser/action');
      expect(requests.single.data, {
        'session_id': 'displayed-tab',
        'actions': [
          {'action': 'key', 'key': 'Ctrl+Shift+z'},
        ],
      });
      await expectLater(
        service.sendShortcut(connection, 'Ctrl+A\n'),
        throwsFormatException,
      );
      expect(requests, hasLength(1));
      await service.sendShortcut(
        ComputerConnection(
          surface: ComputerSurface.desktop,
          streamUri: Uri.parse('ws://computer.example/desktop/stream'),
        ),
        'Alt+Tab',
      );
      expect(requests.last.path, '/nested/desktop/action');
      expect(requests.last.data, {
        'actions': [
          {'action': 'key', 'key': 'Alt+Tab'},
        ],
      });
      for (final pair in [
        ('Ctrl+S', 'Ctrl+s'),
        ('Ctrl+Shift+S', 'Ctrl+Shift+s'),
        ('Alt+F2', 'Alt+F2'),
        ('S', 'S'),
      ]) {
        await service.sendShortcut(connection, pair.$1);
        expect(requests.last.data, {
          'session_id': 'displayed-tab',
          'actions': [
            {'action': 'key', 'key': pair.$2},
          ],
        });
      }
    },
  );

  test('unrecognized transports fail before opening a socket', () async {
    respond = (request) async {
      request.response.write('{"transport":"unknown"}');
    };
    await expectLater(
      service.open(ComputerSurface.desktop),
      throwsFormatException,
    );
  });
}

typedef _Operation = Future<Object?> Function(
  void Function() proceed,
  bool Function() cleanUp,
);
