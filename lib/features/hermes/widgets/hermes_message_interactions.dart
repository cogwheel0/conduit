import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        HermesDecisionAnswerOutcome,
        answerHermesDecision,
        answerableHermesDecisionOf,
        chatMessagesProvider,
        hermesCardIsOpenChats,
        pendingHermesApprovalOf,
        resolveHermesApproval;
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart'
    show HermesClarifyDraft, kHermesSingleClarifyQuestionId;
import 'package:conduit_core/features/hermes/providers/hermes_answers_aside.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart'
    show hermesConnectionIdentityInUseProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show refusingAlways;

import '../../../shared/utils/ui_utils.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/composer_prompt_surface.dart';
import '../../chat/services/tailscale_held_answer.dart';
import 'hermes_approval_card.dart';
import 'hermes_clarify_form_card.dart';
import 'hermes_decision_card.dart';

export 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show findPendingHermesComposerPrompt;

/// Hermes-owned approval and interactive-decision presentation attached to
/// the active chat composer.
class HermesComposerPromptOverlay extends ConsumerStatefulWidget {
  const HermesComposerPromptOverlay({super.key, required this.message});

  final ChatMessage message;

  @override
  ConsumerState<HermesComposerPromptOverlay> createState() =>
      _HermesComposerPromptOverlayState();
}

class _HermesComposerPromptOverlayState
    extends ConsumerState<HermesComposerPromptOverlay> {
  Timer? _expiryTimer;

  /// Keeps the card, with what was typed in it, as the reason comes and goes.
  final _card = GlobalKey();

  /// Why the last answer to the prompt [id] did not go out: its own key
  /// (`promptKey`), so that no other prompt says it.
  ({String id, String why})? _held;
  int _sent = 0;

  /// The prompts with an answer of which nothing is known: sent again, one that
  /// was settled is that answer's.
  final _unsure = <String>{};

  /// A prompt that was settled before its answer came takes the card with it.
  void _sayLate(HermesDecisionAnswerOutcome outcome, {required bool again}) {
    if (outcome != HermesDecisionAnswerOutcome.settled || again || !mounted) {
      return;
    }
    UiUtils.showMessage(
      context,
      AppLocalizations.of(context)!.hermesClarifyAlreadySettled,
      isError: true,
    );
  }

  /// Sends an answer to the prompt [id]. The card says why it did not go out: for
  /// Tailscale, or, unless the card [says] so itself, as it failed.
  Future<HermesDecisionAnswerOutcome> _send(
    String id,
    Future<HermesDecisionAnswerOutcome> Function() answer, {
    bool says = true,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    if (_held != null) setState(() => _held = null);
    final sent = ++_sent;
    // Told late, it must not take the place of a newer answer's.
    void tell(String why) {
      if (mounted && sent == _sent) setState(() => _held = (id: id, why: why));
    }

    try {
      final outcome = await refusingAlways(answer);
      if (outcome == HermesDecisionAnswerOutcome.unsure) _unsure.add(id);
      if (outcome == HermesDecisionAnswerOutcome.failed && says) {
        tell(l10n.libreChatAnswerFailed);
      }
      return outcome;
    } catch (error) {
      final why = tailscaleHeldAnswerText(l10n, error);
      if (why == null) rethrow;
      tell(why);
      return HermesDecisionAnswerOutcome.failed;
    }
  }

  String? _whyHeld(String id) => switch (_held) {
    (id: final of, :final why) when of == id => why,
    _ => null,
  };

  /// [card], over why its answer was held back, if it was.
  Widget _withHeld(String id, Widget card) {
    final kept = KeyedSubtree(key: _card, child: card);
    final why = _whyHeld(id);
    if (why == null) return kept;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        kept,
        const SizedBox(height: Spacing.xs),
        ComposerPromptError(why),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    final messages = ref.watch(chatMessagesProvider);
    // A card goes with the connection that asked it.
    ref.watch(hermesConnectionIdentityInUseProvider);
    for (final message in messages.reversed) {
      final card = _buildPromptCard(message);
      if (card != null) return card;
    }
    if (messages.any((message) => message.id == widget.message.id)) {
      return const SizedBox.shrink();
    }
    return _buildPromptCard(widget.message) ?? const SizedBox.shrink();
  }

  Widget? _buildPromptCard(ChatMessage message) =>
      _buildApprovalCard(message) ?? _buildDecisionCard(message);

  Widget? _buildApprovalCard(ChatMessage message) {
    final approval = pendingHermesApprovalOf(
      ref,
      message,
      includeResolving: true,
    );
    if (approval == null) return null;
    final service = ref.read(hermesApiServiceProvider);
    final owner = ref.read(activeConversationProvider);
    if (approval.restoredDesktopDecision) {
      if (service is! HermesDesktopApiService ||
          !hermesCardIsOpenChats(
            ref,
            service,
            ownerConversationId: owner?.id,
            messageId: message.id,
            storedSessionId: approval.storedSessionId,
          )) {
        return null;
      }
    } else {
      final capabilities = ref.watch(hermesCapabilitiesProvider).asData?.value;
      if (capabilities != null && !capabilities.runApproval) return null;
    }

    Future<void> answer(String choice) async {
      if (!mounted) return;
      // The gateway and chat that displayed a restored prompt still own it.
      if (approval.restoredDesktopDecision &&
          (!identical(ref.read(hermesApiServiceProvider), service) ||
              ref.read(activeConversationProvider)?.id != owner?.id)) {
        return;
      }
      final outcome = await _send(
        approval.promptKey,
        () => resolveHermesApproval(
          ref,
          approval,
          choice: choice,
          isCurrent: () => mounted,
        ),
      );
      _sayLate(outcome, again: approval.unsure);
    }

    final card = HermesApprovalCard(
      // Another approval in its place begins at its top.
      key: ValueKey(approval.promptKey),
      state: approval.resolving
          ? HermesApprovalState.resolving
          : approval.unsure
          ? HermesApprovalState.unsure
          : HermesApprovalState.pending,
      given: approval.given,
      held: _whyHeld(approval.promptKey),
      onSendAgain: switch (approval.given) {
        final given? when approval.takesOnce => () => answer(given),
        _ => null,
      },
      summary: approval.summary,
      summaryHidden: approval.summaryHidden,
      summaryPartHidden: approval.summaryPartHidden,
      kind: approval.kind,
      access: approval.access,
      cost: approval.cost,
      choices: approval.choices,
      onChoice: answer,
      onDecision: (approved) => answer(approved ? 'once' : 'deny'),
    );
    return KeyedSubtree(key: _card, child: card);
  }

  Widget? _buildDecisionCard(ChatMessage message) {
    final pending = answerableHermesDecisionOf(ref, message);
    if (pending == null) return null;
    final owner = ref.read(activeConversationProvider)?.id;
    if (owner == null) return null;
    _expiryTimer = Timer(pending.expiresAt.difference(clock.now().toUtc()), () {
      if (mounted) setState(() {});
    });
    final key = ValueKey(
      '${pending.runtimeId}\u0000${pending.requestId}\u0000${pending.isForm ? 'clarify' : pending.kind.name}',
    );
    final aside = ref.read(hermesAnswersAsideProvider);
    final answers = aside.of(owner, pending);
    void over(HermesDecisionAnswerOutcome outcome) {
      if (outcome == HermesDecisionAnswerOutcome.answered ||
          outcome == HermesDecisionAnswerOutcome.settled) {
        aside.forget(owner, pending);
      }
    }

    if (pending.isForm) {
      return HermesClarifyFormCard(
        key: key,
        questions: pending.questions,
        held: _whyHeld(pending.promptKey),
        answers: answers,
        onAnswers: (answers) => aside.keep(owner, pending, answers),
        onSubmit: (answers) async {
          final again = _unsure.contains(pending.promptKey);
          final outcome = await _send(
            pending.promptKey,
            () => answerHermesDecision(
              ref,
              pending,
              ownerConversationId: owner,
              answers: answers,
              isCurrent: () => mounted,
            ),
            says: false,
          );
          over(outcome);
          _sayLate(outcome, again: again);
          return outcome;
        },
      );
    }
    final card = HermesDecisionCard(
      key: key,
      kind: pending.kind,
      prompt: pending.prompt,
      mcpServer: pending.mcpServer,
      mcpAction: pending.mcpAction,
      choices: pending.choices,
      multiSelect: pending.multiSelect,
      answer:
          answers[kHermesSingleClarifyQuestionId] ?? const HermesClarifyDraft(),
      onAnswer: pending.sensitive
          ? null
          : (answer) => aside.keep(owner, pending, {
              kHermesSingleClarifyQuestionId: answer,
            }),
      onSubmit: (value) async {
        final again = _unsure.contains(pending.promptKey);
        final outcome = await _send(
          pending.promptKey,
          () => answerHermesDecision(
            ref,
            pending,
            ownerConversationId: owner,
            value: value,
            isCurrent: () => mounted,
          ),
        );
        over(outcome);
        _sayLate(outcome, again: again);
        return outcome;
      },
    );
    return _withHeld(pending.promptKey, card);
  }

  @override
  void dispose() {
    _expiryTimer?.cancel();
    super.dispose();
  }
}
