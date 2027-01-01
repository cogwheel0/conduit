import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  // Each step: the pick it settles (by number), and whether it was taken.
  for (final (what, steps, after) in <(String, List<(int, bool)>, Object?)>[
    ('both refused, in order', [(1, false), (2, false)], null),
    ('both refused, the later one first', [(2, false), (1, false)], null),
    ('the first taken, then the second refused', [(1, true), (2, false)], 'loom'),
    ('the second refused, then the first taken', [(2, false), (1, true)], 'loom'),
    ('the first refused, then the second taken', [(1, false), (2, true)], 'quay'),
    ('both taken, the later one first', [(2, true), (1, true)], 'quay'),
  ]) {
    test('two picks on their way in one chat: $what', () {
      final container = ProviderContainer(
        overrides: [openWebUiAuthSessionEpochProvider.overrideWithValue(1)],
      );
      addTearDown(container.dispose);
      Map<String, String?> now() => container.read(chatTerminalPicksProvider);
      final picks = container.read(chatTerminalPicksProvider.notifier);
      final sent = [picks.pick('tides', 'loom'), picks.pick('tides', 'quay')];
      check(now()).deepEquals({'tides': 'quay'});
      for (final (number, taken) in steps) {
        sent[number - 1](taken: taken);
        if (steps.first == (number, taken) && number == 1) {
          check(because: 'the newer one', now()).deepEquals({'tides': 'quay'});
        }
      }
      check(now()).deepEquals({'tides': ?after});
    });
  }

  test('each chat has its own terminal by the version of the server alone', () {
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'harbour',
        name: 'Harbour',
        url: 'https://chat.example.test',
      ),
      workerManager: WorkerManager(),
    );
    addTearDown(api.dispose);
    for (final (version, direct, own) in [
      ('0.13.4', false, true),
      ('0.13.4', true, true),
      ('0.13.3', false, false),
    ]) {
      final container = ProviderContainer(
        overrides: [
          isAuthenticatedProvider2.overrideWithValue(true),
          apiServiceProvider.overrideWithValue(api),
          backendConfigProvider.overrideWithBuild(
            (_, _) => BackendConfig(
              serverId: 'harbour',
              version: version,
              enableDirectConnections: direct,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      check(
        because: '$version, $direct',
        container.read(chatsHaveTheirOwnTerminalProvider),
      ).equals(own);
    }
  });
}
