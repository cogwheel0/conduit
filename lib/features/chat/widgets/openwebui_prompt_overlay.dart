import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/features/chat/composer/openwebui_prompt_answers.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/composer_prompt_surface.dart';
import '../../../shared/widgets/conduit_components.dart';
import 'openwebui_elicitation_card.dart';

class OpenWebUiPromptOverlay extends StatefulWidget {
  const OpenWebUiPromptOverlay({
    super.key,
    required this.prompt,
    this.onAnswer,
    this.onDecision,
    this.onElicit,
    this.reconnecting = false,
  });

  final OpenWebUiComposerPrompt prompt;
  final FutureOr<void> Function(Map<String, dynamic> answers)? onAnswer;
  final FutureOr<void> Function(bool approved)? onDecision;

  /// An MCP server's form answered, in Open WebUI's shape.
  final FutureOr<void> Function(Map<String, dynamic> response)? onElicit;

  /// The form waits for its connection to come back ([OpenWebUiElicitationCard]).
  final bool reconnecting;

  @override
  State<OpenWebUiPromptOverlay> createState() => _OpenWebUiPromptOverlayState();
}

class _OpenWebUiPromptOverlayState extends State<OpenWebUiPromptOverlay> {
  // The answers, the question on screen and the busy/failed state are
  // conduit_core's (openwebui_prompt_answers.dart).
  late OpenWebUiPromptAnswers _answers = OpenWebUiPromptAnswers(widget.prompt);
  final Map<String, TextEditingController> _otherControllers = {};

  @override
  void initState() {
    super.initState();
    _syncOtherControllers();
  }

  @override
  void didUpdateWidget(covariant OpenWebUiPromptOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.prompt.identity == widget.prompt.identity) return;
    for (final controller in _otherControllers.values) {
      controller.dispose();
    }
    _otherControllers.clear();
    _answers = OpenWebUiPromptAnswers(widget.prompt);
    _syncOtherControllers();
  }

  @override
  void dispose() {
    for (final controller in _otherControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _syncOtherControllers() {
    for (final question in widget.prompt.questions) {
      _otherControllers[question.id] = TextEditingController();
    }
  }

  bool get _busy => _answers.busy;
  bool get _failed => _answers.failed;
  int get _questionIndex => _answers.questionIndex;

  /// The decision last pressed; null for answers.
  bool? _decided;

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _run(
    FutureOr<void> Function() action, {
    bool? decided,
  }) async {
    _decided = decided;
    if (await _answers.run(action, onChanged: _changed) && mounted) {
      UiUtils.showMessage(
        context,
        AppLocalizations.of(context)!.hermesClarifyAlreadySettled,
        isError: true,
      );
    }
  }

  Widget _buildAnswered(AppLocalizations l10n) {
    final prompt = widget.prompt;
    final approval = prompt.kind == OpenWebUiComposerPromptKind.toolApproval;
    final title = prompt.questions.isNotEmpty
        ? prompt.questions.first.header
        : prompt.title.isNotEmpty
        ? prompt.title
        : approval
        ? l10n.hermesApprovalRequired
        : l10n.confirm;
    return ComposerPromptAnswered(
      title: title,
      answer: switch (_decided) {
        true => approval ? l10n.hermesApprovalApproveAction : l10n.confirm,
        false => approval ? l10n.hermesApprovalDenyAction : l10n.cancel,
        null => [
          for (final answer in _answers.submission().values)
            if (answer is Map) '${answer['label'] ?? answer['text']}',
        ].join('\n'),
      },
      unsure: _answers.unsure,
      failed: _failed ? l10n.libreChatAnswerFailed : null,
      onSendAgain: () => _answers.sendAgain(onChanged: _changed),
    );
  }

  void _selectOption(
    OpenWebUiPromptQuestion question,
    OpenWebUiPromptOption option,
    int index,
  ) {
    setState(() => _answers.selectOption(question, option, index));
  }

  void _selectOther(OpenWebUiPromptQuestion question) {
    setState(
      () => _answers.selectOther(
        question,
        _otherControllers[question.id]?.text ?? '',
      ),
    );
  }

  void _updateOther(OpenWebUiPromptQuestion question, String value) {
    setState(() => _answers.updateOther(question, value));
  }

  @override
  Widget build(BuildContext context) {
    if (widget.prompt.kind == OpenWebUiComposerPromptKind.elicitation &&
        widget.prompt.elicitation != null) {
      return OpenWebUiElicitationCard(
        prompt: widget.prompt,
        reconnecting: widget.reconnecting,
        onRespond: (response) => widget.onElicit?.call(response),
      );
    }
    if (_busy || _answers.unsure) {
      return _buildAnswered(AppLocalizations.of(context)!);
    }
    return ComposerPromptSurface(
      surfaceKey: const ValueKey('openwebui-prompt-overlay'),
      child: switch (widget.prompt.kind) {
        OpenWebUiComposerPromptKind.askUser => _buildQuestions(context),
        OpenWebUiComposerPromptKind.toolApproval => _buildDecision(
          context,
          approval: true,
        ),
        OpenWebUiComposerPromptKind.confirmation => _buildDecision(
          context,
          approval: false,
        ),
        // Drawn by OpenWebUiElicitationCard, above.
        OpenWebUiComposerPromptKind.elicitation => const SizedBox.shrink(),
      },
    );
  }

  Widget _buildQuestions(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final question = widget.prompt.questions[_questionIndex];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: ComposerPromptHeading(question.header),
            ),
            if (_answers.progressLabel case final progress?)
              Text(
                progress,
                style: AppTypography.bodySmallStyle.copyWith(
                  color: theme.textSecondary,
                ),
              ),
          ],
        ),
        const SizedBox(height: Spacing.xs),
        ComposerPromptQuestion(
          child: Text(
            question.question,
            style: AppTypography.bodySmallStyle.copyWith(
              color: theme.textSecondary,
            ),
          ),
        ),
        const SizedBox(height: Spacing.sm),
        ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: math.min(320, MediaQuery.sizeOf(context).height * 0.36),
          ),
          child: SingleChildScrollView(
            child: Column(
              children: [
                for (var index = 0; index < question.options.length; index++)
                  _buildOption(
                    context,
                    question,
                    question.options[index],
                    index,
                    _answers.isOptionSelected(question.id, index),
                  ),
                if (question.allowOther) ...[
                  const SizedBox(height: Spacing.xs),
                  TextField(
                    magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                    key: ValueKey('openwebui-other-${question.id}'),
                    controller: _otherControllers[question.id],
                    enabled: !_busy,
                    maxLength: 500,
                    minLines: 1,
                    maxLines: 3,
                    decoration: InputDecoration(
                      labelText: l10n.openWebUiPromptOther,
                      hintText: l10n.openWebUiPromptAnswerHint,
                      counterText: '',
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                    onTap: () => _selectOther(question),
                    onChanged: (value) => _updateOther(question, value),
                  ),
                ],
              ],
            ),
          ),
        ),
        if (_failed) ...[
          const SizedBox(height: Spacing.sm),
          Semantics(
            liveRegion: true,
            child: Text(
              l10n.errorMessage,
              key: const ValueKey('openwebui-prompt-error'),
              style: AppTypography.bodySmallStyle.copyWith(color: theme.error),
            ),
          ),
        ],
        const SizedBox(height: Spacing.sm),
        Wrap(
          spacing: Spacing.sm,
          runSpacing: Spacing.xs,
          alignment: WrapAlignment.end,
          children: [
            ConduitButton(
              text: l10n.cancel,
              isCompact: true,
              isSecondary: true,
              onPressed: _busy || widget.onDecision == null
                  ? null
                  : () => _run(() => widget.onDecision!(false), decided: false),
            ),
            if (_answers.canGoPrevious)
              ConduitButton(
                text: l10n.previousLabel,
                isCompact: true,
                isSecondary: true,
                onPressed: _busy ? null : () => setState(_answers.previous),
              ),
            if (_answers.hasNext)
              ConduitButton(
                text: l10n.nextLabel,
                isCompact: true,
                isSecondary: true,
                onPressed: _busy || !_answers.canGoNext
                    ? null
                    : () => setState(_answers.next),
              ),
            ConduitButton(
              text: l10n.openWebUiPromptSubmit,
              isCompact: true,
              isLoading: _busy,
              onPressed: _busy || !_answers.complete || widget.onAnswer == null
                  ? null
                  : () => _run(() => widget.onAnswer!(_answers.submission())),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildOption(
    BuildContext context,
    OpenWebUiPromptQuestion question,
    OpenWebUiPromptOption option,
    int index,
    bool selected,
  ) {
    final theme = context.conduitTheme;
    return Semantics(
      button: true,
      enabled: !_busy,
      selected: selected,
      label: option.description.isEmpty
          ? option.label
          : '${option.label}. ${option.description}',
      onTap: _busy ? null : () => _selectOption(question, option, index),
      excludeSemantics: true,
      child: InkWell(
        key: ValueKey('openwebui-option-${question.id}-$index'),
        onTap: _busy ? null : () => _selectOption(question, option, index),
        borderRadius: BorderRadius.circular(AppBorderRadius.input),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                selected ? Icons.radio_button_checked : Icons.radio_button_off,
                size: IconSize.medium,
                color: selected ? theme.accentText : theme.textSecondary,
              ),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      option.label,
                      style: AppTypography.bodySmallStyle.copyWith(
                        color: theme.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    // A coding agent's choices can come without one.
                    if (option.description.isNotEmpty)
                      Text(
                        option.description,
                        style: AppTypography.bodySmallStyle.copyWith(
                          color: theme.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDecision(BuildContext context, {required bool approval}) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final title = widget.prompt.title.isEmpty
        ? approval
              ? l10n.hermesApprovalRequired
              : l10n.confirm
        : widget.prompt.title;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ComposerPromptHeading(title),
        if (widget.prompt.message.isNotEmpty) ...[
          const SizedBox(height: Spacing.xs),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: math.min(240, MediaQuery.sizeOf(context).height * 0.3),
            ),
            child: SingleChildScrollView(
              child: ComposerPromptQuestion(
                child: Text(
                  widget.prompt.message,
                  key: const ValueKey('openwebui-prompt-message'),
                  style: approval
                      ? AppTypography.codeStyle.copyWith(
                          color: theme.textSecondary,
                        )
                      : AppTypography.bodySmallStyle.copyWith(
                          color: theme.textSecondary,
                        ),
                ),
              ),
            ),
          ),
        ],
        if (_failed) ...[
          const SizedBox(height: Spacing.sm),
          Semantics(
            liveRegion: true,
            child: Text(
              l10n.errorMessage,
              key: const ValueKey('openwebui-prompt-error'),
              style: AppTypography.bodySmallStyle.copyWith(color: theme.error),
            ),
          ),
        ],
        const SizedBox(height: Spacing.md),
        Wrap(
          spacing: Spacing.sm,
          runSpacing: Spacing.xs,
          children: [
            ConduitButton(
              text: approval ? l10n.hermesApprovalDenyAction : l10n.cancel,
              isCompact: true,
              isSecondary: true,
              onPressed: _busy || widget.onDecision == null
                  ? null
                  : () => _run(() => widget.onDecision!(false), decided: false),
            ),
            ConduitButton(
              text: approval ? l10n.hermesApprovalApproveAction : l10n.confirm,
              isCompact: true,
              isLoading: _busy,
              onPressed: _busy || widget.onDecision == null
                  ? null
                  : () => _run(() => widget.onDecision!(true), decided: true),
            ),
          ],
        ),
      ],
    );
  }
}
