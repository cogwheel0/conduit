import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  test('a server stays on while a sign-out holds the connections', () async {
    var held = false;
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        deviceConnectionsHeldProvider.overrideWith((ref) => held),
      ],
    );
    addTearDown(container.dispose);
    container.listen(directMcpServersProvider, (_, _) {});
    final tools = container.read(selectedToolIdsProvider.notifier);
    await container
        .read(directMcpServersProvider.notifier)
        .upsert(
          DirectMcpServer(
            id: 'one',
            name: 'Lantern',
            endpoint: 'https://lantern.example/mcp',
          ),
        );
    tools.set(const ['calculator', 'local_mcp:one']);

    held = true;
    container.invalidate(deviceConnectionsHeldProvider);
    expect(await container.read(directMcpServersProvider.future), isEmpty);
    tools.set(const ['local_mcp:one', 'local_mcp:missing']);
    await pumpEventQueue();
    held = false;
    container.invalidate(deviceConnectionsHeldProvider);
    expect(await container.read(directMcpServersProvider.future), hasLength(1));
    await pumpEventQueue();
    expect(container.read(selectedToolIdsProvider), ['local_mcp:one']);
  });
}
