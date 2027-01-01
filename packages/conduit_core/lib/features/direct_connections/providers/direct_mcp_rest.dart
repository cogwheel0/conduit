import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show imageGenerationEnabledProvider, webSearchEnabledProvider;
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart'
    show kDirectMcpToolIdPrefix;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/web_search/services/direct_web_search_mode.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

/// What a request can't have beside this device's MCP servers.
enum DirectMcpRest {
  /// A search that the provider runs itself. One on this device is a tool as they are.
  webSearch,

  imageGeneration,
}

/// What is on, of what can't go beside this device's MCP servers.
Set<DirectMcpRest> _restsBeside(
  DirectWebSearchMode? search, {
  required bool Function() webSearch,
  required bool Function() imageGeneration,
}) => {
  if (search != null && imageGeneration()) DirectMcpRest.imageGeneration,
  if (search == DirectWebSearchMode.providerHosted && webSearch())
    DirectMcpRest.webSearch,
};

/// Why this device's MCP servers rest in the Direct chat on screen, or null where they
/// don't. They stay picked ([selectedToolIdsProvider]), and go again once that is off.
final directMcpRestProvider = Provider<DirectMcpRest?>(
  (ref) => _restsBeside(
    ref.watch(selectedDirectWebSearchModeProvider),
    webSearch: () =>
        ref.watch(webSearchEnabledProvider) &&
        ref.watch(webSearchAvailableProvider),
    imageGeneration: () =>
        ref.watch(imageGenerationEnabledProvider) &&
        ref.watch(imageGenerationAvailableProvider),
  ).firstOrNull,
);

/// The tools that go with a message: the picked ones, without this device's MCP servers
/// while they rest. What a composer shows as on is this.
final toolIdsInUseProvider = Provider<List<String>>(_toolIdsInUse);

List<String> _toolIdsInUse(Ref ref) => _withoutResting(
  ref.watch(selectedToolIdsProvider),
  ref.watch(directMcpRestProvider),
);

List<String> _withoutResting(List<String> picked, DirectMcpRest? rest) =>
    rest == null
    ? picked
    : [
        for (final id in picked)
          if (!id.startsWith(kDirectMcpToolIdPrefix)) id,
      ];

/// [toolIdsInUseProvider] for a turn that [model] answers, which need not be the one the
/// composer shows.
List<String> toolIdsInUseFor(FeatureAvailabilityReader read, Model? model) {
  final rest = read(_serversRestProvider)
      ? _restsBeside(
          directWebSearchModeOf(read, model),
          webSearch: () =>
              read(webSearchEnabledProvider) &&
              webSearchAvailableFor(read, model),
          imageGeneration: () =>
              read(imageGenerationEnabledProvider) &&
              imageGenerationAvailableFor(read, model),
        ).firstOrNull
      : null;
  return _withoutResting(read(selectedToolIdsProvider), rest);
}

final _serversRestProvider = Provider<bool>((_) => true);

/// This library's share of a chat session scope (`ChatSessionScope` in the chat
/// library). What opens one says itself which tools go: nothing of them rests there.
List<Override> chatSessionScopedMcpOverrides() => [
  _serversRestProvider.overrideWithValue(false),
  directMcpRestProvider.overrideWithValue(null),
  toolIdsInUseProvider.overrideWith(_toolIdsInUse),
];
