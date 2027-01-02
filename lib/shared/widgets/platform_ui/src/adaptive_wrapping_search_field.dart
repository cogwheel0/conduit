import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../theme/theme_extensions.dart';
import 'adaptive_inputs.dart';
import 'hint_lines.dart';
import 'platform_ui_capabilities.dart';

/// [oneLine], or at a large text size, where the hint is longer than the line, a search
/// field on [surface] whose hint goes on to further lines: neither the system's search
/// bar nor Flutter's iOS search field can do that.
class AdaptiveWrappingSearchField extends StatefulWidget {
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
  final Widget Function(BuildContext context, FocusNode? focus) oneLine;
  final Widget Function(Widget field) surface;

  @override
  State<AdaptiveWrappingSearchField> createState() =>
      _AdaptiveWrappingSearchFieldState();
}

class _AdaptiveWrappingSearchFieldState
    extends State<AdaptiveWrappingSearchField> {
  FocusNode? _ownFocus;
  FocusNode get _focus => widget.focusNode ?? (_ownFocus ??= FocusNode());
  bool? _isOneLine;

  /// The field of one line stays the same as the text size changes around it.
  final _line = GlobalKey();

  @override
  void dispose() {
    _ownFocus?.dispose();
    super.dispose();
  }

  /// One field takes the other's place, as the phone is turned, say: the keyboard goes
  /// along. The new one asks for it only as the focus comes to it.
  void _show({required bool oneLine}) {
    final changes = _isOneLine != null && _isOneLine != oneLine;
    _isOneLine = oneLine;
    if (!changes || !_focus.hasFocus) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focus.unfocus();
      WidgetsBinding.instance
        ..addPostFrameCallback((_) {
          if (mounted) _focus.requestFocus();
        })
        ..ensureVisualUpdate();
    });
  }

  bool _fits(BuildContext context, double width) {
    final bold = MediaQuery.boldTextOf(context) ? FontWeight.bold : null;
    final scaler = MediaQuery.textScalerOf(context);
    // The system's search bar draws the hint larger, and its icon grows with the text.
    final system = PlatformUiCapabilities.usesNativeIOS26;
    final words = TextPainter.computeWidth(
      text: TextSpan(
        text: widget.hintText,
        style: AppTypography.standard.copyWith(
          fontSize: system ? 17 : null,
          fontWeight: bold,
        ),
      ),
      textDirection: Directionality.of(context),
      textScaler: scaler,
    );
    final beside = system
        ? Spacing.xl + scaler.scale(20)
        : TouchTarget.minimum + Spacing.lg;
    return words <= width - beside;
  }

  @override
  Widget build(BuildContext context) {
    final lines = HintLines(context, hint: widget.hintText, maxLines: 1);
    if (!lines.wraps) {
      _show(oneLine: true);
      return _oneLine(context);
    }
    return LayoutBuilder(
      builder: (context, room) {
        final fits = _fits(context, room.maxWidth);
        _show(oneLine: fits);
        return fits ? _oneLine(context) : _wrapped(context);
      },
    );
  }

  Widget _oneLine(BuildContext context) =>
      KeyedSubtree(key: _line, child: widget.oneLine(context, _focus));

  Widget _wrapped(BuildContext context) {
    final theme = context.conduitTheme;
    final ios = PlatformUiCapabilities.isIOS;
    Widget icon(IconData data, [String? label]) =>
        Icon(data, color: theme.iconSecondary, size: 18, semanticLabel: label);
    final clearLabel = MaterialLocalizations.of(context).clearButtonTooltip;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: TouchTarget.minimum),
      child: widget.surface(
        CupertinoTheme(
          // As the one-line field has it: the cursor in the system's tint.
          data: const CupertinoThemeData(
            primaryColor: CupertinoColors.activeBlue,
          ),
          child: ListenableBuilder(
            listenable: widget.controller,
            builder: (context, _) => AdaptiveTextField(
              controller: widget.controller,
              focusNode: _focus,
              onChanged: widget.onChanged,
              placeholder: widget.hintText,
              textInputAction: TextInputAction.search,
              style: AppTypography.standard.copyWith(color: theme.textPrimary),
              prefixIcon: icon(ios ? CupertinoIcons.search : Icons.search),
              suffixIcon: widget.controller.text.isEmpty
                  ? null
                  : ios
                  ? CupertinoButton(
                      onPressed: _clear,
                      padding: EdgeInsets.zero,
                      minimumSize: const Size.square(TouchTarget.minimum),
                      child: icon(CupertinoIcons.xmark_circle_fill, clearLabel),
                    )
                  : IconButton(
                      onPressed: widget.onClear,
                      tooltip: clearLabel,
                      icon: icon(Icons.clear),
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
    widget.controller.clear();
    widget.onChanged('');
  }
}
