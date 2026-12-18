@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduitd/conduitd.dart';
import 'package:dio/dio.dart' show Options, ResponseType;
import 'package:test/test.dart';

import '../../../packages/conduit_services/test/support/local_owui.dart';
import 'support/runtime.dart';

/// A machine's listening port in the Computer view, against a local Open
/// WebUI 0.14.2 or later whose machine runs Chrome.
///
/// The env file the other live tests read must also name that machine
/// (`OWUI_BROWSER_MACHINE`), and may name one without a browser
/// (`OWUI_PLAIN_MACHINE`). Without the first the group is skipped, as on CI
/// and against the usual local server, whose machines have no browser. The
/// page the test serves in the machine is invented, and nothing here logs a
/// credential.
void main() {
  final credentials = LocalOwui.read();
  final machine = credentials?.values['OWUI_BROWSER_MACHINE'];
  final plain = credentials?.values['OWUI_PLAIN_MACHINE'];
  const port = 4174;
  const title = 'Harbour lamp list';
  const address = 'http://localhost:$port/';

  group(
    "a machine's port in the Computer view",
    skip: machine == null
        ? 'no env file naming a machine with a browser (OWUI_BROWSER_MACHINE)'
        : null,
    () {
      late Directory temporary;
      late CoreRuntime runtime;
      late TerminalsService terminals;
      late ComputerRpcService computer;
      late String handle;
      late String token;
      String? page;
      final tabs = <String>{};

      Future<Map<String, dynamic>> request(
        String method,
        String path, [
        Object? data,
      ]) async {
        final api = runtime.container.read(apiServiceProvider)!;
        final response = await api.dio.request<Object?>(
          '/api/v1/machines/$machine/$path',
          data: data,
          options: Options(method: method),
        );
        return Map<String, dynamic>.from(response.data! as Map);
      }

      Future<String> run(String command) async {
        final done = await request('POST', 'execute', {'command': command});
        return [
          for (final part in done['output'] as List) (part as Map)['data'],
        ].join();
      }

      /// The server's own list of the browser's tabs, in the scope the
      /// Computer's calls use (no chat named).
      Future<List<Map<String, dynamic>>> serverTabs() async {
        final view = await request('POST', 'browser/manage', {
          'method': 'view',
        });
        return [
          for (final tab in view['tabs'] as List)
            Map<String, dynamic>.from(tab as Map),
        ];
      }

      Future<ComputerView> openPort() async {
        final view = await computer.open(
          ComputerOpen(
            terminalHandle: handle,
            surface: ComputerSurfaceKind.browser,
            port: port,
          ),
        );
        if (view.tabId != null) tabs.add(view.tabId!);
        return view;
      }

      setUpAll(() async {
        temporary = Directory.systemTemp.createTempSync('conduitd-ports');
        runtime = await startTestRuntime(temporary);
        final accounts = AccountsService(runtime.container, events: EventBus());
        final auth = AuthService(runtime.container);
        await auth.status();
        await accounts.list();
        await accounts.add(
          AddAccount(
            server: ServerDraft(name: 'Ports', url: credentials!.url),
          ),
        );
        final signedIn = await auth.loginWithPassword(
          PasswordLogin(
            username: credentials.email,
            password: credentials.password,
          ),
        );
        expect(signedIn.isAuthenticated, isTrue);
        token = runtime.container.read(apiServiceProvider)!.authToken!;
        terminals = TerminalsService(runtime.container);
        computer = ComputerRpcService(runtime.container, terminals: terminals);
        final started = await request('POST', 'execute', {
          'command': _pageCommand(port, title),
          'background': true,
        });
        page = started['id'] as String?;
      });

      tearDownAll(() async {
        // Reported, not thrown: a failed cleanup should not hide the
        // result of the tests that ran.
        for (final tab in tabs) {
          try {
            await request('DELETE', 'browser/sessions/$tab');
          } on Object catch (error) {
            stderr.writeln('could not close test tab: ${error.runtimeType}');
          }
        }
        if (page != null) {
          try {
            await request('DELETE', 'execute/$page');
          } on Object catch (error) {
            stderr.writeln('could not stop the page: ${error.runtimeType}');
          }
        }
        await computer.dispose();
        await terminals.dispose();
        await runtime.dispose();
        temporary.deleteSync(recursive: true);
      });

      test(
        'a machine with a browser opens its ports in the Computer view',
        () async {
          final attached = await terminals.attach(
            TerminalAttach(serverId: machine!),
          );
          handle = attached.handle;
          expect(attached.portsOpenIn, TerminalPortsOpen.computer);
          final listed = await _eventually(() async {
            final ports = await terminals.ports(handle);
            return ports.ports.any((p) => p.port == port);
          });
          expect(listed, isTrue, reason: 'the page never listened');
        },
      );

      test(
        'a port opens a tab showing its page, with no navigate sent',
        () async {
          final view = await openPort();
          expect(view.state, ComputerViewState.live);
          // The stream, through the daemon's relay, reports the page's own
          // title at the port's address.
          expect(await _watch(view, title), address);
          await computer.close(view.handle!);

          // The server's view of the tab holds the page's own text, and its
          // picture of it is a PNG.
          final listed = await serverTabs();
          expect(listed.map((t) => (t['url'], t['title'])), [(address, title)]);
          final tab = await request('POST', 'browser/manage', {
            'method': 'view',
            'session_id': tabs.single,
          });
          expect(jsonEncode(tab['snapshot']), contains('Lamp seven is lit'));
          final api = runtime.container.read(apiServiceProvider)!;
          final shot = await api.dio.post<List<int>>(
            '/api/v1/machines/$machine/browser/manage',
            data: {'method': 'screenshot', 'session_id': tabs.single},
            options: Options(responseType: ResponseType.bytes),
          );
          expect(shot.data!.take(4), [0x89, 0x50, 0x4E, 0x47]);
          final out = Platform.environment['CONDUIT_PORTS_SHOT_OUT'];
          if (out != null) File(out).writeAsBytesSync(shot.data!);
        },
        timeout: const Timeout(Duration(minutes: 2)),
      );

      test('the same port again watches the same tab', () async {
        final first = tabs.single;
        final view = await openPort();
        expect(view.tabId, first);
        await computer.close(view.handle!);
        expect(await serverTabs(), hasLength(1));
      });

      test("the machine's page gets nothing of the account", () async {
        final log = await run('cat /tmp/lamp-$port/requests.log');
        expect(log.contains(token), isFalse);
        final entries = [
          for (final line in const LineSplitter().convert(log))
            if (line.trim().startsWith('{'))
              jsonDecode(line) as Map<String, dynamic>,
        ];
        expect(entries, isNotEmpty);
        for (final entry in entries) {
          final headers = {
            for (final key in (entry['headers'] as Map).keys)
              (key as String).toLowerCase(),
          };
          expect(headers, isNot(contains('authorization')));
          expect(headers, isNot(contains('cookie')));
        }
        // What the page's own script finds in document.cookie: nothing.
        expect(entries.map((e) => e['path']), contains('/beacon?cookie='));
      });

      test('the pane and the Computer reach the same machine', () async {
        // Chrome's requests, made for the Computer, wrote this file; the
        // pane lists it through its own calls.
        final listing = await terminals.list(
          TerminalPath(handle: handle, path: '/tmp/lamp-$port/'),
        );
        expect(listing.entries.map((e) => e.name), contains('requests.log'));
      });

      test(
        'a closed port leaves the list, and opening it again keeps its tab',
        () async {
          await request('DELETE', 'execute/$page');
          page = null;
          final gone = await _eventually(() async {
            final ports = await terminals.ports(handle);
            return ports.ports.every((p) => p.port != port);
          });
          expect(gone, isTrue);
          final view = await openPort();
          expect(view.state, ComputerViewState.live);
          expect(view.tabId, tabs.first);
          await computer.close(view.handle!);
        },
      );

      test(
        'a machine without a browser lists its ports only',
        skip: plain == null ? 'no OWUI_PLAIN_MACHINE' : null,
        () async {
          final attached = await terminals.attach(
            TerminalAttach(serverId: plain!),
          );
          expect(attached.portsOpenIn, TerminalPortsOpen.listed);
          final status = await computer.status(
            '',
            terminalHandle: attached.handle,
          );
          expect(status.browser, isFalse);
          await terminals.detach(attached.handle);
        },
      );
    },
  );
}

/// Starts, in the machine, a page whose title is [title] that logs each
/// request's headers, and what its own script finds in `document.cookie`.
String _pageCommand(int port, String title) {
  const server = r'''
import http.server, json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
PAGE = ("<!doctype html><title>%s</title>"
        "<body style='font: 48px sans-serif'><h1>Lamp seven is lit</h1>"
        "<script>fetch('/beacon?cookie=' + encodeURIComponent(document.cookie))"
        "</script>" % sys.argv[2]).encode()
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(os.path.join(HERE, "requests.log"), "a") as log:
            log.write(json.dumps({"path": self.path, "headers": dict(self.headers)}) + "\n")
        body = PAGE if self.path == "/" else b"ok"
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
http.server.ThreadingHTTPServer(("0.0.0.0", int(sys.argv[1])), Handler).serve_forever()
''';
  final dir = '/tmp/lamp-$port';
  return "mkdir -p $dir && cat > $dir/serve.py <<'PYEOF'\n${server}PYEOF\n"
      "cd $dir && exec python3 serve.py $port '$title'";
}

Future<bool> _eventually(Future<bool> Function() check) async {
  for (var i = 0; i < 30; i++) {
    if (await check()) return true;
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  return false;
}

/// Where the page a viewer of [view] sees is, once its title is [title]
/// (empty if it never is). The picture goes over VNC; the stream's state
/// messages carry the page's title and address.
Future<String> _watch(ComputerView view, String title) async {
  final socket = await WebSocket.connect(
    view.streamUrl!,
    headers: <String, String>{'origin': 'http://127.0.0.1'},
  );
  // What the viewer sends on opening a browser: no navigate.
  for (final message in <Map<String, Object>>[
    {'type': 'frames'},
    {'type': 'quality', 'quality': 'crisp'},
    {'type': 'viewport', 'width': 1024, 'height': 768, 'mobile': false},
    {'type': 'visibility', 'visible': true},
  ]) {
    socket.add(jsonEncode(message));
  }
  final shown = Completer<String>();
  final subscription = socket.listen((data) {
    if (data is! String) return;
    final message = jsonDecode(data);
    if (message is Map &&
        message['type'] == 'state' &&
        message['title'] == title &&
        !shown.isCompleted) {
      shown.complete('${message['url'] ?? ''}');
    }
  });
  final url = await shown.future.timeout(
    const Duration(seconds: 45),
    onTimeout: () => '',
  );
  await subscription.cancel();
  await socket.close();
  return url;
}
