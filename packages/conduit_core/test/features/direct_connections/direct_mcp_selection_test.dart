import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_rest.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/web_search/services/direct_web_search_mode.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  const picked = ['calculator', 'local_mcp:lantern'];
  for (final (mode, feature, rest) in [
    (DirectWebSearchMode.providerHosted, webSearchEnabledProvider, DirectMcpRest.webSearch),
    (DirectWebSearchMode.onDevice, webSearchEnabledProvider, null),
    (DirectWebSearchMode.onDevice, imageGenerationEnabledProvider, DirectMcpRest.imageGeneration),
    (null, webSearchEnabledProvider, null),
  ]) {
    test('with the search ${mode?.name ?? 'of a server'}, '
        '${feature == webSearchEnabledProvider ? 'Web Search' : 'Image Generation'} '
        '${rest == null ? 'leaves the MCP servers on' : 'has them rest until it is off'}',
        () {
      final container = ProviderContainer(
        overrides: [
          selectedDirectWebSearchModeProvider.overrideWithValue(mode),
          webSearchAvailableProvider.overrideWithValue(true),
          imageGenerationAvailableProvider.overrideWithValue(true),
          selectedModelProvider.overrideWithValue(null),
          chatPicksSessionProvider.overrideWith(_Picks.new),
        ],
      );
      addTearDown(container.dispose);
      container.read(selectedToolIdsProvider.notifier).set(picked);
      void turn(bool on) => feature == webSearchEnabledProvider
          ? container.read(webSearchEnabledProvider.notifier).set(on)
          : container.read(imageGenerationEnabledProvider.notifier).set(on);
      final resting = rest == null ? picked : ['calculator'];

      expect(container.read(toolIdsInUseProvider), picked);
      turn(true);
      expect(container.read(directMcpRestProvider), rest);
      expect(container.read(toolIdsInUseProvider), resting);
      expect(container.read(selectedToolIdsProvider), picked);
      turn(false);
      expect(container.read(toolIdsInUseProvider), picked);

      // A new chat begins without the feature.
      turn(true);
      container.read(chatPicksSessionProvider.notifier).newConversation();
      expect(container.read(toolIdsInUseProvider), picked);
    });
  }

  test('what goes with a turn goes by the model that answers it, in a chat of '
      "its own by that chat's switches", () {
    final registry = DirectModelRegistry();
    final models = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'marsh',
        name: 'Marsh',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://marsh.example',
      ),
      [
        DirectRemoteModel(
          id: 'searches-itself',
          capabilities: const {'ollama_cloud': true, 'web_search': true},
        ),
        DirectRemoteModel(id: 'plain'),
      ],
    );
    final overrides = [
      directModelRegistryProvider.overrideWithValue(registry),
      apiServiceProvider.overrideWithValue(null),
    ];
    final container = ProviderContainer(
      overrides: [
        ...overrides,
        selectedModelProvider.overrideWithValue(models.last),
        chatPicksSessionProvider.overrideWith(_Picks.new),
      ],
    );
    addTearDown(container.dispose);
    void chosen(ProviderContainer chat) {
      chat.read(selectedToolIdsProvider.notifier).set(picked);
      chat.read(webSearchEnabledProvider.notifier).set(true);
    }

    chosen(container);
    expect(container.read(toolIdsInUseProvider), picked);
    expect(toolIdsInUseFor(container.read, models.first), ['calculator']);
    expect(toolIdsInUseFor(container.read, models.last), picked);

    final chat = ProviderContainer(
      parent: container,
      overrides: [
        selectedToolIdsProvider.overrideWith(SelectedToolIds.new),
        webSearchEnabledProvider.overrideWith(WebSearchEnabledNotifier.new),
        ...chatSessionScopedMcpOverrides(),
      ],
    );
    addTearDown(chat.dispose);
    chat.read(selectedToolIdsProvider.notifier).set(picked);
    expect(toolIdsInUseFor(chat.read, models.first), picked);
    chosen(chat);
    expect(toolIdsInUseFor(chat.read, models.first), ['calculator']);
    expect(toolIdsInUseFor(chat.read, models.last), picked);
    expect(
      toolIdsInUseFor(chat.read, models.first, picked: ['local_mcp:owls']),
      isEmpty,
    );
  });

  test('the MCP servers rest, too, as another model is picked whose provider '
      'searches itself', () {
    var mode = DirectWebSearchMode.onDevice;
    final container = ProviderContainer(
      overrides: [
        selectedDirectWebSearchModeProvider.overrideWith((ref) => mode),
        webSearchAvailableProvider.overrideWithValue(true),
        imageGenerationAvailableProvider.overrideWithValue(false),
        selectedModelProvider.overrideWithValue(null),
        chatPicksSessionProvider.overrideWith(_Picks.new),
      ],
    );
    addTearDown(container.dispose);
    container.read(selectedToolIdsProvider.notifier).set(picked);
    container.read(webSearchEnabledProvider.notifier).set(true);
    expect(container.read(toolIdsInUseProvider), picked);
    for (final next in [
      DirectWebSearchMode.providerHosted,
      DirectWebSearchMode.onDevice,
    ]) {
      mode = next;
      container.invalidate(selectedDirectWebSearchModeProvider);
      expect(
        container.read(toolIdsInUseProvider),
        next == DirectWebSearchMode.onDevice ? picked : ['calculator'],
      );
    }
  });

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

final class _Picks extends ChatPicksSession {
  @override
  Object build() => Object();
}
