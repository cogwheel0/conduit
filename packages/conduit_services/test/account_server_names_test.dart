@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart'
    show ConduitEvents, PersonalConnections, ServerDraft;
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:test/test.dart';

import 'support/core.dart';

const _ada = ServerConfig(
  id: 'ada',
  name: '10.0.0.2',
  url: 'http://10.0.0.2:3000',
);
/// [_ada]'s server, given a name.
final _loom = _ada.copyWith(name: 'Loom');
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

/// An account that may read its personal connections, which moved to Tether.
List<Override> _adasConnections(ApiService api) => [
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
];

/// Three accounts on servers at one host, two of them without a name.
void main() {
  test('accounts and Personal Connections name such a server with its port, '
      'and a window hears when a rename changes another one\'s name', () async {
    final temporary = Directory.systemTemp.createTempSync('server-names-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final api = ApiService(serverConfig: _ada, workerManager: WorkerManager());
    final runtime = await startTestCore(
      temporary,
      overrides: _adasConnections(api),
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

  test('a window hears that an address edited while its account is signed out '
      'changed what the server is called', () async {
    final temporary = Directory.systemTemp.createTempSync('server-names-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    await storage.saveServerConfigs(const [_ada, _ben]);

    final events = EventBus();
    final heard = StreamController<void>.broadcast();
    addTearDown(heard.close);
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.accountsChanged) heard.add(null);
    });
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    Future<List<String>> names() async => [
      for (final account in (await accounts.list()).accounts)
        account.connection.name,
    ];
    var shown = await names();
    check(shown).deepEquals(['10.0.0.2:3000', '10.0.0.2:8080']);

    final moved = Completer<void>();
    final window = heard.stream.listen((_) async {
      shown = await names();
      if (shown.contains('10.0.0.9') && !moved.isCompleted) moved.complete();
    });
    addTearDown(window.cancel);
    final servers = ServersService(runtime.container, events: events);
    addTearDown(servers.dispose);
    await servers.update(
      ServerDraft(id: _ben.id, name: _ben.name, url: 'http://10.0.0.9:8080'),
    );
    await moved.future;
    check(shown).deepEquals(['10.0.0.2', '10.0.0.9']);
  });

  /// The saved accounts: the one on [config], with [others]' servers saved.
  List<OpenWebUiAccountEntry> accounts(
    ServerConfig config, {
    required List<ServerConfig> others,
  }) {
    final servers = [
      for (final each in [config, ...others])
        OpenWebUiServer(
          id: each.id,
          name: each.name,
          endpoints: [OpenWebUiEndpoint(id: each.id, url: each.url)],
        ),
    ];
    return [
      OpenWebUiAccountEntry(
        account: OpenWebUiAccount(id: config.id, serverId: config.id),
        server: servers.first,
        servers: servers,
        summary: const OpenWebUiAccountSummary(),
        isActive: true,
        hasSession: true,
      ),
    ];
  }

  test('Personal Connections opened while the accounts are being read names '
      'the server as the list will', () async {
    final temporary = Directory.systemTemp.createTempSync('server-names-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final api = ApiService(serverConfig: _ada, workerManager: WorkerManager());
    var read = Completer<List<OpenWebUiAccountEntry>>();
    final runtime = await startTestCore(
      temporary,
      overrides: [
        ..._adasConnections(api),
        openWebUiAccountsProvider.overrideWith((ref) => read.future),
      ],
    );
    addTearDown(runtime.dispose);
    final integrations = IntegrationsService(runtime.container);
    final opened = integrations.list();
    // What a save answers with waits for no name.
    check((await integrations.clearNotice()).serverName).equals('10.0.0.2');
    read.complete(accounts(_ada, others: [_ben]));
    check((await opened).serverName).equals('10.0.0.2:3000');

    /// The page opened while the accounts are read again. The turns between
    /// are for a list that doesn't wait: it would be answered in them.
    Future<PersonalConnections> openedAgain(void Function() answer) async {
      read = Completer()..future.ignore();
      runtime.container.invalidate(openWebUiAccountsProvider);
      final again = integrations.list();
      await pumpEventQueue();
      answer();
      return again;
    }

    // As after the server was given a name.
    final named = await openedAgain(
      () => read.complete(accounts(_loom, others: [_ben])),
    );
    check(named.serverName).equals('Loom');

    // Unreadable now, the last name stands.
    final kept = await openedAgain(
      () => read.completeError(StateError('unreadable')),
    );
    check(kept.failed).isFalse();
    check(kept.serverName).equals('Loom');

    // That error is an old one while they are read once more.
    final later = await openedAgain(
      () => read.complete(accounts(_ada, others: [_ben])),
    );
    check(later.serverName).equals('10.0.0.2:3000');
  });

  // An exception is tried again for most of a minute, an error isn't.
  for (final failure in [StateError('unreadable'), Exception('unreadable')]) {
    test('Personal Connections names the server by its host when the accounts '
        "can't be read (${failure.runtimeType})", () async {
      final temporary = Directory.systemTemp.createTempSync('server-names-test');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final api = ApiService(serverConfig: _ada, workerManager: WorkerManager());
      final runtime = await startTestCore(
        temporary,
        overrides: [
          ..._adasConnections(api),
          openWebUiAccountsProvider.overrideWith(
            (ref) async => throw failure,
          ),
        ],
      );
      addTearDown(runtime.dispose);
      final list = await IntegrationsService(runtime.container).list();
      check(list.failed).isFalse();
      check(list.serverName).equals('10.0.0.2');
    });
  }
}
