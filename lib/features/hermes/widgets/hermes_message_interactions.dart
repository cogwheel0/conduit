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
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart'
    show hermesConnectionIdentityInUseProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show refusingAlways;

import '../../../shared/utils/ui_utils.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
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

  /// Why the last answer to the prompt [id] was held back: its own key
  /// (`promptKey`), so that no other prompt says it.
  ({String id, String why})? _held;
  int _sent = 0;

  /// Sends an answer to the prompt [id]; [held] when Tailscale kept it here,
  /// which the card then says.
  Future<T> _send<T>(
    String id,
    Future<T> Function() answer, {
    required T held,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    if (_held != null) setState(() => _held = null);
    final sent = ++_sent;
    try {
      return await refusingAlways(answer);
    } catch (error) {
      final why = tailscaleHeldAnswerText(l10n, error);
      if (why == null) rethrow;
      // Told late, it must not take the place of a newer answer's.
      if (mounted && sent == _sent) setState(() => _held = (id: id, why: why));
      return held;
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
        Semantics(
          liveRegion: true,
          child: Text(
            why,
            style: AppTypography.bodySmallStyle.copyWith(
              color: context.conduitTheme.error,
            ),
          ),
        ),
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

    void answer(String choice) {
      if (!mounted) return;
      // The gateway and chat that displayed a restored prompt still own it.
      if (approval.restoredDesktopDecision &&
          (!identical(ref.read(hermesApiServiceProvider), service) ||
              ref.read(activeConversationProvider)?.id != owner?.id)) {
        return;
      }
      unawaited(
        _send(
          approval.promptKey,
          () => resolveHermesApproval(
            ref,
            approval,
            choice: choice,
            isCurrent: () => mounted,
          ),
          held: false,
        ),
      );
    }

    final card = HermesApprovalCard(
      state: approval.resolving
          ? HermesApprovalState.resolving
          : HermesApprovalState.pending,
      summary: approval.summary,
      kind: approval.kind,
      access: approval.access,
      cost: approval.cost,
      choices: approval.choices,
      onChoice: answer,
      onDecision: (approved) => answer(approved ? 'once' : 'deny'),
    );
    return _withHeld(approval.promptKey, card);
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
    if (pending.isForm) {
      return HermesClarifyFormCard(
        key: key,
        questions: pending.questions,
        held: _whyHeld(pending.promptKey),
        onSubmit: (answers) async {
          final outcome = await _send(
            pending.promptKey,
            () => answerHermesDecision(
              ref,
              pending,
              ownerConversationId: owner,
              answers: answers,
              isCurrent: () => mounted,
            ),
            held: HermesDecisionAnswerOutcome.failed,
          );
          if (outcome == HermesDecisionAnswerOutcome.settled && mounted) {
            UiUtils.showMessage(
              context,
              AppLocalizations.of(context)!.hermesClarifyAlreadySettled,
              isError: true,
            );
          }
          return outcome == HermesDecisionAnswerOutcome.answered;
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
      onSubmit: (value) async {
        final outcome = await _send(
          pending.promptKey,
          () => answerHermesDecision(
            ref,
            pending,
            ownerConversationId: owner,
            value: value,
            isCurrent: () => mounted,
          ),
          held: HermesDecisionAnswerOutcome.failed,
        );
        if (outcome == HermesDecisionAnswerOutcome.settled && mounted) {
          UiUtils.showMessage(
            context,
            AppLocalizations.of(context)!.hermesClarifyAlreadySettled,
            isError: true,
          );
        }
        return outcome == HermesDecisionAnswerOutcome.answered;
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
