import 'package:cupertino_native_better/cupertino_native_better.dart';
import 'package:flutter/rendering.dart' show RenderUiKitView;
import 'package:flutter/widgets.dart';

/// A [CNButton] that also shows what changes while iOS still makes it: see
/// [NativeViewHost].
class NativeButton extends StatelessWidget {
  const NativeButton(this.button, {super.key});

  final CNButton button;

  @override
  Widget build(BuildContext context) {
    final icon = button.icon;
    final config = button.config;
    return NativeViewHost(
      look: (
        button.enabled && button.onPressed != null,
        button.label,
        button.semanticLabel,
        button.tint,
        (icon?.name, icon?.size, icon?.color, button.customIcon),
        config.style,
        (config.labelColor, config.labelFontSize, config.labelFontWeight),
      ),
      child: button,
    );
  }
}

/// Makes the native view in [child] anew when [look] changes before iOS has
/// made it.
///
/// The view is made from the values it was first built with, some frames
/// later. cupertino_native_better (2.26.1) then takes the values of that
/// moment for the ones the view has, and never sends what changed between:
/// a button that was off for its first frame stayed grey. Once the view is
/// there, the package sends each change to it.
class NativeViewHost extends StatefulWidget {
  const NativeViewHost({super.key, required this.look, required this.child});

  /// All that [child]'s native view shows, compared with `==`.
  final Object look;
  final Widget child;

  @override
  State<NativeViewHost> createState() => _NativeViewHostState();
}

class _NativeViewHostState extends State<NativeViewHost> {
  int _view = 0;

  @override
  void didUpdateWidget(NativeViewHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.look != widget.look && _isBeingMade) _view++;
  }

  bool get _isBeingMade {
    var asked = false;
    var made = false;
    void visit(Element element) {
      asked = asked || element.widget is UiKitView;
      made = made || element.renderObject is RenderUiKitView;
      if (!made) element.visitChildren(visit);
    }

    // `visitChildElements` is not for use during a build.
    (context as Element).visitChildren(visit);
    return asked && !made;
  }

  @override
  Widget build(BuildContext context) =>
      KeyedSubtree(key: ValueKey(_view), child: widget.child);
}
