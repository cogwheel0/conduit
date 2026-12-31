import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit_core/features/chat/composer/openwebui_elicitation_draft.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/external_link_launcher.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../../shared/widgets/composer_prompt_surface.dart';
import '../../../shared/widgets/conduit_components.dart';

/// The tallest the card may be: the room between the chat page's top bar
/// and its message box, above the keyboard when it is up. The composer lays
/// out from the bottom of a full-height stack, so the card is never told
/// that room and works it out from what the page and the message box
/// measure themselves by.
double _roomAboveMessageBox(BuildContext context) {
  // A scaffold that resizes for the keyboard takes it out of its body's
  // insets, but not out of the screen's height: read it from the view.
  final keyboard = math.max(
    MediaQuery.viewInsetsOf(context).bottom,
    MediaQueryData.fromView(View.of(context)).viewInsets.bottom,
  );
  final topBar =
      MediaQuery.paddingOf(context).top +
      conduitAdaptiveToolbarHeightOf(context) +
      Spacing.md;
  final messageBox =
      conduitScaledControlExtent(context) +
      Spacing.sm * 2 +
      Spacing.xs +
      (keyboard > 0
          ? Spacing.sm
          : math.max(MediaQuery.viewPaddingOf(context).bottom, Spacing.md * 2));
  // The card's own padding and border.
  const card = Spacing.md * 2 + 2;
  return math.max(
    160.0,
    MediaQuery.sizeOf(context).height - keyboard - topBar - messageBox - card,
  );
}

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
    this.reconnecting = false,
  });

  /// An [OpenWebUiComposerPromptKind.elicitation] prompt.
  final OpenWebUiComposerPrompt prompt;

  /// Takes the answer in Open WebUI's shape: `{action: accept|decline|cancel}`,
  /// with `content` on a form's accept.
  final FutureOr<void> Function(Map<String, dynamic> response) onRespond;

  /// Opens a link-mode address in the in-app browser; whether it opened.
  final Future<bool> Function(String url) openLink;

  /// The connection the form came over went, and it waits for Open WebUI
  /// to send it again: shown as it was, with nothing answerable.
  final bool reconnecting;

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

  /// Nothing can be answered now: an answer is on its way, or the form
  /// waits to be sent again.
  bool get _held => _busy || widget.reconnecting;

  /// The browser is being opened: a second tap starts nothing.
  bool _opening = false;

  /// The heading and the footer (error line and buttons), measured after
  /// each layout, and whether the heading scrolls with the fields because
  /// the room left for them is short ([_measureAfterLayout]).
  final GlobalKey _headingKey = GlobalKey();
  final GlobalKey _footerKey = GlobalKey();
  bool _headingScrolls = false;
  double _room = double.infinity;
  bool _measuring = false;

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
    if (_held) return;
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
    if (_held ||
        _opening ||
        uri == null ||
        !(uri.isScheme('http') || uri.isScheme('https'))) {
      return;
    }
    _opening = true;
    final bool opened;
    try {
      opened = await widget.openLink(url);
    } finally {
      _opening = false;
    }
    if (!mounted) return;
    if (!opened) {
      setState(() => _openFailed = true);
      return;
    }
    setState(() => _openFailed = false);
    // The page was opened: Open WebUI reads that as the link's accept.
    await _respond(const <String, dynamic>{'action': 'accept'});
  }

  /// After this layout: the heading scrolls with the fields when they would
  /// get less room than the heading itself takes (the largest text sizes,
  /// or the keyboard up on a short screen). The heading and the footer are
  /// the same height wherever the heading sits, so the answer does not
  /// flip back and forth.
  void _measureAfterLayout(double room) {
    _room = room;
    if (_measuring) return;
    _measuring = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measuring = false;
      if (!mounted) return;
      final heading = _headingKey.currentContext?.size?.height;
      final footer = _footerKey.currentContext?.size?.height;
      if (heading == null || footer == null) return;
      final scrolls = _room - heading - footer < heading;
      if (scrolls != _headingScrolls) {
        setState(() => _headingScrolls = scrolls);
      }
    });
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
    final secondary = AppTypography.bodySmallStyle.copyWith(
      color: theme.textSecondary,
    );
    final room = _roomAboveMessageBox(context);
    _measureAfterLayout(room);
    final heading = KeyedSubtree(
      key: _headingKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ComposerPromptHeading(title),
          if (widget.prompt.message.trim().isNotEmpty) ...[
            const SizedBox(height: Spacing.xs),
            ComposerPromptQuestion(
              child: Text(widget.prompt.message, style: secondary),
            ),
          ],
          const SizedBox(height: Spacing.sm),
        ],
      ),
    );
    return ComposerPromptSurface(
      surfaceKey: const ValueKey('openwebui-elicitation-card'),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: room),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!_headingScrolls) heading,
            // The fields take what the heading and the buttons leave, and
            // scroll there; the focused one is scrolled into view.
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: Spacing.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_headingScrolls) heading,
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
                        key: const ValueKey(
                          'openwebui-elicitation-unsupported',
                        ),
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
            KeyedSubtree(
              key: _footerKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // The fields end at a hairline, not cut off by the buttons.
                  Container(
                    height: BorderWidth.thin,
                    color: theme.dividerColor,
                  ),
                  if (widget.reconnecting) ...[
                    const SizedBox(height: Spacing.sm),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        AppLocalizations.of(context)!.computerReconnecting,
                        key: const ValueKey(
                          'openwebui-elicitation-reconnecting',
                        ),
                        style: AppTypography.bodySmallStyle.copyWith(
                          color: context.conduitTheme.textSecondary,
                        ),
                      ),
                    ),
                  ] else if (_invalid != null || _openFailed) ...[
                    const SizedBox(height: Spacing.sm),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        _openFailed
                            ? l10n.openWebUiElicitationOpenLinkFailed
                            : l10n.openWebUiElicitationInvalidValue(_invalid!),
                        key: const ValueKey('openwebui-elicitation-error'),
                        style: AppTypography.bodySmallStyle.copyWith(
                          color: theme.error,
                        ),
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
                        onPressed: _held
                            ? null
                            : () => _respond(OpenWebUiElicitation.cancelled),
                      ),
                      ConduitButton(
                        text: l10n.openWebUiElicitationDecline,
                        isCompact: true,
                        isSecondary: true,
                        onPressed: _held
                            ? null
                            : () => _respond(OpenWebUiElicitation.declined),
                      ),
                      if (url != null)
                        ConduitButton(
                          text: l10n.terminalOpenInBrowserAction,
                          isCompact: true,
                          isLoading: _busy,
                          onPressed: _held ? null : () => _open(url),
                        )
                      else if (form.supported)
                        ConduitButton(
                          text: l10n.openWebUiPromptSubmit,
                          isCompact: true,
                          isLoading: _busy,
                          onPressed: _held ? null : _submit,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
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
                  onTap: _held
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
                  onTap: _held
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
    // The outlined field the sign-in and server forms use.
    return AccessibleFormField(
      key: ValueKey('openwebui-elicitation-${field.name}-input'),
      controller: _text[field.name],
      enabled: !_held,
      isCompact: true,
      semanticLabel: field.title,
      hint: switch (field.format) {
        OpenWebUiElicitationFormat.date => 'YYYY-MM-DD',
        OpenWebUiElicitationFormat.dateTime => 'YYYY-MM-DDTHH:mm:ssZ',
        _ => null,
      },
      keyboardType: keyboard,
      autocorrect: !(number || field.format != OpenWebUiElicitationFormat.none),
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
    // A radio row (one of a group) or a check row, which a screen reader
    // activates as it would a tap.
    return Semantics(
      checked: selected,
      inMutuallyExclusiveGroup: !multiSelect,
      enabled: onTap != null,
      label: label,
      onTap: onTap,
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
                color: selected ? theme.accentText : theme.iconSecondary,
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
