@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_services/src/server_rules.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// [readServerRule]: a server feature's rule once its sources settled.
void main() {
  test('a permissions read that fails while the config is read is a '
      'refusal, never an unhandled error', () async {
    final uncaught = <Object>[];
    final answered = Completer<bool>();
    // Run in a zone of its own, as the daemon runs its requests: an error
    // nobody handles lands in [uncaught].
    runZonedGuarded(() async {
      final config = _HeldConfig();
      // The account's permissions, answered when the test says.
      final permissions = Completer<Map<String, dynamic>>()..future.ignore();
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          backendConfigProvider.overrideWith(() => config),
          userPermissionsProvider.overrideWith((ref) => permissions.future),
        ],
      );
      final reading = readServerRule(
        container,
        () => true,
        stale: (_) => false,
      );
      // The permissions read fails while the config read still waits.
      await config.asked.future;
      permissions.completeError(StateError('permissions refused'));
      await pumpEventQueue();
      config.held.complete();
      final answer = await reading;
      container.dispose();
      answered.complete(answer);
    }, (error, _) => uncaught.add(error));
    expect(await answered.future, isTrue);
    expect(uncaught, isEmpty);
  });

  test('a config that starts over while the permissions are read is waited '
      'for, not asked for once more', () async {
    final configs = <_HeldConfig>[];
    final permissions = Completer<Map<String, dynamic>>();
    final permissionsAsked = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        backendConfigProvider.overrideWith(() {
          configs.add(_HeldConfig());
          return configs.last;
        }),
        userPermissionsProvider.overrideWith((ref) {
          permissionsAsked.complete();
          return permissions.future;
        }),
      ],
    );
    addTearDown(container.dispose);
    final off = readServerRule(
      container,
      () => container.read(backendConfigProvider).isLoading,
      stale: (off) => off,
    );
    await pumpEventQueue();
    configs.single.held.complete();
    await permissionsAsked.future;
    configs.single.held = Completer();
    container.invalidate(backendConfigProvider);
    permissions.complete(const {});
    await pumpEventQueue();
    configs.last.held.complete();

    expect(await off, isFalse);
    expect(configs.map((config) => config.refreshed), everyElement(0));
  });
}

/// The server's config, read only once [held] completes.
final class _HeldConfig extends BackendConfigNotifier {
  final asked = Completer<void>();
  Completer<void> held = Completer<void>();
  int refreshed = 0;

  @override
  Future<void> refresh({bool firstWillDo = false}) async => refreshed++;

  @override
  Future<BackendConfig?> build() async {
    if (!asked.isCompleted) asked.complete();
    await held.future;
    return const BackendConfig();
  }
}
