@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/navigation/models/account_features.dart';
import 'package:conduit_core/features/navigation/providers/account_features_provider.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/gated_terminal_server.dart';

/// A window asks for the terminals once, as it starts, and then when it is told that
/// they may have changed.
void main() {
  test('a window that was given no terminals, as they could not be read, hears '
      'when they can be', () async {
    final server = await GatedTerminalServer.start();
    addTearDown(server.close);
    final api = ApiService(
      serverConfig: ServerConfig(
        id: 'home',
        name: 'Home server',
        url: server.url,
        customHeaders: const {'X-Gate': 'open', 'Cookie': 'gate=pass'},
      ),
      workerManager: WorkerManager(),
      authToken: 'token-a',
    );
    addTearDown(api.dispose);
    final container = ProviderContainer(
      retry: (_, _) => Duration.zero,
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        // None of them changes meanwhile.
        accountFeaturesProvider.overrideWithValue(const AccountFeatures()),
        temporaryChatEnforcedProvider.overrideWithValue(false),
        temporaryChatAllowedProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);
    final events = EventBus();
    final capabilities = CapabilitiesService(container, events: events);
    addTearDown(capabilities.dispose);
    final terminals = TerminalsService(container, events: events);
    addTearDown(terminals.dispose);
    await pumpEventQueue();

    Future<List<String>> offered() async => [
      for (final it in (await terminals.servers('')).servers) it.name,
    ];
    server.listFailures = 2;
    final told = Completer<void>();
    events.attach('window', (event) {
      if (event.event == ConduitEvents.capabilitiesChanged &&
          !told.isCompleted) {
        told.complete();
      }
    });
    check(await offered()).isEmpty();
    await told.future;
    check(await offered()).deepEquals(['Workbench', 'Chat bench']);
  });
}
