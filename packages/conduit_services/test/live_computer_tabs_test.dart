@TestOn('vm')
library;

import 'package:conduit_core/features/terminal/models/computer_models.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/services/computer_service.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import 'support/local_owui.dart';

/// A chat's Computer Browser, headless, against a local Open WebUI: the
/// tabs the Tabs menu lists and the one the Browser view watches, as the
/// core asks for them, in a saved chat. Each machine with a browser the env
/// file names is checked through Open WebUI: `OWUI_BROWSER_MACHINE` (Open
/// Terminal 0.19.3 or later, which has no `browser/tabs`) and
/// `OWUI_OLD_BROWSER_MACHINE` (0.19.2 or earlier, which has). So is every
/// direct terminal in the account's settings whose machine has a browser.
/// Skipped without that server, as in CI. Every tab here is blank.
void main() {
  final owui = LocalOwui.read();
  final machines = [
    for (final key in const [
      'OWUI_BROWSER_MACHINE',
      'OWUI_OLD_BROWSER_MACHINE',
    ])
      ?owui?.values[key],
  ];

  group(
    "a chat's Computer Browser against a local Open WebUI",
    skip: machines.isEmpty
        ? 'no env file naming a machine with a browser (OWUI_BROWSER_MACHINE)'
        : null,
    () {
      late ApiService api;
      late TerminalService terminal;
      late List<TerminalServerInfo> servers;

      setUpAll(() async {
        final signIn = await Dio(BaseOptions(baseUrl: owui!.url))
            .post<Map<String, dynamic>>(
              '/api/v1/auths/signin',
              data: {'email': owui.email, 'password': owui.password},
            );
        api = ApiService(
          serverConfig: ServerConfig(
            id: 'tabs-check',
            name: 'Tabs check',
            url: owui.url,
          ),
          authToken: signIn.data!['token'] as String,
          workerManager: WorkerManager(),
        );
        terminal = TerminalService(api);
        servers = await terminal.getAvailableServers();
      });

      tearDownAll(() => api.dispose());

      Future<String> chat() async {
        final created = await api.dio.post<Map<String, dynamic>>(
          '/api/v1/chats/new',
          data: {
            'chat': {'title': 'Lamp tabs', 'models': <String>[]},
          },
        );
        final id = created.data!['id'] as String;
        addTearDown(() => api.dio.delete<Object?>('/api/v1/chats/$id'));
        return id;
      }

      /// An empty browser, then one tab and another, each the current one
      /// as it is made, then empty again.
      Future<void> check(TerminalServerInfo server) async {
        final service = ComputerService(terminal, server, await chat());
        final open = <String>{};
        addTearDown(() async {
          for (final tab in open) {
            await service.closeBrowserTab(tab).catchError((Object _) {});
          }
        });
        Future<List<(String, bool)>> listed() async => [
          for (final tab in await service.browserTabs()) (tab.id, tab.selected),
        ];
        Future<String?> watched() async =>
            (await service.open(ComputerSurface.browser))?.browserSession?.id;

        expect(await listed(), isEmpty);
        expect(await watched(), isNull);

        final first = (await service.createBrowserTab()).browserSession!.id;
        open.add(first);
        expect(await listed(), [(first, true)]);
        final watching = (await service.open(ComputerSurface.browser))!;
        expect(watching.browserSession?.id, first);
        await service.keepAlive(watching);

        final second = (await service.createBrowserTab()).browserSession!.id;
        open.add(second);
        expect(
          await listed(),
          unorderedEquals([(first, false), (second, true)]),
        );
        expect(await watched(), second);

        await service.closeBrowserTab(second);
        open.remove(second);
        expect(await listed(), [(first, true)]);
        expect(await watched(), first);
        await service.closeBrowserTab(first);
        open.remove(first);
        expect(await listed(), isEmpty);
        expect(await watched(), isNull);
      }

      for (final machine in machines) {
        test('$machine, through Open WebUI', () async {
          await check(
            servers.firstWhere((server) => server.systemServerId == machine),
          );
        });
      }

      test('each direct terminal in the account with a browser', () async {
        // A terminal without one (a shell only) has no tabs to list.
        final direct = [
          for (final server in servers)
            if (server.isDirect && (await terminal.getFeatures(server)).browser)
              server,
        ];
        if (direct.isEmpty) {
          markTestSkipped('no direct terminal with a browser in the account');
          return;
        }
        for (final server in direct) {
          await check(server);
        }
      });
    },
  );
}
