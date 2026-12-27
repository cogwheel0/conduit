import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/composer_prompt_surface.dart';
import '../../../shared/widgets/conduit_components.dart';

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
  });

  final HermesDecisionKind kind;

  /// Shown instead of the kind's own title, for agents other than Hermes.
  final String? title;
  final String? prompt;
  final String? mcpServer;
  final String? mcpAction;
  final List<String> choices;
  final bool multiSelect;
  final Future<bool> Function(String value) onSubmit;

  @override
  State<HermesDecisionCard> createState() => _HermesDecisionCardState();
}

final class _HermesDecisionCardState extends State<HermesDecisionCard> {
  final _controller = TextEditingController();
  bool _submitting = false;
  bool _resolved = false;
  final Set<String> _selectedChoices = <String>{};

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

  Future<void> _submit([String? override]) async {
    final value = override ?? _controller.text;
    if (value.trim().isEmpty || _submitting) return;
    await _send(value);
  }

  /// Hermes goes on without a password or secret: an empty value. What was
  /// typed goes at once, whatever becomes of the answer.
  Future<void> _skip() async {
    if (_submitting) return;
    _controller.clear();
    await _send('');
  }

  Future<void> _send(String value) async {
    setState(() => _submitting = true);
    final resolved = await widget.onSubmit(value);
    if (!mounted) return;
    if (resolved) _controller.clear();
    setState(() {
      _submitting = false;
      _resolved = resolved;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final title = widget.title ?? switch (widget.kind) {
      HermesDecisionKind.clarification => l10n.hermesClarificationTitle,
      HermesDecisionKind.sudo => l10n.hermesSudoTitle,
      HermesDecisionKind.secret => l10n.hermesSecretTitle,
      HermesDecisionKind.mcpSetup => l10n.hermesMcpSetupTitle,
    };
    return ComposerPromptSurface(
      semanticsLabel: title,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: AppTypography.standard.copyWith(
              fontWeight: FontWeight.w600,
              color: theme.textPrimary,
            ),
          ),
          if (widget.prompt?.trim().isNotEmpty == true) ...[
            const SizedBox(height: Spacing.xs),
            Text(
              widget.prompt!,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          ],
          const SizedBox(height: Spacing.sm),
          if (_resolved)
            Text(
              l10n.hermesResponseSent,
              style: TextStyle(color: theme.success),
            )
          else ...[
            if (widget.kind == HermesDecisionKind.mcpSetup) ...[
              Text(
                [
                  if (_canApprove) widget.mcpAction!,
                  widget.mcpServer ?? 'MCP server',
                ].join(' '),
                style: AppTypography.bodySmallStyle.copyWith(
                  color: theme.textSecondary,
                ),
              ),
              const SizedBox(height: Spacing.sm),
              Wrap(
                spacing: Spacing.sm,
                runSpacing: Spacing.sm,
                children: [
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
                ],
              ),
            ] else ...[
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
                              },
                      ),
                  ],
                ),
                const SizedBox(height: Spacing.sm),
              ],
              TextField(
                magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                controller: _controller,
                obscureText: _sensitive,
                enableSuggestions: !_sensitive,
                autocorrect: !_sensitive,
                enableIMEPersonalizedLearning: !_sensitive,
                decoration: InputDecoration(
                  labelText: _sensitive
                      ? l10n.hermesSensitiveResponse
                      : l10n.hermesResponse,
                ),
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: Spacing.sm),
              Wrap(
                spacing: Spacing.sm,
                runSpacing: Spacing.sm,
                children: [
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
                    onPressed: _submitting
                        ? null
                        : () => _submit(
                            _selectedChoices.isEmpty
                                ? null
                                : widget.multiSelect
                                ? jsonEncode(_selectedChoices.toList())
                                : _selectedChoices.single,
                          ),
                  ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }
}
