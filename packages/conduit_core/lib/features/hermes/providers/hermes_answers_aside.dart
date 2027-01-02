import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        HermesPendingDecision,
        chatMessagesProvider,
        hermesDecisionsAskTheSame,
        pendingHermesDecisionOf;
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart'
    show HermesDecisionKind;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesDecisionMeta;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider, openWebUiAuthSessionEpochProvider;

import 'hermes_sessions_on_screen.dart';

/// What is chosen and typed in the open questions of Hermes, and not sent.
final hermesAnswersAsideProvider = Provider<HermesAnswersAside>((ref) {
  // A card goes with the connection that asked, and with who uses the app.
  ref
    ..watch(hermesConnectionIdentityInUseProvider)
    ..watch(openWebUiAuthSessionEpochProvider);
  final aside = HermesAnswersAside();
  // By the container: a listener of the provider's own rests while nobody watches it.
  final shown = ref.container.listen(chatMessagesProvider, (_, messages) {
    if (aside.isEmpty) return;
    if (ref.read(activeConversationProvider)?.id case final chatId?) {
      aside.read(chatId, messages);
    }
  });
  ref.onDispose(shown.close);
  return aside;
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

  bool get isEmpty => _kept.isEmpty;

  /// Lets go of what the [messages] of chat [chatId] say is over: a question that is
  /// settled, or has made way for another. One they don't show yet still waits, as in
  /// a chat that is being opened.
  void read(String chatId, List<ChatMessage> messages) {
    _kept.removeWhere((kept) {
      if (kept.chatId != chatId) return false;
      for (final message in messages.reversed) {
        if (message.id != kept.decision.messageId) continue;
        if (message.metadata?[kHermesDecisionMeta] is! Map) return false;
        final asks = pendingHermesDecisionOf(message);
        return asks == null || !hermesDecisionsAskTheSame(kept.decision, asks);
      }
      return false;
    });
  }

  /// The answers so far to [decision] of chat [chatId], by question.
  Map<String, HermesClarifyDraft> of(
    String chatId,
    HermesPendingDecision decision,
  ) {
    _dropExpired();
    return _kept
            .where((kept) => _isOf(chatId, decision, kept))
            .firstOrNull
            ?.answers ??
        const {};
  }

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

  /// [decision] is answered, or settled.
  void forget(String chatId, HermesPendingDecision decision) {
    _dropExpired();
    _kept.removeWhere((kept) => _isOf(chatId, decision, kept));
  }

  void _dropExpired() {
    final now = clock.now().toUtc();
    _kept.removeWhere((kept) => !kept.decision.expiresAt.isAfter(now));
  }
}
