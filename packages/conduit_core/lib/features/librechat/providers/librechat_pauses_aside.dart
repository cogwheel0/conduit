import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart'
    show HermesClarifyDraft;
import 'package:conduit_core/features/librechat/models/librechat_tools.dart'
    show LibreChatToolDecision;

import 'librechat_providers.dart' show libreChatSessionHandleProvider;

/// What is filled in for paused runs and not sent, by the pause's action id: in memory,
/// for a card that leaves the screen with its chat. Another session has none of it.
final libreChatPausesAsideProvider = Provider<LibreChatPausesAside>((ref) {
  ref.watch(libreChatSessionHandleProvider);
  return LibreChatPausesAside();
});

final class LibreChatPausesAside {
  final _pauses = <String, LibreChatPauseAside>{};

  /// Without an id a pause can't be told from another: nothing of it is kept.
  LibreChatPauseAside of(String? actionId) => actionId == null
      ? LibreChatPauseAside()
      : _pauses[actionId] ??= LibreChatPauseAside();

  /// The pause is answered, or settled.
  void forget(String? actionId) => _pauses.remove(actionId);
}

final class LibreChatPauseAside {
  /// The questions answered so far, where the others still wait.
  Map<String, String> answers = const {};

  /// What is chosen and typed in a question's card.
  final drafts = <String, HermesClarifyDraft>{};

  /// What is typed to a tool call, as new arguments or in place of its result.
  final replies = <(String card, LibreChatToolDecision kind), String>{};

  /// Which of these a tool call's card has open.
  final composing = <String, LibreChatToolDecision>{};
}
