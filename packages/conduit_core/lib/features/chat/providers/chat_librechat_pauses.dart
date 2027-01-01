part of 'chat_providers.dart';

/// The pending action of the LibreChat run writing reply [messageId], or
/// null when none waits.
LibreChatPendingAction? libreChatPendingActionFor(
  dynamic ref,
  String messageId,
) {
  final registry =
      ref.read(libreChatRunRegistryProvider) as LibreChatRunRegistry;
  final run = registry.forMessage(messageId);
  // Once Stop is pressed the pause is over, though the server still holds
  // it until its aborted frame comes: nothing more is put to the user.
  final action = run == null || run._stopRequested ? null : run.pendingAction;
  return action == null ? null : LibreChatPendingAction(action);
}

/// Answers the approval or questions the LibreChat run writing reply
/// [messageId] paused on, with [decisions] for tool calls or [answers] for
/// questions: only for pause [actionId], the one the user saw.
///
/// Throws [PromptAlreadySettled] where LibreChat says that the pause was over
/// before; its card goes all the same.
///
/// LibreChat resumes only with the settings the turn paused with, so the
/// body repeats the turn's own request; a turn followed after reopening its
/// chat never sent one here, and repeats the selected model's instead.
Future<void> resolveLibreChatPendingAction(
  dynamic ref,
  String messageId, String? actionId, {
  Map<String, LibreChatToolDecisionInput>? decisions,
  Map<String, String>? answers,
}) async {
  final registry =
      ref.read(libreChatRunRegistryProvider) as LibreChatRunRegistry;
  final streams =
      ref.read(libreChatStreamClientProvider) as LibreChatStreamClient?;
  final run = registry.forMessage(messageId);
  final raw = run?.pendingAction;
  // A run the user stopped takes no answer, though the server has not let
  // it go yet: it would carry on past the Stop.
  if (run == null || raw == null || streams == null || run._stopRequested ||
      raw['actionId'] != actionId) {
    throw StateError('The paused LibreChat reply is no longer running.');
  }
  final answering = run._answering;
  if (answering != null && _sameLibreChatPause(answering.action, raw)) {
    return answering.request;
  }
  final action = LibreChatPendingAction(raw);
  final turn = run.turn.isNotEmpty
      ? run.turn
      : _libreChatTurnSettingsFor(
          ref.read(selectedModelProvider) as Model?,
          run.conversationId,
        );
  final body = answers != null
      ? action.resumeWithAnswers(
          answers: answers,
          turn: turn,
          generationCreatedAt: run.generationCreatedAt,
        )
      : action.resumeWithDecisions(
          decisions: decisions ?? const {},
          turn: turn,
          generationCreatedAt: run.generationCreatedAt,
        );
  // Who answers it meanwhile hears the same.
  late final Future<void> request;
  request = _resumeLibreChatPause(registry, run, raw, () {
    return streams.resumeAfterAction(body);
  }).whenComplete(() {
    if (identical(run._answering?.request, request)) run._answering = null;
  });
  run._answering = (action: raw, request: request);
  return request;
}

/// [send]s the answer to pause [raw] of [run], whose card goes once it is taken or was
/// too late ([PromptAlreadySettled]).
Future<void> _resumeLibreChatPause(
  LibreChatRunRegistry registry,
  LibreChatRun run,
  Map<String, dynamic> raw,
  Future<void> Function() send,
) async {
  var settled = false;
  try {
    await send();
  } on LibreChatApiException catch (error) {
    // Refused without a code, it says that this pause waits no more: answered,
    // expired, or another by now. The others name what is in the way.
    if (error.statusCode != 409 || error.code != null) rethrow;
    settled = true;
  }
  // The reply goes on now, not when the runner tries the stream again.
  run._endWait?.call();
  void over() {
    if (settled) throw const PromptAlreadySettled();
  }

  if (!_sameLibreChatPause(run.pendingAction, raw)) return over();
  run.pendingAction = null;
  registry._publishAwaiting();
  final assistant = run.assistant;
  if (assistant != null) run.assistant = _withoutPendingAction(assistant);
  // The caller's ref may be a page's, gone if it closed during the resume;
  // the run's registry outlives it.
  registry._ref
      .read(chatMessagesProvider.notifier)
      .updateMessageById(run.assistantMessageId, _withoutPendingAction);
  over();
}

/// Whether [a] and [b] are the same pause: one map, or one `actionId` -- a
/// reconnect's snapshot reports the pause it already had as a new map.
bool _sameLibreChatPause(Map<String, dynamic>? a, Map<String, dynamic>? b) {
  if (identical(a, b)) return true;
  final id = a?['actionId'];
  return id is String && id.isNotEmpty && id == b?['actionId'];
}

ChatMessage _withoutPendingAction(ChatMessage message) {
  final metadata = message.metadata;
  if (metadata == null || !metadata.containsKey(kLibreChatPendingActionKey)) {
    return message;
  }
  return message.copyWith(
    metadata: Map<String, dynamic>.of(metadata)
      ..remove(kLibreChatPendingActionKey),
  );
}
