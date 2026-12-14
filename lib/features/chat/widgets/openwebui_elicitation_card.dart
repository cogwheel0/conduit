import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit_core/features/chat/composer/openwebui_elicitation_draft.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/external_link_launcher.dart';
import '../../../shared/widgets/composer_prompt_surface.dart';
import '../../../shared/widgets/conduit_components.dart';

/// The share of the space above the keyboard a long form may take before it
/// scrolls.
const double _kMaxFormHeightFraction = 0.45;

/// An MCP server's request for input, as Open WebUI's web form builds it:
/// a form of the five kinds of field the core reads, a page to open (link
/// mode), or a line saying the form can't be shown. Submit, Decline and
/// Cancel answer it; Submit names the first field that does not pass and
/// sends nothing.
///
/// Every word here is the MCP server's: drawn as plain text, never as
/// markdown or a link. A link-mode address is shown in full and opened only
/// when the person taps Open in Browser.
class OpenWebUiElicitationCard extends StatefulWidget {
  const OpenWebUiElicitationCard({
    super.key,
    required this.prompt,
    required this.onRespond,
    this.openLink = launchExternalLink,
  });

  /// An [OpenWebUiComposerPromptKind.elicitation] prompt.
  final OpenWebUiComposerPrompt prompt;

  /// Takes the answer in Open WebUI's shape: `{action: accept|decline|cancel}`,
  /// with `content` on a form's accept.
  final FutureOr<void> Function(Map<String, dynamic> response) onRespond;

  /// Opens a link-mode address in the in-app browser; whether it opened.
  final Future<bool> Function(String url) openLink;

  @override
  State<OpenWebUiElicitationCard> createState() =>
      _OpenWebUiElicitationCardState();
}

class _OpenWebUiElicitationCardState extends State<OpenWebUiElicitationCard> {
  late OpenWebUiElicitationDraft _draft;
  final Map<String, TextEditingController> _text = {};

  /// The title of the field Submit found failing.
  String? _invalid;
  bool _openFailed = false;
  bool _busy = false;

  OpenWebUiElicitation get _form => widget.prompt.elicitation!;

  @override
  void initState() {
    super.initState();
    _reset();
  }

  @override
  void didUpdateWidget(covariant OpenWebUiElicitationCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.prompt.identity == widget.prompt.identity) return;
    _disposeText();
    _invalid = null;
    _openFailed = false;
    _reset();
  }

  @override
  void dispose() {
    _disposeText();
    super.dispose();
  }

  void _reset() {
    _draft = OpenWebUiElicitationDraft(_form);
    for (final field in _form.fields) {
      if (field.kind == OpenWebUiElicitationFieldKind.text ||
          field.kind == OpenWebUiElicitationFieldKind.number) {
        _text[field.name] = TextEditingController(
          text: _draft.text(field.name),
        );
      }
    }
  }

  void _disposeText() {
    for (final controller in _text.values) {
      controller.dispose();
    }
    _text.clear();
  }

  Future<void> _respond(Map<String, dynamic> response) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onRespond(response);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _submit() {
    final check = _draft.check();
    final answer = check.answer;
    if (answer == null) {
      final failing = check.invalidField;
      if (failing != null) setState(() => _invalid = _draft.title(failing));
      return;
    }
    setState(() => _invalid = null);
    unawaited(_respond(answer));
  }

  Future<void> _open(String url) async {
    final uri = Uri.tryParse(url);
    if (_busy ||
        uri == null ||
        !(uri.isScheme('http') || uri.isScheme('https'))) {
      return;
    }
    final opened = await widget.openLink(url);
    if (!mounted) return;
    if (!opened) {
      setState(() => _openFailed = true);
      return;
    }
    setState(() => _openFailed = false);
    // The page was opened: Open WebUI reads that as the link's accept.
    await _respond(const <String, dynamic>{'action': 'accept'});
  }

  void _changed(VoidCallback change) => setState(() {
    change();
    _invalid = null;
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final form = _form;
    final title = widget.prompt.title.trim().isEmpty
        ? l10n.openWebUiElicitationTitle
        : widget.prompt.title;
    final url = form.url;
    final maxHeight = math.max(
      160.0,
      math.max(
            0.0,
            MediaQuery.sizeOf(context).height -
                MediaQuery.viewInsetsOf(context).bottom,
          ) *
          _kMaxFormHeightFraction,
    );
    final secondary = AppTypography.bodySmallStyle.copyWith(
      color: theme.textSecondary,
    );
    return ComposerPromptSurface(
      semanticsLabel: title,
      surfaceKey: const ValueKey('openwebui-elicitation-card'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            style: AppTypography.standard.copyWith(
              color: theme.textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (widget.prompt.message.trim().isNotEmpty) ...[
            const SizedBox(height: Spacing.xs),
            Text(widget.prompt.message, style: secondary),
          ],
          const SizedBox(height: Spacing.sm),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (url != null) ...[
                    Text(
                      l10n.openWebUiElicitationOpenLinkHint,
                      style: secondary,
                    ),
                    const SizedBox(height: Spacing.xs),
                    Text(
                      url,
                      key: const ValueKey('openwebui-elicitation-url'),
                      style: AppTypography.bodySmallStyle.copyWith(
                        color: theme.textPrimary,
                      ),
                    ),
                  ] else if (!form.supported)
                    Text(
                      l10n.openWebUiElicitationUnsupported,
                      key: const ValueKey('openwebui-elicitation-unsupported'),
                      style: secondary,
                    )
                  else
                    for (final (index, field) in form.fields.indexed) ...[
                      if (index > 0) const SizedBox(height: Spacing.md),
                      _field(context, field),
                    ],
                ],
              ),
            ),
          ),
          if (_invalid != null || _openFailed) ...[
            const SizedBox(height: Spacing.sm),
            Text(
              _openFailed
                  ? l10n.openWebUiElicitationOpenLinkFailed
                  : l10n.openWebUiElicitationInvalidValue(_invalid!),
              key: const ValueKey('openwebui-elicitation-error'),
              style: AppTypography.bodySmallStyle.copyWith(color: theme.error),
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
                onPressed: _busy
                    ? null
                    : () => _respond(OpenWebUiElicitation.cancelled),
              ),
              ConduitButton(
                text: l10n.openWebUiElicitationDecline,
                isCompact: true,
                isSecondary: true,
                onPressed: _busy
                    ? null
                    : () => _respond(OpenWebUiElicitation.declined),
              ),
              if (url != null)
                ConduitButton(
                  text: l10n.terminalOpenInBrowserAction,
                  isCompact: true,
                  isLoading: _busy,
                  onPressed: _busy ? null : () => _open(url),
                )
              else if (form.supported)
                ConduitButton(
                  text: l10n.openWebUiPromptSubmit,
                  isCompact: true,
                  isLoading: _busy,
                  onPressed: _busy ? null : _submit,
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _field(BuildContext context, OpenWebUiElicitationField field) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    return Column(
      key: ValueKey('openwebui-elicitation-field-${field.name}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text.rich(
          TextSpan(
            text: field.title,
            children: [
              if (field.required)
                TextSpan(
                  text: '  ${l10n.workspaceValveRequired}',
                  style: AppTypography.labelSmallStyle.copyWith(
                    color: theme.textSecondary,
                    fontWeight: FontWeight.w400,
                  ),
                ),
            ],
          ),
          style: AppTypography.bodySmallStyle.copyWith(
            color: theme.textPrimary,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (field.description.isNotEmpty)
          Text(
            field.description,
            style: AppTypography.bodySmallStyle.copyWith(
              color: theme.textSecondary,
            ),
          ),
        const SizedBox(height: Spacing.xs),
        switch (field.kind) {
          OpenWebUiElicitationFieldKind.text ||
          OpenWebUiElicitationFieldKind.number => _input(field),
          OpenWebUiElicitationFieldKind.boolean => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, value) in const [true, false].indexed)
                _ChoiceRow(
                  key: ValueKey('openwebui-elicitation-${field.name}-$index'),
                  label: value
                      ? l10n.openWebUiElicitationYes
                      : l10n.openWebUiElicitationNo,
                  multiSelect: false,
                  selected: _draft.boolean(field.name) == value,
                  onTap: _busy
                      ? null
                      : () => _changed(
                          () => _draft.pickBoolean(field.name, value),
                        ),
                ),
            ],
          ),
          OpenWebUiElicitationFieldKind.choice ||
          OpenWebUiElicitationFieldKind.choices => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, option) in field.options.indexed)
                _ChoiceRow(
                  key: ValueKey('openwebui-elicitation-${field.name}-$index'),
                  label: option.label,
                  multiSelect:
                      field.kind == OpenWebUiElicitationFieldKind.choices,
                  selected: _draft.choices(field.name).contains(index),
                  onTap: _busy
                      ? null
                      : () => _changed(() => _draft.pick(field.name, index)),
                ),
            ],
          ),
        },
      ],
    );
  }

  Widget _input(OpenWebUiElicitationField field) {
    final theme = context.conduitTheme;
    final number = field.kind == OpenWebUiElicitationFieldKind.number;
    final keyboard = number
        ? TextInputType.numberWithOptions(decimal: !field.integer, signed: true)
        : switch (field.format) {
            OpenWebUiElicitationFormat.email => TextInputType.emailAddress,
            OpenWebUiElicitationFormat.uri => TextInputType.url,
            OpenWebUiElicitationFormat.date ||
            OpenWebUiElicitationFormat.dateTime => TextInputType.datetime,
            OpenWebUiElicitationFormat.none => TextInputType.text,
          };
    final plain = number || field.format != OpenWebUiElicitationFormat.none;
    return AdaptiveTextField(
      key: ValueKey('openwebui-elicitation-${field.name}-input'),
      controller: _text[field.name],
      enabled: !_busy,
      placeholder: switch (field.format) {
        OpenWebUiElicitationFormat.date => 'YYYY-MM-DD',
        OpenWebUiElicitationFormat.dateTime => 'YYYY-MM-DDTHH:mm:ssZ',
        _ => null,
      },
      keyboardType: keyboard,
      autocorrect: !plain,
      enableSuggestions: !plain,
      textCapitalization: plain
          ? TextCapitalization.none
          : TextCapitalization.sentences,
      style: AppTypography.bodySmallStyle.copyWith(color: theme.textPrimary),
      onChanged: (value) => _changed(() => _draft.type(field.name, value)),
    );
  }
}

class _ChoiceRow extends StatelessWidget {
  const _ChoiceRow({
    super.key,
    required this.label,
    required this.multiSelect,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool multiSelect;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final icon = multiSelect
        ? (selected
              ? Icons.check_box_rounded
              : Icons.check_box_outline_blank_rounded)
        : (selected
              ? Icons.radio_button_checked_rounded
              : Icons.radio_button_unchecked_rounded);
    return Semantics(
      button: true,
      selected: selected,
      enabled: onTap != null,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(
            children: [
              Icon(
                icon,
                size: 20,
                color: selected ? theme.buttonPrimary : theme.iconSecondary,
              ),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Text(
                  label,
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: theme.textPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
