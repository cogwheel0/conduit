import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show HermesPendingDecision, hermesDecisionsAskTheSame;
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart'
    show HermesDecisionKind;
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;

import 'hermes_sessions_on_screen.dart';

/// What is chosen and typed in the open questions of Hermes, and not sent.
final hermesAnswersAsideProvider = Provider<HermesAnswersAside>((ref) {
  // A card goes with the connection that asked, and with who uses the app.
  ref
    ..watch(hermesConnectionIdentityInUseProvider)
    ..watch(openWebUiAuthSessionEpochProvider);
  return HermesAnswersAside();
});

typedef _Kept = ({
  String chatId,
  HermesPendingDecision decision,
  Map<String, HermesClarifyDraft> answers,
});

/// Kept in memory for as long as Hermes waits, for a card that leaves the screen with
/// its chat. Never a password's or a secret's.
final class HermesAnswersAside {
  final _kept = <_Kept>[];

  static bool _isKept(HermesPendingDecision decision) =>
      !decision.sensitive && decision.kind == HermesDecisionKind.clarification;

  static bool _isOf(
    String chatId,
    HermesPendingDecision decision,
    _Kept kept,
  ) =>
      kept.chatId == chatId &&
      hermesDecisionsAskTheSame(kept.decision, decision);

  /// The answers so far to [decision] of chat [chatId], by question.
  Map<String, HermesClarifyDraft> of(
    String chatId,
    HermesPendingDecision decision,
  ) =>
      _kept
          .where((kept) => _isOf(chatId, decision, kept))
          .firstOrNull
          ?.answers ??
      const {};

  void keep(
    String chatId,
    HermesPendingDecision decision,
    Map<String, HermesClarifyDraft> answers,
  ) {
    forget(chatId, decision);
    if (!_isKept(decision) || answers.isEmpty) return;
    _kept.add((
      chatId: chatId,
      decision: decision,
      answers: Map.unmodifiable(answers),
    ));
  }

  /// [decision] is answered, or settled; and so are those Hermes waits for no more.
  void forget(String chatId, HermesPendingDecision decision) {
    final now = clock.now().toUtc();
    _kept.removeWhere(
      (kept) =>
          _isOf(chatId, decision, kept) ||
          !kept.decision.expiresAt.isAfter(now),
    );
  }
}
