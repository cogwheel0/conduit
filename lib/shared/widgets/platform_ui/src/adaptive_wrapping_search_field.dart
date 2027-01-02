import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../theme/theme_extensions.dart';
import 'adaptive_inputs.dart';
import 'hint_lines.dart';
import 'platform_ui_capabilities.dart';

/// [oneLine], or at a large text size, where the hint is longer than the line, a search
/// field on [surface] whose hint goes on to further lines: neither the system's search
/// bar nor Flutter's iOS search field can do that.
class AdaptiveWrappingSearchField extends StatelessWidget {
  const AdaptiveWrappingSearchField({
    super.key,
    required this.controller,
    required this.hintText,
    required this.onChanged,
    required this.onClear,
    required this.oneLine,
    required this.surface,
    this.focusNode,
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final String hintText;
  final ValueChanged<String> onChanged;

  /// As `ConduitGlassSearchField` has it: on iOS, clearing is told as an edit.
  final VoidCallback onClear;
  final Widget oneLine;
  final Widget Function(Widget field) surface;

  bool _fits(BuildContext context, double width) {
    final bold = MediaQuery.boldTextOf(context) ? FontWeight.bold : null;
    final words = TextPainter.computeWidth(
      text: TextSpan(
        text: hintText,
        style: AppTypography.standard.copyWith(fontWeight: bold),
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    );
    // Beside its icon.
    return words <= width - TouchTarget.minimum - Spacing.lg;
  }

  @override
  Widget build(BuildContext context) {
    final lines = HintLines(context, hint: hintText, maxLines: 1);
    if (!lines.wraps) return oneLine;
    return LayoutBuilder(
      builder: (context, room) =>
          _fits(context, room.maxWidth) ? oneLine : _wrapped(context),
    );
  }

  Widget _wrapped(BuildContext context) {
    final theme = context.conduitTheme;
    final ios = PlatformUiCapabilities.isIOS;
    Widget icon(IconData data) =>
        Icon(data, color: theme.iconSecondary, size: 18);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: TouchTarget.minimum),
      child: surface(
        CupertinoTheme(
          // As the one-line field has it: the cursor in the system's tint.
          data: const CupertinoThemeData(
            primaryColor: CupertinoColors.activeBlue,
          ),
          child: ListenableBuilder(
            listenable: controller,
            builder: (context, _) => AdaptiveTextField(
              controller: controller,
              focusNode: focusNode,
              onChanged: onChanged,
              placeholder: hintText,
              textInputAction: TextInputAction.search,
              style: AppTypography.standard.copyWith(color: theme.textPrimary),
              prefixIcon: icon(ios ? CupertinoIcons.search : Icons.search),
              suffixIcon: controller.text.isEmpty
                  ? null
                  : IconButton(
                      onPressed: ios ? _clear : onClear,
                      tooltip: MaterialLocalizations.of(context)
                          .clearButtonTooltip,
                      icon: icon(
                        ios ? CupertinoIcons.xmark_circle_fill : Icons.clear,
                      ),
                    ),
              padding: const EdgeInsets.all(Spacing.sm),
              decoration: InputDecoration(
                hintStyle: AppTypography.inputHintStyle.copyWith(
                  color: theme.inputPlaceholder,
                ),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                filled: false,
              ),
              cupertinoDecoration: const BoxDecoration(),
            ),
          ),
        ),
      ),
    );
  }

  void _clear() {
    controller.clear();
    onChanged('');
  }
}
