import 'package:cupertino_native_better/cupertino_native_better.dart';
import 'package:cupertino_native_better/utils/reusable_platform_view.dart';
import 'package:flutter/rendering.dart' show RenderUiKitView;
import 'package:flutter/widgets.dart';

extension HostedNativeButton on CNButton {
  /// This button, also showing what changes while iOS still makes it: see
  /// [NativeViewHost].
  Widget get hosted => NativeViewHost(
    look: (
      enabled && onPressed != null,
      label,
      semanticLabel,
      tint,
      (icon?.name, icon?.size, icon?.color, customIcon),
      config.style,
      (config.labelColor, config.labelFontSize, config.labelFontWeight),
    ),
    child: this,
  );
}

extension HostedNativeSegmentedControl on CNSegmentedControl {
  /// This control, also showing what changes while iOS still makes it: see
  /// [NativeViewHost].
  Widget get hosted => NativeViewHost(
    look: (
      labels.join('\u0000'),
      sfSymbols?.map((symbol) => symbol.name).join('|'),
      selectedIndex,
      enabled,
      color,
      semanticLabel,
      iconColor,
    ),
    child: this,
  );
}

extension HostedNativeMenuButton on CNPopupMenuButton {
  /// This button, also showing what changes in it or its menu while iOS
  /// still makes it: see [NativeViewHost].
  Widget get hosted => NativeViewHost(
    look: (
      buttonLabel,
      semanticLabel,
      (buttonIcon?.name, buttonIcon?.size, buttonIcon?.color),
      _rows(items).join('\u0000'),
    ),
    child: this,
  );

  static Iterable<Object?> _rows(List<CNPopupMenuEntry> entries) sync* {
    for (final entry in entries) {
      switch (entry) {
        case CNPopupMenuItem():
          yield (
            entry.label,
            entry.subtitle,
            entry.icon?.name,
            entry.enabled,
            entry.checked,
            entry.isDestructive,
          );
        case CNPopupMenuSubmenu():
          yield (entry.label, entry.style, entry.items.length);
          yield* _rows(entry.items);
        default:
          yield null;
      }
    }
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
      asked =
          asked ||
          element.widget is UiKitView ||
          element.widget is ReusableDarwinPlatformView;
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
