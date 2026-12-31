@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/providers/storage_providers.dart'
    show optimizedStorageServiceProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';

const _home = 'http://10.0.0.2:3000';
const _away = 'http://home.tailnet.ts.net:3000';

/// A window says that the network is there: another one than before, or as the
/// computer woke or the window came to the front.
void main() {
  test('a window that says the network is there, as it was all along, has the '
      "server's better address taken up again", () async {
    final pause = OpenWebUiRouteResolver.failureCheckInterval;
    OpenWebUiRouteResolver.failureCheckInterval = Duration.zero;
    addTearDown(() => OpenWebUiRouteResolver.failureCheckInterval = pause);
    final data = Directory.systemTemp.createTempSync('better-address');
    addTearDown(() => data.deleteSync(recursive: true));
    final answers = {_home: false, _away: true};
    final runtime = await startTestCore(
      data,
      overrides: [
        openWebUiRouteProbeProvider.overrideWithValue(
          (route) async => answers[route.url] ?? false,
        ),
        openWebUiSignInPendingProvider.overrideWithValue(() => false),
      ],
    );
    addTearDown(runtime.dispose);
    final app = runtime.container;
    final events = EventBus();
    final accounts = AccountsService(app, events: events);
    addTearDown(accounts.dispose);
    await accounts.add(
      const AddAccount(
        server: ServerDraft(name: 'Lab', url: _home),
        force: true,
      ),
    );
    final storage = app.read(optimizedStorageServiceProvider);
    final server = (await storage.getOpenWebUiRegistryStrict()).servers.single;
    final home = server.endpoints.single;
    await storage.saveServer(
      OpenWebUiServer(
        id: server.id,
        name: server.name,
        endpoints: [home, OpenWebUiEndpoint(id: 'away', url: _away)],
      ),
    );
    final routes = app.listen(openWebUiRouteResolverProvider, (_, _) {});
    addTearDown(routes.close);
    runtime.reportNetwork(online: true);
    await pumpEventQueue();
    await app.read(openWebUiRouteResolverProvider.notifier).resolve();
    check(routes.read().endpointId).equals('away');

    answers[_home] = true;
    runtime.reportNetwork(online: true);
    await pumpEventQueue();

    check(routes.read().endpointId).equals(home.id);
    check((await storage.getServerConfigsStrict()).single.url).equals(_home);
  });
}
