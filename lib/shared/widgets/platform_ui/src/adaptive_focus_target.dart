import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../theme/color_tokens.dart' show withMinContrast;
import 'platform_ui_capabilities.dart';

/// A stop for the keyboard around a control drawn in Flutter, which Enter or
/// Space activates. While the keyboard is in use a ring shows its focus.
class AdaptiveFocusTarget extends StatefulWidget {
  const AdaptiveFocusTarget({
    super.key,
    required this.onActivate,
    this.shape = const StadiumBorder(),
    this.mouseCursor = MouseCursor.defer,
    required this.child,
  });

  final VoidCallback onActivate;

  /// The outline of [child]. The ring lies inside it, unless its side is
  /// aligned otherwise.
  final OutlinedBorder shape;
  final MouseCursor mouseCursor;
  final Widget child;

  @override
  State<AdaptiveFocusTarget> createState() => _AdaptiveFocusTargetState();
}

class _AdaptiveFocusTargetState extends State<AdaptiveFocusTarget> {
  bool _showsFocus = false;

  BorderSide _ring() {
    // Cupertino's own button draws this one.
    if (PlatformUiCapabilities.isIOS) {
      return BorderSide(
        color:
            HSLColor.fromColor(
                  CupertinoColors.activeBlue.withValues(
                    alpha: kCupertinoFocusColorOpacity,
                  ),
                )
                .withLightness(kCupertinoFocusColorBrightness)
                .withSaturation(kCupertinoFocusColorSaturation)
                .toColor(),
        width: 3.5,
      );
    }
    // Not Material's tint, which is too faint to find.
    final colors = Theme.of(context).colorScheme;
    return BorderSide(
      color: withMinContrast(colors.primary, colors.surfaceContainerHighest, 3),
      width: 2,
    );
  }

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    mouseCursor: widget.mouseCursor,
    onShowFocusHighlight: (shows) => setState(() => _showsFocus = shows),
    actions: {
      ActivateIntent: CallbackAction<ActivateIntent>(
        onInvoke: (_) => widget.onActivate(),
      ),
    },
    child: DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: _showsFocus
          ? ShapeDecoration(
              shape: widget.shape.copyWith(
                side: _ring().copyWith(
                  strokeAlign: widget.shape.side.strokeAlign,
                ),
              ),
            )
          : const BoxDecoration(),
      child: widget.child,
    ),
  );
}
