part of 'models_service.dart';

/// A coding agent's place on the wire, from its model id; null when [id] is
/// not an agent's. [model] is the agent's own model as the server listed it;
/// without it, the id names the model (Open WebUI 0.13.4's id holds only a
/// slug of it).
TerminalAgentDto? terminalAgentDto(
  String? id, {
  String? terminalName,
  String? model,
}) {
  final agent = parseTerminalAgentModelId(id);
  if (agent == null) return null;
  final name = terminalName?.trim();
  return TerminalAgentDto(
    terminalId: agent.terminalId,
    terminalName: name == null || name.isEmpty ? null : name,
    agent: agent.provider,
    agentName: terminalAgentName(agent.provider),
    model: model ?? terminalAgentModelNameOfId(id)!,
  );
}

/// The coding agent [conversation] was saved with, while the chat's own
/// [pick] is not it: the window offers Switch to it.
String? _chatAgent(Conversation? conversation, core.Model? pick) {
  final id = conversation?.model;
  return isTerminalAgentModelId(id) && pick?.id != id ? id : null;
}

/// The coding agents [conversation]'s replies came from, named as the
/// picker names them.
Map<String, String> _agentNames(Conversation? conversation) {
  if (conversation == null) return const <String, String>{};
  return <String, String>{
    for (final id in <String>[
      ?conversation.model,
      for (final message in conversation.messages) ?message.model,
    ])
      id: ?terminalAgentDisplayName(id),
  };
}

Future<List<DirectConnectionProfile>> _directProfiles(
  ProviderContainer container,
) async {
  try {
    return await readSettled(
      container,
      directConnectionProfilesProvider.future,
    );
  } on Object {
    return container.read(directConnectionProfilesProvider).value ??
        const <DirectConnectionProfile>[];
  }
}

/// The capability names the server reported, as a flat list.
///
/// `capabilities` is a free-form map on the server's side and gains keys
/// without warning, so this reports the ones that are true rather than
/// mapping them onto a fixed struct that would silently drop the rest.
///
/// A window says from these fields where a model runs, so what makes one
/// this device's own (its connection, Apple's `apple_*` names) is told only
/// of a model the app itself made: a server controls its models' metadata.
ModelSummary Function(core.Model) _summarizer(
  ProviderContainer container, {
  List<DirectConnectionProfile>? profiles,
}) {
  final registry = container.read(directModelRegistryProvider);
  late final resolvedProfiles =
      profiles ??
      container.read(directConnectionProfilesProvider).value ??
      const <DirectConnectionProfile>[];
  return (model) {
    final binding = registry.ollamaForPicker(model, resolvedProfiles);
    final apple = isAppleFoundationModel(model);
    return ModelSummary(
      id: model.id,
      name: model.name,
      description: model.description,
      capabilities: <String>[
        for (final entry
            in (model.capabilities ?? const <String, dynamic>{}).entries)
          if (entry.value == true &&
              (apple || !entry.key.startsWith('apple_')))
            entry.key,
      ]..sort(),
      connection: isLocallyMintedDirectModel(model)
          ? (model.metadata?['directProfileName'] as String?)
          : null,
      ollama: binding == null
          ? null
          : OllamaModelRef(
              profileId: binding.profileId,
              remoteModelId: binding.remoteModelId,
            ),
      device: tetherModelDeviceTag(model),
      origin: _origin(model),
      logo: _logo(model),
      agent: terminalAgentDto(
        model.id,
        // The server's metadata, copied as sent: only text names a terminal.
        terminalName: switch (model.metadata?[kTerminalAgentTerminalNameKey]) {
          final String name => name,
          _ => null,
        },
        model: terminalAgentModelName(model),
      ),
    );
  };
}

ModelOrigin _origin(core.Model model) => switch (model) {
  _ when isAppleFoundationModel(model) => ModelOrigin.apple,
  _ when isLocallyMintedDirectModel(model) => ModelOrigin.direct,
  _ when isHermesModel(model) => ModelOrigin.hermes,
  _ when isLibreChatModel(model) => ModelOrigin.libreChat,
  _ => ModelOrigin.openWebUi,
};

/// The models.dev logo the core picks for a direct model, by id; none
/// for the server's own models, which have their own pictures.
String? _logo(core.Model model) {
  if (!isLocallyMintedDirectModel(model)) return null;
  final url = directModelLogoAvatarUrl(model);
  return url?.substring(kModelLogoUrlScheme.length);
}
