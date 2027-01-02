import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/src/label_over.dart';

import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/composer_prompt_column.dart';
import '../../../shared/widgets/composer_prompt_surface.dart';
import '../../../shared/widgets/conduit_components.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show HermesDecisionAnswerOutcome;
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart'
    show HermesClarifyDraft;
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';

final class HermesDecisionCard extends StatefulWidget {
  const HermesDecisionCard({
    super.key,
    required this.kind,
    required this.onSubmit,
    this.prompt,
    this.mcpServer,
    this.mcpAction,
    this.choices = const <String>[],
    this.multiSelect = false,
    this.title,
    this.onSendAgain,
    this.answer = const HermesClarifyDraft(),
    this.onAnswer,
    this.held,
  });

  final HermesDecisionKind kind;

  /// Shown instead of the kind's own title, for agents other than Hermes.
  final String? title;
  final String? prompt;
  final String? mcpServer;
  final String? mcpAction;
  final List<String> choices;
  final bool multiSelect;
  final Future<HermesDecisionAnswerOutcome> Function(String value) onSubmit;

  /// Sends the last answer again where nothing says whether it arrived; null for
  /// [onSubmit] with it.
  final Future<HermesDecisionAnswerOutcome> Function()? onSendAgain;

  /// What was chosen and typed before, and what is now: never a password or a
  /// secret.
  final HermesClarifyDraft answer;
  final ValueChanged<HermesClarifyDraft>? onAnswer;

  /// Why the last answer did not go out.
  final String? held;

  @override
  State<HermesDecisionCard> createState() => _HermesDecisionCardState();
}

final class _HermesDecisionCardState extends State<HermesDecisionCard> {
  late final _controller = TextEditingController(
    text: _sensitive ? '' : widget.answer.text,
  );
  bool _submitting = false;
  bool _resolved = false;

  /// The answer of which nothing is known, until Hermes takes one or settles the
  /// question.
  String? _unsure;

  /// The answer on its way as it was chosen or typed.
  String? _shown;
  late final Set<String> _selectedChoices = {...widget.answer.choices};
  late HermesClarifyDraft _told = widget.answer;

  @override
  void initState() {
    super.initState();
    if (!_sensitive) _controller.addListener(_tell);
  }

  void _tell() {
    final answer = HermesClarifyDraft(
      choices: _selectedChoices.toList(),
      text: _controller.text,
    );
    if (answer.text == _told.text && listEquals(answer.choices, _told.choices)) {
      return;
    }
    _told = answer;
    widget.onAnswer?.call(answer);
  }

  /// Only an action the card names may be approved: Hermes runs what it
  /// asked, which may remove the server.
  bool get _canApprove => kHermesNamedMcpActions.contains(widget.mcpAction);

  bool get _sensitive =>
      widget.kind == HermesDecisionKind.sudo ||
      widget.kind == HermesDecisionKind.secret;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Sends [value], which the folded card shows as [shown].
  Future<void> _submit(String value, {String? shown}) async {
    if (value.trim().isEmpty || _submitting) return;
    _shown = shown ?? value;
    await _send(value);
  }

  /// Sends the choices picked, else what was typed.
  Future<void> _submitPicked() => _selectedChoices.isEmpty
      ? _submit(_controller.text)
      : _submit(
          widget.multiSelect
              ? jsonEncode(_selectedChoices.toList())
              : _selectedChoices.single,
          shown: _selectedChoices.join(', '),
        );

  /// Hermes goes on without a password or secret: an empty value. What was
  /// typed goes at once, whatever becomes of the answer.
  Future<void> _skip() async {
    if (_submitting) return;
    _controller.clear();
    await _send('');
  }

  Future<void> _send(String value, {bool again = false}) async {
    setState(() => _submitting = true);
    final repeat = widget.onSendAgain;
    final outcome = await (again && repeat != null
        ? repeat()
        : widget.onSubmit(value));
    if (!mounted) return;
    final resolved = outcome == HermesDecisionAnswerOutcome.answered;
    if (resolved) {
      _controller
        ..removeListener(_tell)
        ..clear();
    }
    setState(() {
      _submitting = false;
      _resolved = resolved;
      _unsure = switch (outcome) {
        HermesDecisionAnswerOutcome.unsure => value,
        // That sending it again failed says nothing of the first.
        HermesDecisionAnswerOutcome.failed => _unsure,
        _ => null,
      };
    });
  }

  /// What stands for the answer while the card is folded.
  String? _answer(AppLocalizations l10n) => switch (widget.kind) {
    HermesDecisionKind.sudo || HermesDecisionKind.secret => null,
    HermesDecisionKind.mcpSetup =>
      _shown == 'approve' ? l10n.hermesSetUp : l10n.hermesNotNow,
    _ => _shown,
  };

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final title =
        widget.title ??
        switch (widget.kind) {
          HermesDecisionKind.clarification => l10n.hermesClarificationTitle,
          HermesDecisionKind.sudo => l10n.hermesSudoTitle,
          HermesDecisionKind.secret => l10n.hermesSecretTitle,
          HermesDecisionKind.mcpSetup => l10n.hermesMcpSetupTitle,
        };
    final unsure = _unsure;
    if (_submitting || unsure != null) {
      return ComposerPromptAnswered(
        title: title,
        answer: _answer(l10n),
        unsure: unsure != null && !_submitting,
        failed: _submitting ? null : widget.held,
        onSendAgain: unsure == null ? null : () => _send(unsure, again: true),
      );
    }
    // Another agent's title is its question, as long as that is.
    final heading = [
      ComposerPromptHeading(title),
      const SizedBox(height: Spacing.xs),
    ];
    final asks = !_resolved && widget.kind != HermesDecisionKind.mcpSetup;
    return ComposerPromptSurface(
      child: ComposerPromptColumn(
        header: [if (widget.title == null) ...heading],
        body: [
          if (widget.title != null) ...heading,
          if (widget.prompt?.trim().isNotEmpty == true) ...[
            ComposerPromptQuestion(
              child: Text(
                widget.prompt!,
                style: AppTypography.bodySmallStyle.copyWith(
                  color: theme.textSecondary,
                ),
              ),
            ),
            const SizedBox(height: Spacing.sm),
          ] else
            const SizedBox(height: Spacing.sm - Spacing.xs),
          if (_resolved)
            Text(
              l10n.hermesResponseSent,
              style: TextStyle(color: theme.success),
            )
          else if (!asks)
            Text(
              [
                if (_canApprove) widget.mcpAction!,
                widget.mcpServer ?? 'MCP server',
              ].join(' '),
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            )
          else ...[
            if (widget.choices.isNotEmpty) ...[
              Wrap(
                spacing: Spacing.xs,
                runSpacing: Spacing.xs,
                children: [
                  for (final choice in widget.choices)
                    AdaptiveChip.filter(
                      label: Text(choice),
                      selected: _selectedChoices.contains(choice),
                      onSelected: _submitting
                          ? null
                          : (selected) {
                              if (!widget.multiSelect && selected) {
                                _selectedChoices.clear();
                              }
                              setState(() {
                                selected
                                    ? _selectedChoices.add(choice)
                                    : _selectedChoices.remove(choice);
                              });
                              _tell();
                            },
                    ),
                ],
              ),
              const SizedBox(height: Spacing.sm),
            ],
            LabelOver(
              label: _sensitive
                  ? l10n.hermesSensitiveResponse
                  : l10n.hermesResponse,
              builder: (label) => TextField(
                magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                controller: _controller,
                obscureText: _sensitive,
                enableSuggestions: !_sensitive,
                autocorrect: !_sensitive,
                enableIMEPersonalizedLearning: !_sensitive,
                decoration: InputDecoration(
                  labelText: label,
                ),
                onSubmitted: (_) => _submit(_controller.text),
              ),
            ),
          ],
        ],
        footer: [
          if (!_resolved) ...[
            const SizedBox(height: Spacing.sm),
            Wrap(
              spacing: Spacing.sm,
              runSpacing: Spacing.sm,
              children: [
                if (!asks) ...[
                  ConduitButton(
                    text: l10n.hermesNotNow,
                    isCompact: true,
                    onPressed: _submitting ? null : () => _submit('decline'),
                  ),
                  if (_canApprove)
                    ConduitButton(
                      text: l10n.hermesSetUp,
                      isCompact: true,
                      isLoading: _submitting,
                      onPressed: _submitting ? null : () => _submit('approve'),
                    ),
                ] else ...[
                  if (_sensitive)
                    ConduitButton(
                      text: l10n.hermesClarifySkip,
                      isCompact: true,
                      isSecondary: true,
                      onPressed: _submitting ? null : _skip,
                    ),
                  ConduitButton(
                    text: l10n.hermesSendResponse,
                    isCompact: true,
                    isLoading: _submitting,
                    onPressed: _submitting ? null : _submitPicked,
                  ),
                ],
              ],
            ),
          ],
          if (widget.held case final held? when !_resolved) ...[
            const SizedBox(height: Spacing.sm),
            ComposerPromptError(held),
          ],
        ],
      ),
    );
  }
}
