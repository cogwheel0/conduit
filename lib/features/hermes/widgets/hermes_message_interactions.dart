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
        chatMessagesProvider,
        pendingHermesApprovalOf,
        pendingHermesDecisionOf,
        resolveHermesApproval;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';

import '../../../shared/utils/ui_utils.dart';
import '../../../l10n/app_localizations.dart';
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

  @override
  Widget build(BuildContext context) {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    final messages = ref.watch(chatMessagesProvider);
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
          owner == null ||
          !service.sessionIdsReferToSameBinding(
            owner.metadata['hermesSessionId']?.toString() ?? '',
            approval.storedSessionId!,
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
        resolveHermesApproval(
          ref,
          approval,
          choice: choice,
          isCurrent: () => mounted,
        ),
      );
    }

    return HermesApprovalCard(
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
  }

  Widget? _buildDecisionCard(ChatMessage message) {
    final pending = pendingHermesDecisionOf(message);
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
        onSubmit: (answers) async {
          final outcome = await answerHermesDecision(
            ref,
            pending,
            ownerConversationId: owner,
            answers: answers,
            isCurrent: () => mounted,
          );
          if (outcome == HermesDecisionAnswerOutcome.settled && mounted) {
            UiUtils.showMessage(
              context,
              AppLocalizations.of(context)!.hermesClarifyAlreadySettled,
            );
          }
          return outcome == HermesDecisionAnswerOutcome.answered;
        },
      );
    }
    return HermesDecisionCard(
      key: key,
      kind: pending.kind,
      prompt: pending.prompt,
      mcpServer: pending.mcpServer,
      mcpAction: pending.mcpAction,
      choices: pending.choices,
      multiSelect: pending.multiSelect,
      onSubmit: (value) async {
        final outcome = await answerHermesDecision(
          ref,
          pending,
          ownerConversationId: owner,
          value: value,
          isCurrent: () => mounted,
        );
        if (outcome == HermesDecisionAnswerOutcome.settled && mounted) {
          UiUtils.showMessage(
            context,
            AppLocalizations.of(context)!.hermesClarifyAlreadySettled,
          );
        }
        return outcome == HermesDecisionAnswerOutcome.answered;
      },
    );
  }

  @override
  void dispose() {
    _expiryTimer?.cancel();
    super.dispose();
  }
}
