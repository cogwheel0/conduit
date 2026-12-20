@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/io.dart';

import 'support/local_owui.dart';

/// The phone's terminal, headless, against a local Open WebUI with a
/// machine: the session and the socket as the phone's terminal page makes
/// them, in the page's own scope (no chat) and a saved chat's. Skipped
/// without that server, as in CI. Everything typed here is invented.
///
/// `tool/local_owui` starts no machine. This needs an Open WebUI 0.14.2 or
/// later with an Open Terminal 0.19 machine connected, and its id as
/// `OWUI_BROWSER_MACHINE` in the env file `LocalOwui` reads, beside the
/// sign-in it already holds.
void main() {
  final owui = LocalOwui.read();
  final machine = owui?.values['OWUI_BROWSER_MACHINE'];

  group(
    "the phone's terminal against a local Open WebUI",
    skip: machine == null
        ? 'no env file naming a machine (OWUI_BROWSER_MACHINE)'
        : null,
    () {
      late ApiService api;
      late TerminalService terminal;
      late TerminalServerInfo server;

      setUpAll(() async {
        final signIn = await Dio(BaseOptions(baseUrl: owui!.url))
            .post<Map<String, dynamic>>(
              '/api/v1/auths/signin',
              data: {'email': owui.email, 'password': owui.password},
            );
        api = ApiService(
          serverConfig: ServerConfig(
            id: 'terminal-check',
            name: 'Terminal check',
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

      tearDownAll(() => api.dispose());

      Future<String> chat() async {
        final created = await api.dio.post<Map<String, dynamic>>(
          '/api/v1/chats/new',
          data: {
            'chat': {'title': 'Lamp terminal', 'models': <String>[]},
          },
        );
        final id = created.data!['id'] as String;
        addTearDown(() => api.dio.delete<Object?>('/api/v1/chats/$id'));
        return id;
      }

      for (final scope in ['sidebar-terminal', 'a saved chat']) {
        test('a terminal opened in $scope echoes what is typed', () async {
          final scopeId = scope == 'a saved chat' ? await chat() : scope;
          final session = await terminal.createSession(
            server,
            sessionScopeId: scopeId,
          );
          // A shell left without a socket keeps running on the machine.
          addTearDown(
            () => api.dio.delete<Object?>(
              '/api/v1/machines/$machine/api/terminals/${session.sessionId}',
              options: Options(
                headers: terminal.machineContextHeaders(
                  server,
                  sessionScopeId: scopeId,
                ),
              ),
            ),
          );
          final client = HttpClient();
          addTearDown(() => client.close(force: true));
          final channel = IOWebSocketChannel.connect(
            terminal.buildWebSocketUri(server, session.sessionId),
            customClient: client,
          );
          await channel.ready;
          final output = StringBuffer();
          final echoed = Completer<String>();
          channel.stream.listen(
            (event) {
              output.write(
                event is String
                    ? event
                    : utf8.decode(event as List<int>, allowMalformed: true),
              );
              if (output.toString().contains('lantern-42') &&
                  !echoed.isCompleted) {
                echoed.complete('echoed');
              }
            },
            onDone: () {
              if (!echoed.isCompleted) {
                echoed.complete('closed ${channel.closeCode}');
              }
            },
          );
          // What the phone's terminal sends, in its order.
          channel.sink.add(
            jsonEncode(
              buildTerminalWebSocketAuthPayload(
                server,
                token: terminal.authTokenForServer(server)!,
                sessionScopeId: scopeId,
              ),
            ),
          );
          channel.sink.add(
            jsonEncode({'type': 'resize', 'cols': 80, 'rows': 24}),
          );
          // The shell works out the marker, so its echo of the line typed
          // does not count.
          channel.sink.add(utf8.encode('echo lantern-\$((40+2))\r'));
          final outcome = await echoed.future.timeout(
            const Duration(seconds: 15),
            onTimeout: () => 'silent',
          );
          await channel.sink.close();
          expect(outcome, 'echoed');
        });
      }
    },
  );
}
