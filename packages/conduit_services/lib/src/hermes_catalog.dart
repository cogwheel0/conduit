import 'package:conduit_core/features/hermes/models/hermes_slash_command.dart';
import 'package:conduit_core/features/hermes/models/hermes_toolset.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'hermes_admin_service.dart' show hermesCapabilitiesFallback;
import 'settled.dart';

/// Each part as a gateway's client last read it: never another connection's.
final _lastRead = Expando<HermesCatalog>();

/// What a change to [service]'s catalog starts from, for its answer.
HermesCatalog hermesCatalogKnown(HermesBackendService service) =>
    _lastRead[service] ?? const HermesCatalog();

/// The agent's skills and toolsets, and the `/` commands a Hermes chat offers
/// (the phone's skill prompts: none when the server says it has no skills).
///
/// A part that can't be read is left out. When none can, that is thrown: an
/// empty catalog would say that the agent has nothing. After a change the
/// gateway took nothing is thrown, and a part is as it was [known].
Future<HermesCatalog> readHermesCatalog(
  ProviderContainer container,
  HermesBackendService service, {
  HermesCatalog? known,
}) async {
  var answered = false;
  (Object, StackTrace)? failure;
  Future<List<T>?> part<T>(Future<List<T>> read) async {
    try {
      final rows = await read;
      answered = true;
      return rows;
    } catch (error, stackTrace) {
      if (refusedByServer(error)) answered = true;
      failure ??= (error, stackTrace);
      return null;
    }
  }

  final skills = (await part(service.listSkills()))
      ?.map(_skill)
      .nonNulls
      .toList(growable: false);
  container.invalidate(hermesToolsetsProvider);
  final toolsets = (await part(
    readFirstAnswer(container, hermesToolsetsProvider),
  ))?.map(_toolset).toList(growable: false);
  final capabilities = await readSettled(
    container,
    hermesCapabilitiesProvider.future,
  ).catchError((Object _) => hermesCapabilitiesFallback(service));
  List<HermesCommandDto>? commands = const [];
  // A Desktop Gateway lists its commands whatever it says of its skills.
  if (capabilities.skills || service is HermesDesktopApiService) {
    container.invalidate(hermesSlashCommandsProvider);
    commands = (await part(
      readFirstAnswer(container, hermesSlashCommandsProvider),
    ))?.map(_command).toList(growable: false);
  }
  if (failure case (final error, final stackTrace)?
      when !answered && known == null) {
    Error.throwWithStackTrace(error, stackTrace);
  }
  HermesCatalog over(HermesCatalog before) => HermesCatalog(
    skills: skills ?? before.skills,
    toolsets: toolsets ?? before.toolsets,
    commands: commands ?? before.commands,
  );
  _lastRead[service] = over(known ?? hermesCatalogKnown(service));
  return over(known ?? const HermesCatalog());
}

HermesSkillDto? _skill(Map<String, dynamic> skill) {
  final name = (skill['name'] ?? skill['id'])?.toString();
  return name == null || name.trim().isEmpty
      ? null
      : HermesSkillDto(
          name: name,
          description: skill['description']?.toString(),
        );
}

HermesToolsetDto _toolset(HermesToolset toolset) => HermesToolsetDto(
  name: toolset.name,
  label: toolset.label,
  description: toolset.description,
  enabled: toolset.enabled,
  tools: toolset.tools,
);

HermesCommandDto _command(HermesSlashCommand row) => HermesCommandDto(
  name: row.name,
  description: row.description,
  skill: row.skill,
  action: row.action?.name,
  argumentMode: row.argumentMode,
  aliases: row.aliases,
);
