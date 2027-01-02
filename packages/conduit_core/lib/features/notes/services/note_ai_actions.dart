import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/read_settled.dart';

/// How an AI action on a note ended.
enum NoteAiOutcome {
  /// The model answered; [NoteAiResult.text] holds it.
  done,

  /// The note has no content to work from.
  noContent,

  /// The server has no model to ask.
  noModel,

  /// There is no server connection; nothing is shown.
  unavailable,

  /// The model answered with nothing; nothing changes.
  empty,

  /// The request failed.
  failed,
}

class NoteAiResult {
  const NoteAiResult(this.outcome, [this.text]);

  final NoteAiOutcome outcome;
  final String? text;
}

/// The model a note's server is asked with: the one chosen for chats where it is the
/// server's, else the one new chats start on, else the server's first. Null where it
/// has none: the model of another service is never asked for there. Throws where the
/// server's list can't be read.
Future<String?> noteModelId(ProviderContainer container) async {
  bool isServers(Model model) =>
      ModelService.of(model).isOpenWebUi && !isTerminalAgentModel(model);

  final chosen = container.read(selectedModelProvider);
  if (chosen != null && isServers(chosen)) return chosen.id;
  final listed = await readFirstAnswer(container, modelsProvider);
  final servers = [
    for (final model in listed)
      if (isServers(model) && !model.isHidden) model,
  ];
  try {
    await readFirstAnswer(container, personalizationSettingsProvider);
  } catch (_) {
    // The account's default isn't known, then.
  }
  return (newChatsDefault(container.read, servers) ?? servers.firstOrNull)?.id;
}

/// A generated title for the note's [markdown], from [noteModelId]'s model.
Future<NoteAiResult> generateNoteTitle(
  ProviderContainer container,
  String markdown,
) => _run(
  container,
  markdown,
  (ApiService api, String content, String modelId) =>
      api.generateNoteTitle(content, modelId: modelId),
);

/// The note's [markdown] enhanced by [noteModelId]'s model (the reply is
/// markdown).
Future<NoteAiResult> enhanceNote(
  ProviderContainer container,
  String markdown,
) => _run(
  container,
  markdown,
  (ApiService api, String content, String modelId) =>
      api.enhanceNoteContent(content, modelId: modelId),
);

Future<NoteAiResult> _run(
  ProviderContainer container,
  String markdown,
  Future<String?> Function(ApiService api, String content, String modelId)
  request,
) async {
  final String content = markdown.trim();
  if (content.isEmpty) return const NoteAiResult(NoteAiOutcome.noContent);

  final ApiService? api = container.read(apiServiceProvider);
  if (api == null) return const NoteAiResult(NoteAiOutcome.unavailable);

  try {
    final String? model = await noteModelId(container);
    // Another account's model, by now.
    if (container.read(apiServiceProvider)?.serverConfig.id !=
        api.serverConfig.id) {
      return const NoteAiResult(NoteAiOutcome.unavailable);
    }
    if (model == null) return const NoteAiResult(NoteAiOutcome.noModel);

    final String? text = await request(api, content, model);
    if (text == null || text.isEmpty) {
      return const NoteAiResult(NoteAiOutcome.empty);
    }
    return NoteAiResult(NoteAiOutcome.done, text);
  } catch (error) {
    DebugLogger.warning(
      'note-ai-failed',
      scope: 'notes/ai',
      data: {'errorType': error.runtimeType.toString()},
    );
    return const NoteAiResult(NoteAiOutcome.failed);
  }
}
