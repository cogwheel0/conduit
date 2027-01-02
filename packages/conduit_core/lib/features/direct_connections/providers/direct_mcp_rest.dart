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

/// What a request to [model] can't have beside this device's MCP servers, of what it can
/// have at all: nothing where it isn't a Direct one.
Set<DirectMcpRest> directMcpRestsBeside(
  FeatureAvailabilityReader read,
  Model? model,
) => _restsBeside(
  directWebSearchModeOf(read, model),
  webSearch: () => webSearchAvailableFor(read, model),
  imageGeneration: () => imageGenerationAvailableFor(read, model),
);

/// Of what can't go beside this device's MCP servers, what the two say of it.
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
final directMcpRestProvider = Provider<DirectMcpRest?>(_directMcpRest);

DirectMcpRest? _directMcpRest(Ref ref) => _restsBeside(
  ref.watch(selectedDirectWebSearchModeProvider),
  webSearch: () =>
      ref.watch(webSearchEnabledProvider) &&
      ref.watch(webSearchAvailableProvider),
  imageGeneration: () =>
      ref.watch(imageGenerationEnabledProvider) &&
      ref.watch(imageGenerationAvailableProvider),
).firstOrNull;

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
/// composer shows; of [picked], where the turn names its own.
List<String> toolIdsInUseFor(
  FeatureAvailabilityReader read,
  Model? model, {
  List<String>? picked,
}) => _withoutResting(
  picked ?? read(selectedToolIdsProvider),
  _restsBeside(
    directWebSearchModeOf(read, model),
    webSearch: () =>
        webSearchAvailableFor(read, model) &&
        read(webSearchEnabledProvider.notifier).enabledForModel(model),
    imageGeneration: () =>
        read(imageGenerationEnabledProvider) &&
        imageGenerationAvailableFor(read, model),
  ).firstOrNull,
);

/// This library's share of a chat session scope (`ChatSessionScope` in the chat
/// library): what rests there goes by the scope's own model and switches.
List<Override> chatSessionScopedMcpOverrides() => [
  directMcpRestProvider.overrideWith(_directMcpRest),
  toolIdsInUseProvider.overrideWith(_toolIdsInUse),
];
