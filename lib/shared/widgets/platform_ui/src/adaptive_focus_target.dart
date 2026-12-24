import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'platform_ui_capabilities.dart';

/// A stop for the keyboard around a control drawn in Flutter, which Enter or
/// Space activates. While the keyboard is in use it shows its focus as the
/// platform's own buttons do: a tint on Android, a ring on iOS.
class AdaptiveFocusTarget extends StatefulWidget {
  const AdaptiveFocusTarget({
    super.key,
    required this.onActivate,
    this.shape = const StadiumBorder(),
    this.mouseCursor = MouseCursor.defer,
    required this.child,
  });

  final VoidCallback onActivate;

  /// The outline of [child].
  final OutlinedBorder shape;
  final MouseCursor mouseCursor;
  final Widget child;

  @override
  State<AdaptiveFocusTarget> createState() => _AdaptiveFocusTargetState();
}

class _AdaptiveFocusTargetState extends State<AdaptiveFocusTarget> {
  bool _showsFocus = false;

  /// As Material's icon button draws it, and Cupertino's button.
  ShapeDecoration _highlight() => PlatformUiCapabilities.isIOS
      ? ShapeDecoration(
          shape: widget.shape.copyWith(
            side: BorderSide(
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
            ),
          ),
        )
      : ShapeDecoration(
          shape: widget.shape,
          color: Theme.of(context).colorScheme.onSurfaceVariant
              .withValues(alpha: 0.1),
        );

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
      decoration: _showsFocus ? _highlight() : const BoxDecoration(),
      child: widget.child,
    ),
  );
}
