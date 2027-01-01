import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/features/librechat/models/librechat_tools.dart';
import 'package:conduit_core/features/librechat/services/librechat_pause_controller.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart' show UiRequestDetail;

import 'tailscale_refusal_error.dart';
import 'ui_requests_service.dart';

/// What became of a pause put to the windows.
enum LibreChatPauseOutcome {
  /// Every card was answered and the run goes on with the answers.
  resumed,

  /// The turn that asked is over (stopped, finished, another account in
  /// charge), or there was nothing to put to a window: nothing more is
  /// done for it.
  left,
}

/// Puts what a LibreChat run paused on to the windows, one card at a time,
/// and resumes the run once every card is answered, by the core's rule for
/// a pause ([LibreChatPauseController]): each tool call offers every
/// decision the server allows for it, each question its choices, answered
/// by their values.
///
/// A card waits until it is answered. Nothing here refuses, rejects or
/// stops on its own: with no window to put it to, the pause waits for one
/// while its turn still asks, and a card every window closed comes back
/// when one is there again. It ends when [asking] says the turn no longer
/// waits on it, and its card goes when [until] completes (the turn ended,
/// or the account in charge changed).
///
/// An answer the core does not take (an edit that is not a JSON object, an
/// empty response) puts the card back with the reason and what was typed;
/// answers that could not be sent put the last card back to be answered
/// again.
Future<LibreChatPauseOutcome> answerLibreChatPause(
  LibreChatPendingAction action, {
  required UiRequestsService? windows,
  required String Function() chatId,
  required bool Function() asking,
  required LibreChatPauseResolver resume,
  required Future<void> until,
}) async {
  Map<String, String>? heldBack;
  final pause = LibreChatPauseController(
    action,
    resolve: ({decisions, answers}) async {
      heldBack = null;
      final sent = await sentOrHeldBack(
        () => resume(decisions: decisions, answers: answers),
      );
      heldBack = sent.heldBack;
      if (heldBack != null) throw StateError('held back for Tailscale');
    },
  );
  // Why the card is put again, and what was typed: shown on it.
  LibreChatPauseStep? problem;
  String? typed;
  // The answer of which nothing is known: none but it goes out from then on.
  LastAnswer? unconfirmed;
  var over = false;
  unawaited(until.whenComplete(() => over = true));
  while (!over && asking()) {
    final card = pause.current;
    if (card == null || windows == null) return LibreChatPauseOutcome.left;
    if (!windows.canAsk) {
      if (!await windows.windowBack(until)) return LibreChatPauseOutcome.left;
      continue;
    }
    // The controller keeps that a send failed until the next one goes out: an
    // answer it did not take since is the reason now.
    final failed = pause.failed && problem == null;
    final reply = await windows.askLibreChatPause(
      chatId: chatId(),
      card: card,
      actionId: action.actionId,
      last: unconfirmed ?? (failed ? kAnswerFailed : null),
      heldBack: failed ? heldBack : null,
      refusal: problem,
      typed: typed,
      until: until,
    );
    try {
      if (over || !asking()) return LibreChatPauseOutcome.left;
      // Every window went, or the card was taken back: nothing was decided,
      // and the card is put again once a window is there.
      if (!reply.answered) continue;
      final before = unconfirmed;
      if (before != null && reply.choice != UiRequestDetail.again) continue;
      final step = before == null
          ? await _take(pause, card, reply.choice, reply.text)
          : await pause.sendAgain();
      switch (step) {
        case LibreChatPauseStep.sent:
          return LibreChatPauseOutcome.resumed;
        case LibreChatPauseStep.settled:
          return LibreChatPauseOutcome.left;
        case LibreChatPauseStep.unsure:
          unconfirmed = (
            failed: pause.failed,
            unsure: true,
            again: true,
            given: before == null ? _given(card, reply) : before.given,
          );
          problem = null;
        case LibreChatPauseStep.next ||
            LibreChatPauseStep.failed ||
            LibreChatPauseStep.stale ||
            LibreChatPauseStep.busy:
          problem = null;
          typed = null;
        case LibreChatPauseStep.notAllowed ||
            LibreChatPauseStep.invalidArguments ||
            LibreChatPauseStep.empty:
          problem = step;
          typed = reply.text;
      }
    } finally {
      windows.answerIsOver(reply.requestId);
    }
  }
  return LibreChatPauseOutcome.left;
}

/// What a card says was answered to [card]: the decision, or what was said.
String? _given(
  LibreChatPauseCard card,
  ({String requestId, String choice, String? text, bool answered}) reply,
) => switch (card) {
  LibreChatToolCard() =>
    reply.choice == LibreChatToolDecision.respond.name
        ? reply.text
        : reply.choice,
  LibreChatQuestionCard(:final choices) =>
    reply.choice == 'options'
        ? [
            for (final place in _places(reply.text) ?? const <int>[])
              if (place >= 0 && place < choices.length) choices[place].label,
          ].join(', ')
        : reply.text,
};

/// The window's answer to [card], taken by the controller.
Future<LibreChatPauseStep> _take(
  LibreChatPauseController pause,
  LibreChatPauseCard card,
  String choice,
  String? text,
) async {
  try {
    switch (card) {
      case LibreChatToolCard():
        final decision = LibreChatToolDecision.values
            .where((decision) => decision.name == choice)
            .firstOrNull;
        if (decision == null) return LibreChatPauseStep.notAllowed;
        return await pause.decide(card.id, switch (decision) {
          LibreChatToolDecision.edit => LibreChatToolDecisionInput(
            decision,
            editedArguments: LibreChatPauseController.editedArguments(
              text ?? '',
            ),
          ),
          LibreChatToolDecision.respond => LibreChatToolDecisionInput(
            decision,
            responseText: text?.trim(),
          ),
          _ => LibreChatToolDecisionInput(decision),
        });
      case LibreChatQuestionCard():
        // Choices picked come by their places in `detail.options`; words
        // typed (or a label, as the phone answers) with `answer`, which a
        // question card's `allow` also means.
        if (choice == 'options') {
          final places = _places(text);
          final answer = places == null ? null : card.answerForPlaces(places);
          if (answer == null) return LibreChatPauseStep.empty;
          return await pause.answer(card.id, answer);
        }
        if (choice != 'answer' && choice != 'allow') {
          return LibreChatPauseStep.empty;
        }
        return await pause.answer(card.id, card.answerFor(text ?? ''));
    }
  } on Object catch (error, stackTrace) {
    DebugLogger.error(
      'librechat-action-failed',
      scope: 'daemon/turns',
      error: error,
      stackTrace: stackTrace,
    );
    return LibreChatPauseStep.failed;
  }
}

/// [text] as a JSON list of whole numbers, else null.
List<int>? _places(String? text) {
  if (text == null) return null;
  try {
    final decoded = jsonDecode(text);
    if (decoded is! List || decoded.any((place) => place is! int)) return null;
    return decoded.cast<int>();
  } on FormatException {
    return null;
  }
}
