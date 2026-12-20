@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:conduit_core/features/terminal/controllers/computer_viewer.dart';
import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/computer_port_access.dart';
import 'package:conduit_core/features/terminal/services/computer_service.dart';
import 'package:conduit_core/features/terminal/services/computer_socket_relay.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import 'support/local_owui.dart';

/// The phone's Computer, headless, against a local Open WebUI with a machine
/// that has a browser (`OWUI_BROWSER_MACHINE` in the env file): the core
/// classes the Flutter page drives, and sockets to the relay as the bundled
/// viewer page opens them (their address, its origin, its first messages),
/// through to the picture. Skipped without that server, as in CI. Every
/// name and page here is invented.
void main() {
  final owui = LocalOwui.read();
  final machine = owui?.values['OWUI_BROWSER_MACHINE'];

  group(
    "the phone's Computer against a local Open WebUI",
    skip: machine == null
        ? 'no env file naming a machine with a browser (OWUI_BROWSER_MACHINE)'
        : null,
    () {
      late ApiService api;
      late TerminalService terminal;
      late TerminalServerInfo server;
      final tabs = <(ComputerService, String)>{};
      final pages = <int>{};
      // This run's own name for the page servers it starts: teardown stops
      // only a server this run started, never another run's on the port.
      final run = Random.secure().nextInt(1 << 32).toRadixString(16);

      Future<Map<String, dynamic>> request(
        String method,
        String path, [
        Object? data,
      ]) async {
        final response = await api.dio.request<Object?>(
          '/api/v1/machines/$machine/$path',
          data: data,
          options: Options(method: method),
        );
        return Map<String, dynamic>.from(response.data! as Map);
      }

      setUpAll(() async {
        final signIn = await Dio(BaseOptions(baseUrl: owui!.url))
            .post<Map<String, dynamic>>(
              '/api/v1/auths/signin',
              data: {'email': owui.email, 'password': owui.password},
            );
        api = ApiService(
          serverConfig: ServerConfig(
            id: 'phone-check',
            name: 'Phone check',
            url: owui.url,
          ),
          authToken: signIn.data!['token'] as String,
          workerManager: WorkerManager(),
        );
        terminal = TerminalService(api);
        server = (await terminal.getAvailableServers()).firstWhere(
          (candidate) => candidate.systemServerId == machine,
        );
      });

      tearDownAll(() async {
        for (final (service, tab) in tabs) {
          try {
            await service.closeBrowserTab(tab);
          } on Object catch (error) {
            stderr.writeln('could not close test tab: ${error.runtimeType}');
          }
        }
        for (final port in pages) {
          try {
            await request('POST', 'execute', {
              'command': 'kill "\$(cat /tmp/phone-check-$port-$run.pid)"',
            });
          } on Object catch (error) {
            stderr.writeln('could not stop the page: ${error.runtimeType}');
          }
        }
        api.dispose();
      });

      /// Opens [path] of [relay] as the viewer page does (its address and
      /// origin), sends [messages], and answers what first comes back: a
      /// page `state` (with its transport) for a browser's stream, the first
      /// bytes otherwise.
      Future<String> open(
        ComputerSocketRelay relay,
        String path, [
        List<Map<String, Object>> messages = const [],
      ]) async {
        final socket = await WebSocket.connect(
          relay.streamUri.replace(path: path).toString(),
          headers: {'origin': ComputerSocketRelay.viewerOrigin},
        );
        addTearDown(socket.close);
        messages.map(jsonEncode).forEach(socket.add);
        final first = Completer<String>();
        socket.listen(
          (data) {
            if (first.isCompleted) return;
            if (data is List<int>) {
              first.complete(
                'bytes ${utf8.decode(data.take(7).toList(), allowMalformed: true)}',
              );
            } else if (data is String) {
              final message = jsonDecode(data);
              if (message is Map && message['type'] == 'state') {
                first.complete(
                  'state ${message['transport']} ${message['url']}',
                );
              }
            }
          },
          onDone: () {
            if (!first.isCompleted) {
              first.complete(
                'closed ${socket.closeCode} ${socket.closeReason}',
              );
            }
          },
        );
        return first.future.timeout(
          const Duration(seconds: 30),
          onTimeout: () => 'silent',
        );
      }

      /// What the viewer page gets through [connection]'s relay, as it
      /// connects: for a browser its stream's first `state` and, when that
      /// names VNC, the first bytes of the picture's socket; for a desktop
      /// the first bytes of its stream.
      Future<List<String>> watch(ComputerConnection connection) async {
        final relay = await ComputerSocketRelay.start(connection);
        addTearDown(relay.close);
        final stream = relay.streamUri.path;
        if (connection.surface == ComputerSurface.desktop) {
          return [await open(relay, stream)];
        }
        final state = await open(relay, stream, [
          {'type': 'frames'},
          {'type': 'quality', 'quality': 'crisp'},
          {'type': 'viewport', 'width': 390, 'height': 700, 'mobile': true},
          {'type': 'visibility', 'visible': true},
        ]);
        if (!state.startsWith('state vnc')) return [state];
        return [
          state,
          await open(relay, stream.replaceFirst(RegExp(r'/stream$'), '/vnc')),
        ];
      }

      test("a port's page streams the machine's tab at the port", () async {
        const port = 4175;
        // Answers once the page's socket listens: the server binds, then
        // serves from a process of its own, whose id it leaves for teardown.
        // Stopped in teardown even when its answer is lost on the way.
        pages.add(port);
        final started = await request('POST', 'execute', {
          'command': "python3 -c '$_servePage' $port $run",
        });
        expect(started['exit_code'], 0, reason: '$started');
        final service = ComputerService(terminal, server, 'sidebar-terminal');
        final viewer = ComputerViewer(
          ComputerSurface.browser,
          port: ComputerViewerPort(
            access: ComputerPortAccess(settingOn: () => false),
            terminal: 'phone-check',
            number: port,
            live: () => true,
            sameAccount: () => true,
          ),
        );
        expect(await viewer.open(service), isTrue, reason: viewer.status);
        final connection = viewer.connection!;
        tabs.add((service, connection.browserSession!.id));
        expect(connection.toViewerConfig().containsKey('token'), isFalse);
        expect(await watch(connection), [
          'state vnc http://localhost:$port/',
          'bytes RFB 003',
        ]);
      });

      test("the chat's Computer streams a new tab and the desktop", () async {
        final created = await api.dio.post<Map<String, dynamic>>(
          '/api/v1/chats/new',
          data: {
            'chat': {'title': 'Lamp check', 'models': <String>[]},
          },
        );
        final chat = created.data!['id'] as String;
        addTearDown(() => api.dio.delete<Object?>('/api/v1/chats/$chat'));
        final service = ComputerService(terminal, server, chat);
        final viewer = ComputerViewer(ComputerSurface.browser);
        await viewer.open(
          service,
          change: (action: ComputerTabAction.create, id: null),
        );
        expect(viewer.connection, isNotNull, reason: viewer.status);
        final tab = viewer.connection!;
        // Closed before its chat goes (teardowns run last first).
        addTearDown(() => service.closeBrowserTab(tab.browserSession!.id));
        expect(await watch(tab), [startsWith('state vnc'), 'bytes RFB 003']);

        final desktop = await service.open(ComputerSurface.desktop);
        expect(desktop!.toViewerConfig().containsKey('token'), isFalse);
        expect(await watch(desktop), ['bytes RFB 003']);
      });
    },
  );
}

/// Serves an invented page of its own, from `/tmp/phone-check-<port>`, on
/// the machine's loopback at the port its first argument names, from a
/// process of its own, and exits once the socket listens. The server's id is
/// left in `/tmp/phone-check-<port>-<run>.pid`, named by its second argument
/// and written only once its own bind succeeded.
const _servePage = r"""
import functools, http.server, os, sys
port, run = int(sys.argv[1]), sys.argv[2]
root = f"/tmp/phone-check-{port}"
os.makedirs(root, mode=0o700, exist_ok=True)
with open(f"{root}/index.html", "w") as page:
    page.write("<!doctype html><title>Lamp bench</title><h1>Lamp bench</h1>")
server = http.server.ThreadingHTTPServer(
    ("127.0.0.1", port),
    functools.partial(http.server.SimpleHTTPRequestHandler, directory=root))
child = os.fork()
if child:
    with open(f"/tmp/phone-check-{port}-{run}.pid", "w") as pid:
        pid.write(str(child))
    os._exit(0)
os.setsid()
quiet = os.open(os.devnull, os.O_RDWR)
for fd in (0, 1, 2):
    os.dup2(quiet, fd)
server.serve_forever()
""";
