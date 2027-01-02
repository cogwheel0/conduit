import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit/features/chat/widgets/composer_overflow_items.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_rest.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _RejectWrites extends InMemoryKeyValueStore {
  @override
  Future<bool> setBool(String key, bool value) async => false;
}

void main() {
  testWidgets('enabling Web Search on a server keeps local MCP picks', (
    tester,
  ) async {
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          selectedModelProvider.overrideWithValue(
            const Model(id: 'server', name: 'Server'),
          ),
        ],
        child: Consumer(
          builder: (context, widgetRef, child) {
            ref = widgetRef;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    ref.read(selectedToolIdsProvider.notifier).set(['local_mcp:home']);
    setComposerOverflowSelection(
      ref,
      actionId: ComposerOverflowActionIds.webSearch,
      selected: true,
    );
    expect(ref.read(webSearchEnabledProvider), isTrue);
    expect(
      ref.read(webSearchEnabledProvider.notifier).enabledForComparison,
      isTrue,
    );
    expect(ref.read(selectedToolIdsProvider), ['local_mcp:home']);
  });

  testWidgets('removing the last MCP tool restores provider-hosted search', (
    tester,
  ) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final registry = DirectModelRegistry();
    final model = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'profile',
        name: 'Test',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'https://example.test',
      ),
      [
        DirectRemoteModel(
          id: 'model',
          capabilities: const {'ollama_cloud': true, 'web_search': true},
        ),
      ],
    ).single;
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          selectedModelProvider.overrideWithValue(model),
          directModelRegistryProvider.overrideWithValue(registry),
        ],
        child: Consumer(
          builder: (context, widgetRef, child) {
            ref = widgetRef;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await ref.read(webSearchEnabledProvider.notifier).setFromComposer(true);
    final action = ComposerOverflowActionIds.tool('local_mcp:home');
    setComposerOverflowSelection(ref, actionId: action, selected: true);
    expect(ref.read(webSearchEnabledProvider), isFalse);
    setComposerOverflowSelection(ref, actionId: action, selected: false);
    expect(ref.read(webSearchEnabledProvider), isTrue);

    setComposerOverflowSelection(ref, actionId: action, selected: true);
    expect(ref.read(webSearchEnabledProvider), isFalse);
    expect(ref.read(composerWebSearchProvider), isTrue);
    toggleComposerOverflowSelection(ref, ComposerOverflowActionIds.webSearch);
    await tester.pump();
    expect(ref.read(composerWebSearchProvider), isFalse);
    expect(ref.read(selectedToolIdsProvider), ['local_mcp:home']);
    expect(PreferencesStore.getBool(PreferencesStore.keys().single), isFalse);
    setComposerOverflowSelection(ref, actionId: action, selected: false);
    expect(ref.read(webSearchEnabledProvider), isFalse);

    setComposerOverflowSelection(ref, actionId: action, selected: true);
    toggleComposerOverflowSelection(ref, ComposerOverflowActionIds.webSearch);
    await tester.pump();
    expect(ref.read(webSearchEnabledProvider), isTrue);
    expect(ref.read(toolIdsInUseProvider), isEmpty);
    expect(ref.read(selectedToolIdsProvider), ['local_mcp:home']);
    toggleComposerOverflowSelection(ref, ComposerOverflowActionIds.webSearch);
    await tester.pump();
    expect(ref.read(toolIdsInUseProvider), ['local_mcp:home']);
    setComposerOverflowSelection(ref, actionId: action, selected: false);

    PreferencesStore.debugOverride(_RejectWrites());
    var notices = 0;
    toggleComposerOverflowSelection(
      ref,
      ComposerOverflowActionIds.webSearch,
      onWebSearchSaveFailed: () => notices++,
    );
    await tester.pump();
    expect(notices, 1);
    expect(ref.read(webSearchEnabledProvider), isTrue);
  });
}
