import 'dart:math' as math;
import 'dart:ui' show clampDouble;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/theme_extensions.dart';

/// A sheet's [header], its scrolling [body] and its [footer], in a height that
/// is bounded.
///
/// The header and the footer stay in sight while the body scrolls between
/// them. Where they leave the body too little room, as in landscape or at a
/// large text size with the keyboard up, all three scroll together instead, so
/// nothing overflows and the footer is still reached by scrolling.
class SheetColumn extends StatefulWidget {
  const SheetColumn({
    super.key,
    required this.header,
    required this.body,
    this.footer = const [],
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
  }) : controller = null,
       leastHeight = null;

  /// For a sheet that is dragged to another height by [controller], which it
  /// fills.
  ///
  /// [leastHeight] is what the column has with the sheet dragged to its lowest.
  /// It decides what scrolls, not the height of the moment: the controller
  /// can't change hands during the drag it leads.
  const SheetColumn.draggable({
    super.key,
    required this.header,
    required ScrollController this.controller,
    required double this.leastHeight,
    required this.body,
    this.footer = const [],
    this.keyboardDismissBehavior = ScrollViewKeyboardDismissBehavior.manual,
  });

  /// The scroll view that moves all three.
  static const scrollKey = Key('sheet-column-scroll');

  final List<Widget> header;

  /// A list takes the controller, whichever it is handed: without one it takes
  /// drags that are the column's. It must shrink-wrap its height, since it is
  /// laid out at its full height while all three scroll together.
  final Widget Function(ScrollController controller) body;
  final ScrollController? controller;
  final double? leastHeight;
  final List<Widget> footer;

  /// What a drag does to the keyboard while all three scroll together.
  final ScrollViewKeyboardDismissBehavior keyboardDismissBehavior;

  @override
  State<SheetColumn> createState() => _SheetColumnState();
}

class _SheetColumnState extends State<SheetColumn> {
  /// The column's bound when it scrolls as one: a [Flexible] needs a finite
  /// one, and no body comes near it.
  static const _unpinnedMaximumHeight = 100000.0;

  final _ownOuter = ScrollController();
  final _ownList = ScrollController();
  bool? _pinned;

  /// As laid out last. Null before, for one frame.
  double? _header;
  double? _footer;

  /// Whichever scrolls has the sheet's controller, where there is one.
  ScrollController get _outer =>
      _pinned == false ? widget.controller ?? _ownOuter : _ownOuter;
  ScrollController get _list =>
      _pinned == false ? _ownList : widget.controller ?? _ownList;

  @override
  void dispose() {
    _ownOuter.dispose();
    _ownList.dispose();
    super.dispose();
  }

  bool _isPinned(BuildContext context, double height) {
    final large = math.max(
      1.0,
      MediaQuery.textScalerOf(context).scale(1) / 1.3,
    );
    final (header, footer) = (_header, _footer);
    if (header == null || footer == null) return height >= 300 * large;
    // At its lowest, a sheet needs only enough of its list to be dragged by.
    final body = widget.controller == null ? 120 * large : TouchTarget.minimum;
    return height >= header + footer + body;
  }

  /// Changes what scrolls, and hands over how far it was scrolled: a scroll
  /// view keeps its own distance, also where nothing is left to scroll.
  void _pin(bool pinned) {
    if (pinned == _pinned) return;
    final before = _pinned == false ? _outer : _list;
    final distance = before.hasClients ? before.offset : 0.0;
    _pinned = pinned;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pinned != pinned) return;
      final (still, scrolls) = pinned ? (_outer, _list) : (_list, _outer);
      if (still.hasClients) still.jumpTo(0);
      if (!scrolls.hasClients) return;
      scrolls.jumpTo(
        clampDouble(distance, 0, scrolls.position.maxScrollExtent),
      );
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, constraints) {
      final pinned = _isPinned(
        context,
        widget.leastHeight ?? constraints.maxHeight,
      );
      _pin(pinned);
      final behavior = ScrollConfiguration.of(context);
      // Both layouts are the same tree, so switching between them as the
      // keyboard comes and goes keeps the state below and the focused field.
      // Pinned, the outer scroll view does not move and the column is held to
      // the sheet, so the body scrolls above the footer. Otherwise the column
      // takes its full height and scrolls as one; the body's own list then
      // takes no drags, so they scroll the whole sheet.
      return SingleChildScrollView(
        key: SheetColumn.scrollKey,
        primary: false,
        controller: _outer,
        physics: pinned ? const NeverScrollableScrollPhysics() : null,
        keyboardDismissBehavior: widget.keyboardDismissBehavior,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: pinned ? constraints.maxHeight : _unpinnedMaximumHeight,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Measured(
                onHeight: (height) => setState(() => _header = height),
                child: _part(widget.header),
              ),
              Flexible(
                fit: pinned && widget.controller != null
                    ? FlexFit.tight
                    : FlexFit.loose,
                child: ScrollConfiguration(
                  behavior: pinned
                      ? behavior
                      : behavior.copyWith(
                          scrollbars: false,
                          physics: const NeverScrollableScrollPhysics(),
                        ),
                  child: widget.body(_list),
                ),
              ),
              _Measured(
                onHeight: (height) => setState(() => _footer = height),
                child: _part(widget.footer),
              ),
            ],
          ),
        ),
      );
    },
  );

  Widget _part(List<Widget> children) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: children,
  );
}

/// Says how high its child is, after the frame that changed it.
class _Measured extends SingleChildRenderObjectWidget {
  const _Measured({required this.onHeight, required super.child});

  final ValueChanged<double> onHeight;

  @override
  _RenderMeasured createRenderObject(BuildContext context) =>
      _RenderMeasured(onHeight);

  @override
  void updateRenderObject(BuildContext context, _RenderMeasured renderObject) =>
      renderObject.onHeight = onHeight;
}

class _RenderMeasured extends RenderProxyBox {
  _RenderMeasured(this.onHeight);

  ValueChanged<double> onHeight;
  double? _told;

  @override
  void performLayout() {
    super.performLayout();
    final height = size.height;
    if (height == _told) return;
    _told = height;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (attached && height == _told) onHeight(height);
    });
  }
}
