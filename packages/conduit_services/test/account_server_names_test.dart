@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart'
    show ConduitEvents, ServerDraft;
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';

const _ada = ServerConfig(
  id: 'ada',
  name: '10.0.0.2',
  url: 'http://10.0.0.2:3000',
);
const _ben = ServerConfig(
  id: 'ben',
  name: '10.0.0.2',
  url: 'http://10.0.0.2:8080',
);
const _cleo = ServerConfig(
  id: 'cleo',
  name: 'Home Lab',
  url: 'http://10.0.0.2:9090',
);

/// Three accounts on servers at one host, two of them without a name.
void main() {
  test('accounts and Personal Connections name such a server with its port, '
      'and a window hears when a rename changes another one\'s name', () async {
    final temporary = Directory.systemTemp.createTempSync('server-names-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final api = ApiService(serverConfig: _ada, workerManager: WorkerManager());
    final runtime = await startTestCore(
      temporary,
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        personalConnectionsAccessProvider.overrideWithValue(
          const PersonalConnectionsAccess.blocked(
            PersonalConnectionsBlock.movedToTether,
          ),
        ),
        movedPersonalConnectionsProvider.overrideWith(
          (ref) async => PersonalConnectionsSnapshot(
            session: PersonalConnectionsSession(
              api: api,
              authSnapshot: api.captureAuthSnapshot(),
              accountName: 'Ada',
              isCurrent: () => true,
              readOnly: true,
            ),
            serverId: _ada.id,
            accountName: 'Ada',
            toolServers: const [],
            terminals: const [],
          ),
        ),
      ],
    );
    addTearDown(runtime.dispose);
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    await storage.saveServerConfigs(const [_ada, _ben, _cleo]);

    final events = EventBus();
    final heard = StreamController<void>.broadcast();
    addTearDown(heard.close);
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.accountsChanged) heard.add(null);
    });
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    // Asked first, as a window that opens on the page does.
    final personal = await IntegrationsService(runtime.container).list();
    check(personal.serverName).equals('10.0.0.2:3000');
    Future<List<String>> names() async => [
      for (final account in (await accounts.list()).accounts)
        account.connection.name,
    ];
    check(await names())
        .deepEquals(['10.0.0.2:3000', '10.0.0.2:8080', 'Home Lab']);

    final servers = ServersService(runtime.container, events: events);
    addTearDown(servers.dispose);
    final bens = (await storage.getOpenWebUiRegistryStrict())
        .account(_ben.id)!
        .serverId;
    var shown = await names();
    // A window reads the list again when it hears of a change, and only then.
    final renamed = Completer<void>();
    final window = heard.stream.listen((_) async {
      shown = await names();
      if (shown.contains('lab') && !renamed.isCompleted) renamed.complete();
    });
    addTearDown(window.cancel);
    await servers.update(ServerDraft(id: bens, name: 'lab', url: _ben.url));
    await renamed.future;
    check(shown).deepEquals(['10.0.0.2', 'lab', 'Home Lab']);
  });
}
