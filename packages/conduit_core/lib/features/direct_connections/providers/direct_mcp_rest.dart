import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show imageGenerationEnabledProvider, webSearchEnabledProvider;
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart'
    show kDirectMcpToolIdPrefix;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/web_search/services/direct_web_search_mode.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

/// What a request can't have beside this device's MCP servers.
enum DirectMcpRest {
  /// A search that the provider runs itself. One on this device is a tool as they are.
  webSearch,

  imageGeneration,
}

/// Why this device's MCP servers rest in the Direct chat on screen, or null where they
/// don't. They stay picked ([selectedToolIdsProvider]), and go again once that is off.
final directMcpRestProvider = Provider<DirectMcpRest?>((ref) {
  final search = ref.watch(selectedDirectWebSearchModeProvider);
  if (search == null) return null;
  if (ref.watch(imageGenerationEnabledProvider) &&
      ref.watch(imageGenerationAvailableProvider)) {
    return DirectMcpRest.imageGeneration;
  }
  return search == DirectWebSearchMode.providerHosted &&
          ref.watch(webSearchEnabledProvider) &&
          ref.watch(webSearchAvailableProvider)
      ? DirectMcpRest.webSearch
      : null;
});

/// The tools that go with a message: the picked ones, without this device's MCP servers
/// while they rest. What a composer shows as on is this.
final toolIdsInUseProvider = Provider<List<String>>(_toolIdsInUse);

List<String> _toolIdsInUse(Ref ref) {
  final picked = ref.watch(selectedToolIdsProvider);
  return ref.watch(directMcpRestProvider) == null
      ? picked
      : [
          for (final id in picked)
            if (!id.startsWith(kDirectMcpToolIdPrefix)) id,
        ];
}

/// This library's share of a chat session scope (`ChatSessionScope` in the chat
/// library). What opens one says itself which tools go: nothing of them rests there.
List<Override> chatSessionScopedMcpOverrides() => [
  directMcpRestProvider.overrideWithValue(null),
  toolIdsInUseProvider.overrideWith(_toolIdsInUse),
];
