import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';

import 'dart:io' show Platform;

import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/theme/conduit_input_styles.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/markdown/renderer/reading_direction.dart';
import '../../../shared/widgets/themed_sheets.dart';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/models/interface_settings.dart'
    show ChatTextDirection;

/// Full-screen bottom sheet editor shown when the chat input grows large.
///
/// Presented by the shared modal-sheet helper so Flutter's built-in
/// drag-to-dismiss gesture works naturally. The send button mirrors the
/// compact chat input.
class ExpandedTextEditorSheet extends StatefulWidget {
  const ExpandedTextEditorSheet({
    super.key,
    required this.controller,
    required this.onSend,
    required this.onClose,
    required this.direction,
    this.hint,
  });

  final TextEditingController controller;
  final VoidCallback onSend;
  final VoidCallback onClose;

  /// Which way the message box it was opened from reads, also once that
  /// changes.
  final ValueListenable<ChatTextDirection> direction;

  /// Shown while the editor is empty: the composer's own placeholder (such
  /// as "Ask" and the chat's model), or "Ask Conduit".
  final String? hint;

  @override
  State<ExpandedTextEditorSheet> createState() =>
      _ExpandedTextEditorSheetState();
}

class _ExpandedTextEditorSheetState extends State<ExpandedTextEditorSheet> {
  bool _hasText = false;

  @override
  void initState() {
    super.initState();
    _hasText = widget.controller.text.trim().isNotEmpty;
    widget.controller.addListener(_onTextChanged);
  }

  @override
  void dispose() {
    // Guard: the controller may already be disposed by the time this runs
    // (the .then() callback on the modal future disposes it first).
    try {
      widget.controller.removeListener(_onTextChanged);
    } catch (_) {}
    super.dispose();
  }

  void _onTextChanged() {
    final hasText = widget.controller.text.trim().isNotEmpty;
    if (hasText != _hasText) setState(() => _hasText = hasText);
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final viewInsets = MediaQuery.of(context).viewInsets;
    final viewPadding = MediaQuery.of(context).viewPadding;
    // Match the dense (compact) chat input button — 36px, medium size.
    const double buttonSize = 36.0;

    final iconColor = _hasText
        ? theme.buttonPrimaryText
        : theme.textPrimary.withValues(alpha: Alpha.disabled);
    final sendIcon = Platform.isIOS
        ? CupertinoIcons.arrow_up
        : Icons.arrow_upward;

    final sendButton = AdaptiveButton.icon(
      onPressed: _hasText ? widget.onSend : null,
      enabled: _hasText,
      style: conduitUsesOpaqueGlassFallback()
          ? AdaptiveButtonStyle.filled
          : AdaptiveButtonStyle.prominentGlass,
      color: theme.buttonPrimary,
      size: AdaptiveButtonSize.medium,
      minSize: const Size(buttonSize, buttonSize),
      padding: EdgeInsets.zero,
      borderRadius: BorderRadius.circular(buttonSize),
      useSmoothRectangleBorder: false,
      icon: sendIcon,
      iconSize: IconSize.small + 1,
      iconColor: iconColor,
      semanticLabel: l10n.send,
    );

    final closeButton = SheetCloseButton(
      onPressed: widget.onClose,
      color: theme.textPrimary,
      iconSize: IconSize.small + 1,
      buttonSize: buttonSize,
    );

    // useSafeArea: true on the presenter already constrains the sheet to the
    // safe area, so no manual height calculation is needed.
    return Container(
      height: double.infinity,
      decoration: BoxDecoration(
        color: theme.surfaceBackground,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(AppBorderRadius.bottomSheet),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Drag handle — primary dismiss affordance.
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.symmetric(vertical: Spacing.sm),
              decoration: BoxDecoration(
                color: theme.dividerColor,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          // Text editor
          Expanded(
            child: ValueListenableBuilder(
              valueListenable: widget.direction,
              builder: (_, direction, field) =>
                  ReadingDirectionScope(direction: direction, child: field!),
              child: TypedTextDirection(
                controller: widget.controller,
                child: TextField(
                  controller: widget.controller,
                  autofocus: true,
                  maxLines: null,
                  expands: true,
                  textAlignVertical: TextAlignVertical.top,
                  magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                  style: AppTypography.chatMessageStyle.copyWith(
                    color: theme.textPrimary,
                    height: 1.5,
                  ),
                  decoration: context.conduitInputStyles
                      .borderless(hint: widget.hint ?? l10n.messageHintText)
                      .copyWith(
                        contentPadding: const EdgeInsets.fromLTRB(
                          Spacing.md,
                          Spacing.xs,
                          Spacing.md,
                          Spacing.sm,
                        ),
                        isDense: true,
                      ),
                ),
              ),
            ),
          ),
          // Bottom bar — send button, keyboard-aware.
          Padding(
            padding: EdgeInsets.fromLTRB(
              Spacing.screenPadding,
              Spacing.sm,
              Spacing.screenPadding,
              viewInsets.bottom > 0
                  ? viewInsets.bottom + Spacing.sm
                  : Spacing.md + viewPadding.bottom,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [closeButton, sendButton],
            ),
          ),
        ],
      ),
    );
  }
}
