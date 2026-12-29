import 'package:conduit_core/features/hermes/models/hermes_slash_command.dart';
import 'package:conduit_core/features/hermes/models/hermes_toolset.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'hermes_admin_service.dart' show hermesCapabilitiesFallback;
import 'settled.dart';

/// What a catalog was last read as, for the answer to a change.
typedef HermesCatalogKnown = ({
  List<HermesToolset> toolsets,
  List<HermesSlashCommand> commands,
});

/// The toolsets and commands read by now.
HermesCatalogKnown hermesCatalogKnown(ProviderContainer container) => (
  toolsets: container.read(hermesToolsetsProvider).value ?? const [],
  commands: container.read(hermesSlashCommandsProvider).value ?? const [],
);

/// The agent's skills and toolsets, and the `/` commands a Hermes chat offers
/// (the phone's skill prompts: none when the server says it has no skills).
///
/// A part that can't be read is left out. When none can, that is thrown: an
/// empty catalog would say that the agent has nothing. After a change the
/// gateway took nothing is thrown, and a part is as it was [known].
Future<HermesCatalog> readHermesCatalog(
  ProviderContainer container,
  HermesBackendService service, {
  HermesCatalogKnown? known,
}) async {
  var answered = false;
  (Object, StackTrace)? failure;
  Future<T> part<T>(Future<T> read, T otherwise) async {
    try {
      final value = await read;
      answered = true;
      return value;
    } catch (error, stackTrace) {
      if (refusedByServer(error)) answered = true;
      failure ??= (error, stackTrace);
      return otherwise;
    }
  }

  final skills = await part(
    service.listSkills(),
    const <Map<String, dynamic>>[],
  );
  container.invalidate(hermesToolsetsProvider);
  final toolsets = await part(
    readFirstAnswer(container, hermesToolsetsProvider),
    known?.toolsets ?? const <HermesToolset>[],
  );
  final capabilities = await readSettled(
    container,
    hermesCapabilitiesProvider.future,
  ).catchError((Object _) => hermesCapabilitiesFallback(service));
  var commands = const <HermesSlashCommand>[];
  // A Desktop Gateway lists its commands whatever it says of its skills.
  if (capabilities.skills || service is HermesDesktopApiService) {
    container.invalidate(hermesSlashCommandsProvider);
    commands = await part(
      readFirstAnswer(container, hermesSlashCommandsProvider),
      known?.commands ?? const <HermesSlashCommand>[],
    );
  }
  if (failure case (final error, final stackTrace)?
      when !answered && known == null) {
    Error.throwWithStackTrace(error, stackTrace);
  }
  return HermesCatalog(
    skills: <HermesSkillDto>[
      for (final skill in skills)
        if ((skill['name'] ?? skill['id'])?.toString() case final name?
            when name.trim().isNotEmpty)
          HermesSkillDto(
            name: name,
            description: skill['description']?.toString(),
          ),
    ],
    toolsets: <HermesToolsetDto>[
      for (final toolset in toolsets)
        HermesToolsetDto(
          name: toolset.name,
          label: toolset.label,
          description: toolset.description,
          enabled: toolset.enabled,
          tools: toolset.tools,
        ),
    ],
    commands: <HermesCommandDto>[
      for (final row in commands)
        HermesCommandDto(
          name: row.name,
          description: row.description,
          skill: row.skill,
          action: row.action?.name,
          argumentMode: row.argumentMode,
          aliases: row.aliases,
        ),
    ],
  );
}
