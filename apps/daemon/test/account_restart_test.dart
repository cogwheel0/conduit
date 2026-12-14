import 'dart:io';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

import '../../../packages/conduit_services/test/support/fake_owui_auth_server.dart';
import 'support/runtime.dart';

void main() {
  test('restoring an older account selection never forwards the live bearer '
      'to that server', () async {
    final dir = Directory.systemTemp.createTempSync('account-restart');
    addTearDown(() => dir.delete(recursive: true));
    addTearDown(PreferencesStore.debugReset);
    final first = await FakeOwuiAuthServer.start(users: const {});
    addTearDown(first.close);
    final second = await FakeOwuiAuthServer.start(users: const {});
    addTearDown(second.close);
    final runtime = await startTestRuntime(dir);
    // Disposed below before the restart too; a second dispose does nothing.
    addTearDown(runtime.dispose);
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    await runtime.container.read(authStateManagerProvider.future);
    await storage.saveServerConfigs([
      ServerConfig(id: 'a', name: 'A', url: first.url),
      ServerConfig(id: 'b', name: 'B', url: second.url),
    ]);
    await storage.setActiveServerId('a');
    await storage.saveAuthToken('synthetic-session-a');
    await storage.switchActiveServer(fromServerId: 'a', toServerId: 'b');
    const other = 'synthetic-session-b';
    await storage.saveAuthToken(other);
    // Preferences and the secure store are restored independently.
    await PreferencesStore.putChecked(PreferenceKeys.activeServerId, 'a');
    await runtime.dispose();

    final next = await startTestRuntime(dir);
    addTearDown(next.dispose);
    final container = next.container;
    await container.read(activeServerProvider.future);
    await container.read(authStateManagerProvider.future);
    final api = container.read(apiServiceProvider)!;
    expect(api.serverConfig.id, 'a');
    await api.dio.get<void>('/api/config');
    expect(
      first.headersSeen.any((h) => h['authorization'] == 'Bearer $other'),
      isFalse,
    );
  });
}
