import 'dart:async';

import 'package:conduit_core/features/chat/composer/composer_availability.dart'
    show ComposerAvailabilityRead;
import 'package:conduit_core/features/chat/composer/composer_commands.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show terminalIdForModelRequest;
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider;
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// How long the `$` suggestions look for the terminal's own skills.
const _terminalWait = Duration(seconds: 10);

/// The id of a skill on a terminal, as the mention's pattern on the server has
/// it: anything else would stay in the message as text.
final _terminalSkillId = RegExp(r'^terminal:[^|>\s]+$');

/// What would end a mention's label, or its line.
final _labelEnds = RegExp(r'[|>\s]+');

/// Whether [skill] is on the chat's terminal, not on the server.
bool isTerminalSkill(WorkspaceSkillSummary skill) =>
    _terminalSkillId.hasMatch(skill.id);

/// The skills that match [query] on the machine that the chat's turns run on,
/// which the server offers its model. None where they run on none, and none,
/// without a word, where it doesn't answer: as Open WebUI's own page.
/// [machine] finds the terminal of a chat that isn't the one [read] is for.
Future<List<WorkspaceSkillSummary>> searchTerminalSkills(
  ComposerAvailabilityRead read, {
  required String query,
  Future<SkillsMachine?> Function()? machine,
}) async {
  if (!read(terminalSkillsSupportedProvider)) return const [];
  try {
    return await _terminalSkills(
      read,
      query,
      machine ?? () => _machineOfChat(read),
    ).timeout(_terminalWait);
  } catch (error) {
    DebugLogger.warning(
      'terminal-skills-failed',
      scope: 'chat/skills',
      data: {'errorType': error.runtimeType.toString()},
    );
    return const [];
  }
}

/// A chat's terminal, and the chat's own session on it.
typedef SkillsMachine = ({TerminalServerInfo server, String scope});

Future<SkillsMachine?> _machineOfChat(ComposerAvailabilityRead read) async {
  final scope = read(terminalSessionScopeIdProvider);
  final model = read(selectedModelProvider);
  final chosen = terminalIdForModelRequest(
    model,
    selectedTerminalId: read(selectedTerminalIdProvider),
  );
  if (chosen == null) return null;
  // The one that the turns name, or none: no other stands in for one that is gone.
  final server = (await read(terminalAvailableServersProvider.future))
      .where((server) => server.isNamed(chosen))
      .firstOrNull
      ?.forModel(model?.id);
  return server == null || server.needsModel
      ? null
      : (server: server, scope: scope);
}

Future<List<WorkspaceSkillSummary>> _terminalSkills(
  ComposerAvailabilityRead read,
  String query,
  Future<SkillsMachine?> Function() machine,
) async {
  final service = read(terminalServiceProvider);
  final on = await machine();
  if (service == null || on == null) return const [];
  final response = await service.requestComputer(
    on.server,
    'skills',
    sessionScopeId: on.scope,
  );
  if (response.data is! List) return const [];
  final wanted = query.trim().toLowerCase();
  return filterComposerSkills([
    for (final row in response.data as List)
      if (row is Map && _terminalSkillId.hasMatch('${row['id']}'))
        if ('${row['name'] ?? ''} ${row['description'] ?? ''}'
            .toLowerCase()
            .contains(wanted))
          WorkspaceSkillSummary(
            id: '${row['id']}',
            name: '${row['name'] ?? ''}'.replaceAll(_labelEnds, ' ').trim(),
            userId: '',
            description: row['description']?.toString(),
          ),
  ]);
}

/// The `$` suggestions for [query]: the server's skills as soon as they are
/// there, then those of the chat's terminal behind them. Nothing is said to be
/// found by neither before both have answered. The server's failure is told only
/// where the terminal has none either.
Stream<List<WorkspaceSkillSummary>> composerSkills(
  ComposerAvailabilityRead read,
  ApiService api, {
  required String query,
}) async* {
  final terminal = searchTerminalSkills(read, query: query);
  var skills = const <WorkspaceSkillSummary>[];
  (Object, StackTrace)? failure;
  try {
    skills = await searchComposerSkills(api, query: query);
  } catch (error, stackTrace) {
    failure = (error, stackTrace);
  }
  if (skills.isNotEmpty) yield skills;
  final there = await terminal;
  if (there.isEmpty && failure != null) {
    Error.throwWithStackTrace(failure.$1, failure.$2);
  }
  if (there.isNotEmpty || skills.isEmpty) yield [...skills, ...there];
}
