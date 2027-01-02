import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show HermesDecisionAnswerOutcome, kLibreChatPendingActionKey;
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart'
    show HermesDecisionKind;
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart'
    show HermesClarifyDraft;
import 'package:conduit_core/features/librechat/models/librechat_tools.dart';
import 'package:conduit_core/features/librechat/models/librechat_transport.dart';
import 'package:conduit_core/features/librechat/providers/librechat_pauses_aside.dart';
import 'package:conduit_core/features/librechat/services/librechat_pause_controller.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show refusingAlways;
import 'package:conduit_core/models/chat_message.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/composer_prompt_column.dart';
import '../../../shared/widgets/composer_prompt_surface.dart';
import '../../../shared/widgets/room_above_message_box.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../chat/services/tailscale_held_answer.dart';
import '../../hermes/widgets/hermes_decision_card.dart';

/// The newest LibreChat reply whose run paused for the user: tools awaiting
/// approval, or questions the agent asked.
ChatMessage? findPendingLibreChatComposerPrompt(List<ChatMessage> messages) {
  for (final message in messages.reversed) {
    final metadata = message.metadata;
    if (metadata == null || metadata['archivedVariant'] == true) continue;
    if (metadata['transport'] != kLibreChatTransport) continue;
    if (metadata[kLibreChatPendingActionKey] is Map) return message;
  }
  return null;
}

/// Sends the answer to a paused run: [decisions] for tool calls, or
/// [answers] for questions.
typedef LibreChatPendingActionResolver = Future<void> Function({
  Map<String, LibreChatToolDecisionInput>? decisions,
  Map<String, String>? answers,
});

/// Answers a paused LibreChat run above the composer: one card per tool
/// call, offering the decisions the server allows for it, or per question
/// to answer. The run's answer
/// goes out through [onResolve] once every call or question has one; the
/// reply then carries on on the stream it was following.
///
/// The chat shows it only while the run is live in this app, including one
/// followed again after a restart, which restores the pause.
final class LibreChatComposerPromptOverlay extends ConsumerStatefulWidget {
  const LibreChatComposerPromptOverlay({
    super.key,
    required this.action,
    required this.onResolve,
  });

  final LibreChatPendingAction action;
  final LibreChatPendingActionResolver onResolve;

  @override
  ConsumerState<LibreChatComposerPromptOverlay> createState() =>
      _LibreChatComposerPromptOverlayState();
}

final class _LibreChatComposerPromptOverlayState
    extends ConsumerState<LibreChatComposerPromptOverlay> {
  late final LibreChatPausesAside _pauses = ref.read(
    libreChatPausesAsideProvider,
  );
  late final LibreChatPauseAside _aside = _pauses.of(widget.action.actionId);

  late final LibreChatPauseController _pause = LibreChatPauseController(
    widget.action,
    answered: _aside.answers,
    resolve: ({decisions, answers}) async {
      final l10n = AppLocalizations.of(context)!;
      _held = null;
      try {
        await refusingAlways(
          () => widget.onResolve(decisions: decisions, answers: answers),
        );
      } catch (error) {
        _held = tailscaleHeldAnswerText(l10n, error);
        rethrow;
      }
    },
  );

  /// Why the last answer was held back, when Tailscale did.
  String? _held;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final failed = _pause.failed ? _held ?? l10n.libreChatAnswerFailed : null;
    return switch (_pause.current) {
      final LibreChatToolCard card => _approvalCard(card, l10n, failed),
      // A long question scrolls within half the screen, or what the keyboard
      // leaves, rather than growing past its top.
      final LibreChatQuestionCard card => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: math.min(
            MediaQuery.sizeOf(context).height * 0.5,
            roomAboveMessageBox(context),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(child: _questionCard(card, l10n)),
            ),
            if (failed != null) ...[
              const SizedBox(height: Spacing.xs),
              ComposerPromptError(failed),
            ],
          ],
        ),
      ),
      null => const SizedBox.shrink(),
    };
  }

  /// Takes an answer through the controller, showing it going out and what
  /// came of it.
  Future<LibreChatPauseStep> _take(
    Future<LibreChatPauseStep> step, {
    bool again = false,
  }) async {
    setState(() {});
    final result = await step;
    switch (result) {
      case LibreChatPauseStep.next:
        _aside.answers = _pause.answered;
      case LibreChatPauseStep.sent || LibreChatPauseStep.settled:
        _pauses.forget(widget.action.actionId);
      default:
    }
    if (!mounted) return result;
    setState(() {});
    if (result == LibreChatPauseStep.settled && !again) {
      UiUtils.showMessage(
        context,
        AppLocalizations.of(context)!.hermesClarifyAlreadySettled,
        isError: true,
      );
    }
    return result;
  }

  void _sendAgain() => _take(_pause.sendAgain(), again: true);

  Widget _approvalCard(
    LibreChatToolCard card,
    AppLocalizations l10n,
    String? failed,
  ) {
    final request = card.request;
    final description = request.description?.trim();
    return _LibreChatApprovalCard(
      key: ValueKey('${widget.action.actionId}\u0000${card.id}'),
      card: card,
      question: l10n.libreChatApprovalRun(
        request.name.isEmpty ? l10n.tools : request.name,
      ),
      description: description == null || description.isEmpty
          ? null
          : description,
      sending: _pause.sending,
      unsure: _pause.unsure,
      failed: failed,
      aside: _aside,
      onSendAgain: _sendAgain,
      onDecision: (decision) {
        if (_pause.sending) return;
        _take(_pause.decide(card.id, decision));
      },
    );
  }

  Widget _questionCard(LibreChatQuestionCard card, AppLocalizations l10n) {
    final text = card.question;
    final batch = card.count > 1;
    final progress = l10n.libreChatQuestionProgress(card.index + 1, card.count);
    return HermesDecisionCard(
      key: ValueKey('${widget.action.actionId}\u0000${card.id}'),
      kind: HermesDecisionKind.clarification,
      title: batch || text.isEmpty ? progress : text,
      prompt: [
        if (batch && text.isNotEmpty) text,
        ?card.description,
      ].join('\n\n'),
      choices: [for (final choice in card.choices) choice.label],
      multiSelect: card.multiSelect,
      answer: _aside.drafts[card.id] ?? const HermesClarifyDraft(),
      onAnswer: (answer) => _aside.drafts[card.id] = answer,
      onSubmit: (value) async {
        if (_pause.sending) return HermesDecisionAnswerOutcome.failed;
        return _outcome(
          await _take(_pause.answer(card.id, card.answerFor(value))),
        );
      },
      onSendAgain: () async =>
          _outcome(await _take(_pause.sendAgain(), again: true)),
    );
  }
}

HermesDecisionAnswerOutcome _outcome(LibreChatPauseStep step) => switch (step) {
  LibreChatPauseStep.next ||
  LibreChatPauseStep.sent => HermesDecisionAnswerOutcome.answered,
  LibreChatPauseStep.unsure => HermesDecisionAnswerOutcome.unsure,
  LibreChatPauseStep.settled => HermesDecisionAnswerOutcome.settled,
  _ => HermesDecisionAnswerOutcome.failed,
};

/// One paused tool call: the decisions LibreChat allows for it, in the
/// server's order. Approve and Deny answer at once; Edit asks for the
/// arguments to run with, and Respond for what the tool returns instead.
final class _LibreChatApprovalCard extends StatefulWidget {
  const _LibreChatApprovalCard({
    super.key,
    required this.card,
    required this.question,
    required this.description,
    required this.sending,
    required this.unsure,
    required this.failed,
    required this.aside,
    required this.onSendAgain,
    required this.onDecision,
  });

  final LibreChatToolCard card;
  final String question;
  final String? description;
  final bool sending;
  final bool unsure;

  /// Why the last answer did not go out.
  final String? failed;

  /// What was typed here before, and takes what is now.
  final LibreChatPauseAside aside;
  final VoidCallback onSendAgain;
  final void Function(LibreChatToolDecisionInput decision) onDecision;

  @override
  State<_LibreChatApprovalCard> createState() => _LibreChatApprovalCardState();
}

final class _LibreChatApprovalCardState extends State<_LibreChatApprovalCard> {
  /// Edit or respond while its field is open, else null.
  late LibreChatToolDecision? _composing =
      widget.aside.composing[widget.card.id];

  /// The decision last pressed.
  LibreChatToolDecision? _given;
  late final TextEditingController _edited = TextEditingController(
    text: _before(LibreChatToolDecision.edit) ?? widget.card.editableArguments,
  );
  late final TextEditingController _response = TextEditingController(
    text: _before(LibreChatToolDecision.respond),
  );
  bool _editInvalid = false;

  String? _before(LibreChatToolDecision kind) =>
      widget.aside.replies[(widget.card.id, kind)];

  void _typed(LibreChatToolDecision kind, String words) =>
      widget.aside.replies[(widget.card.id, kind)] = words;

  @override
  void dispose() {
    _edited.dispose();
    _response.dispose();
    super.dispose();
  }

  void _choose(LibreChatToolDecision decision) {
    switch (decision) {
      case LibreChatToolDecision.approve:
      case LibreChatToolDecision.reject:
        _given = decision;
        widget.onDecision(LibreChatToolDecisionInput(decision));
      case LibreChatToolDecision.edit:
      case LibreChatToolDecision.respond:
        setState(() {
          _composing = widget.aside.composing[widget.card.id] = decision;
          _editInvalid = false;
        });
    }
  }

  void _sendEdit() {
    final edited = LibreChatPauseController.editedArguments(_edited.text);
    if (edited == null) {
      setState(() => _editInvalid = true);
      return;
    }
    _given = LibreChatToolDecision.edit;
    widget.onDecision(
      LibreChatToolDecisionInput(
        LibreChatToolDecision.edit,
        editedArguments: edited,
      ),
    );
  }

  void _sendResponse() {
    final text = _response.text.trim();
    if (text.isEmpty) return;
    _given = LibreChatToolDecision.respond;
    widget.onDecision(
      LibreChatToolDecisionInput(
        LibreChatToolDecision.respond,
        responseText: text,
      ),
    );
  }

  String _label(AppLocalizations l10n, LibreChatToolDecision decision) =>
      switch (decision) {
        LibreChatToolDecision.approve => l10n.hermesApprovalApproveAction,
        LibreChatToolDecision.reject => l10n.hermesApprovalDenyAction,
        LibreChatToolDecision.edit => l10n.edit,
        LibreChatToolDecision.respond => l10n.libreChatApprovalRespond,
      };

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final sending = widget.sending;
    final composing = _composing;
    final arguments = composing == LibreChatToolDecision.edit
        ? null
        : widget.card.argumentsText;
    final allowed = widget.card.allowed.toSet();
    final given = _given;
    if (given != null && (sending || widget.unsure)) {
      return ComposerPromptAnswered(
        title: l10n.hermesApprovalRequired,
        answer: [
          widget.question,
          if (given == LibreChatToolDecision.respond)
            _response.text.trim()
          else
            _label(l10n, given),
        ].join('\n'),
        unsure: widget.unsure,
        failed: widget.failed,
        onSendAgain: widget.onSendAgain,
      );
    }
    return ComposerPromptSurface(
      child: ComposerPromptColumn(
        header: [
          ComposerPromptHeading(l10n.hermesApprovalRequired),
          const SizedBox(height: Spacing.xs),
        ],
        body: [
          ComposerPromptQuestion(
            child: Text(
              [widget.question, ?widget.description, ?arguments].join('\n\n'),
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          ),
          if (composing == LibreChatToolDecision.edit) ...[
            const SizedBox(height: Spacing.md),
            ConduitInput(
              label: l10n.libreChatApprovalArguments,
              controller: _edited,
              enabled: !sending,
              minLines: 3,
              maxLines: 12,
              keyboardType: TextInputType.multiline,
              style: AppTypography.codeStyle,
              errorText: _editInvalid ? l10n.workspaceModelInvalidJson : null,
              onChanged: (words) {
                _typed(LibreChatToolDecision.edit, words);
                if (_editInvalid) setState(() => _editInvalid = false);
              },
            ),
          ] else if (composing == LibreChatToolDecision.respond) ...[
            const SizedBox(height: Spacing.md),
            ConduitInput(
              label: l10n.hermesResponse,
              controller: _response,
              enabled: !sending,
              minLines: 2,
              maxLines: 8,
              keyboardType: TextInputType.multiline,
              onChanged: (words) => setState(
                () => _typed(LibreChatToolDecision.respond, words),
              ),
            ),
          ],
        ],
        footer: [
          SizedBox(height: composing == null ? Spacing.md : Spacing.sm),
          if (composing == LibreChatToolDecision.edit)
            _composeActions(l10n, send: l10n.send, onSend: _sendEdit)
          else if (composing == LibreChatToolDecision.respond)
            _composeActions(
              l10n,
              send: l10n.hermesSendResponse,
              onSend: _response.text.trim().isEmpty ? null : _sendResponse,
            )
          else
            Wrap(
              spacing: Spacing.sm,
              runSpacing: Spacing.sm,
              children: [
                for (final decision in allowed)
                  ConduitButton(
                    text: _label(l10n, decision),
                    isCompact: true,
                    isSecondary: decision != LibreChatToolDecision.approve,
                    isLoading: sending,
                    onPressed: sending ? null : () => _choose(decision),
                  ),
              ],
            ),
          if (widget.failed case final failed?) ...[
            const SizedBox(height: Spacing.sm),
            ComposerPromptError(failed),
          ],
        ],
      ),
    );
  }

  Widget _composeActions(
    AppLocalizations l10n, {
    required String send,
    required VoidCallback? onSend,
  }) => Wrap(
    spacing: Spacing.sm,
    runSpacing: Spacing.sm,
    children: [
      ConduitButton(
        text: send,
        isCompact: true,
        isLoading: widget.sending,
        onPressed: widget.sending ? null : onSend,
      ),
      ConduitButton(
        text: l10n.cancel,
        isCompact: true,
        isSecondary: true,
        onPressed: widget.sending
            ? null
            : () => setState(() {
                _composing = null;
                widget.aside.composing.remove(widget.card.id);
                _editInvalid = false;
              }),
      ),
    ],
  );
}
