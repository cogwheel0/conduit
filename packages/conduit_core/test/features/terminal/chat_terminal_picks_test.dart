import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/chat_terminals.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/machine_id.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

class _Config extends BackendConfigNotifier {
  var answer = Completer<BackendConfig>();

  @override
  Future<BackendConfig?> build() => answer.future;
}

/// The account's own terminals alone where the server's [fail].
final class _Terminals extends Fake implements TerminalService {
  var fail = false;

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async => fail
      ? HalfReadTerminalServers(const [], StackTrace.empty)
      : [
          TerminalServerInfo(
            kind: TerminalServerKind.system,
            selectionId: 'loom',
            systemServerId: 'loom',
            baseUrl: Uri.parse('https://terminals.example.test'),
            name: 'Loom room',
          ),
        ];
}

void main() {
  test('a list that was read by half takes no pick back, and a whole one does',
      () async {
    for (final (picked, half, on) in [
      ('loom', true, 'loom'),
      ('gone', true, 'gone'),
      ('loom', false, 'loom'),
      ('gone', false, null),
      // Not picked here: nobody knows whether the account can use it.
      (null, true, null),
      (null, false, 'loom'),
    ]) {
      final container = ProviderContainer(
        overrides: [
          openWebUiAuthSessionEpochProvider.overrideWithValue(1),
          terminalServiceProvider.overrideWithValue(_Terminals()..fail = half),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'tides',
              title: 'Tides',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              metadata: const {kChatMachineMetadataKey: 'loom'},
            ),
          );
      if (picked != null) {
        container.read(chatTerminalPicksProvider.notifier).pick('tides', picked)(
          taken: true,
        );
      }
      container.listen(chatOwnTerminalProvider, (_, _) {});
      await container.read(terminalAvailableServersProvider.future);
      check(
        because: '$picked, $half',
        container.read(chatOwnTerminalProvider),
      ).equals((id: on));
    }
  });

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
        if (steps.first == (number, taken)) {
          // The newest that was taken, or still can be.
          check(now()).deepEquals({
            'tides': number == 2 && !taken ? 'loom' : 'quay',
          });
        }
      }
      check(now()).deepEquals({'tides': ?after});
    });
  }

  test('what the server keeps with its chats stays known while its settings are read '
      'again', () async {
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'harbour',
        name: 'Harbour',
        url: 'https://chat.example.test',
      ),
      workerManager: WorkerManager(),
    );
    addTearDown(api.dispose);
    final config = _Config();
    final container = ProviderContainer(
      overrides: [
        isAuthenticatedProvider2.overrideWithValue(true),
        apiServiceProvider.overrideWithValue(api),
        backendConfigProvider.overrideWith(() => config),
      ],
    );
    addTearDown(container.dispose);
    List<bool> known() => [
      container.read(chatsHaveTheirOwnTerminalProvider),
      container.read(ownConnectionsRemovedProvider),
    ];
    check(known()).deepEquals([false, false]);
    config.answer.complete(
      const BackendConfig(serverId: 'harbour', version: '0.14.3'),
    );
    await container.read(backendConfigProvider.future);
    check(known()).deepEquals([true, true]);
    config.answer = Completer();
    container.invalidate(backendConfigProvider);
    check(container.read(backendConfigProvider).isLoading).isTrue();
    check(known()).deepEquals([true, true]);
    // Another server's says nothing of this one.
    config.answer.complete(
      const BackendConfig(serverId: 'island', version: '0.14.3'),
    );
    await container.read(backendConfigProvider.future);
    check(known()).deepEquals([false, false]);
  });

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
