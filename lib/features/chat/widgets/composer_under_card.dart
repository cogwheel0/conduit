import 'dart:math' as math;
import 'dart:ui' show clampDouble;

import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart'
    show conduitScaledControlExtent;
import 'package:conduit/shared/widgets/room_above_message_box.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'docked_by_itself.dart';

/// What stands over the message box, above the [box] itself: a column.
///
/// While a card waits for an answer, the box gives way: the card takes what it
/// needs, up to all but one line of the draft, and the box what is left, in one
/// layout. What is [attached] scrolls in what the card leaves it, a row at least.
/// They still count to the page as high as they would be, so the transcript
/// doesn't move as they give way or come back.
class ComposerUnderCard extends StatelessWidget {
  const ComposerUnderCard({
    super.key,
    required this.card,
    required this.between,
    required this.box,
    required this.isOneRow,
    this.attached,
    this.panel = 0,
  });

  /// What the message has beside its words, on top. It has insets of its own.
  final Widget? attached;
  final Widget? card;
  final List<Widget> between;
  final Widget box;

  /// Whether the [box] has its field and its buttons in one row.
  final bool isOneRow;

  /// How high the panel is that stands in for the keyboard.
  final double panel;

  /// The most of the screen's height the box takes.
  static const mostOfScreen = 0.4;

  @override
  Widget build(BuildContext context) => _Stack(
    heights: DockedHeightsScope.maybeOf(context),
    waits: cardWaitsIn(card),
    room: roomOverKeyboard(context, panel: panel),
    // A line of text and the row of buttons under it.
    leastBox:
        conduitScaledControlExtent(context) +
        (isOneRow
            ? Spacing.sm
            : MediaQuery.textScalerOf(context).scale(28) + Spacing.xl),
    mostBox: MediaQuery.sizeOf(context).height * mostOfScreen,
    hasAttached: attached != null,
    children: [
      if (attached case final attached?)
        SingleChildScrollView(
          primary: false,
          // Its last row, where there is room for one.
          reverse: true,
          child: UnderWaitingCard(waits: cardWaitsIn(card), child: attached),
        ),
      if (card case final card?)
        DockedByItself(
          child: Padding(
            padding: const EdgeInsets.only(bottom: Spacing.xs),
            child: card,
          ),
        ),
      ...between,
      box,
    ],
  );
}

/// Whether a card in [overlay] waits for an answer. A plan or a chip alone
/// doesn't.
bool cardWaitsIn(Widget? overlay) =>
    overlay is OverWaitingCard ? cardWaitsIn(overlay.card) : overlay != null;

/// Something that stands [above] a card, if there is one. It scrolls in what
/// the card's least room leaves it.
class OverWaitingCard extends StatelessWidget {
  const OverWaitingCard({super.key, required this.above, required this.card});

  final Widget? above;
  final Widget? card;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (above case final above?)
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: card == null
                  ? double.infinity
                  : math.max(0, constraints.maxHeight - kLeastCardHeight),
            ),
            child: SingleChildScrollView(primary: false, child: above),
          ),
        if (card case final card?)
          Flexible(
            key: const ValueKey('over-waiting-card'),
            flex: constraints.hasBoundedHeight ? 1 : 0,
            child: card,
          ),
      ],
    ),
  );
}

class _Stack extends MultiChildRenderObjectWidget {
  const _Stack({
    required this.heights,
    required this.waits,
    required this.room,
    required this.leastBox,
    required this.mostBox,
    required this.hasAttached,
    required super.children,
  });

  final DockedHeights? heights;
  final bool waits;
  final double room;
  final double leastBox;
  final double mostBox;
  final bool hasAttached;

  @override
  _RenderStack createRenderObject(BuildContext context) =>
      _RenderStack(heights, (waits, room, leastBox, mostBox), hasAttached);

  @override
  void updateRenderObject(BuildContext context, _RenderStack renderObject) =>
      renderObject
        ..heights = heights
        ..rule = (waits, room, leastBox, mostBox)
        ..hasAttached = hasAttached;
}

/// A card in a low window, at the largest text: rather less of it than its title
/// behind the top bar.
const double _lowestCard = 120;

/// The least of a row of what is attached, and what is free around it.
const double _lowestRow = 48;
const double _aroundRow = Spacing.sm * 2;

class _StackParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderStack extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _StackParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _StackParentData> {
  _RenderStack(this._heights, this._rule, this._hasAttached);

  DockedHeights? _heights;
  set heights(DockedHeights? value) {
    if (identical(value, _heights)) return;
    _heights?.say(this, null);
    _heights = value;
    markNeedsLayout();
  }

  (bool waits, double room, double leastBox, double mostBox) _rule;
  set rule((bool, double, double, double) value) {
    if (value == _rule) return;
    _rule = value;
    markNeedsLayout();
  }

  bool _hasAttached;
  set hasAttached(bool value) {
    if (value == _hasAttached) return;
    _hasAttached = value;
    markNeedsLayout();
  }

  /// How high what is attached would be, were there room.
  double _attachedHeight = 0;

  /// How high a row of it is, under a card.
  double _rowHeight = 0;

  /// How much higher the draft would be, were there room.
  double _missing = 0;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _StackParentData) {
      child.parentData = _StackParentData();
    }
  }

  @override
  void performLayout() {
    final (waits, room, leastBox, mostBox) = _rule;
    final free = BoxConstraints(
      maxWidth: math.max(0, constraints.maxWidth - 2 * Spacing.screenPadding),
    );
    final box = lastChild!;
    final attached = _hasAttached ? firstChild : null;
    final card = !waits
        ? null
        : attached == null
        ? firstChild
        : childAfter(attached);
    var between = 0.0;
    for (var child = firstChild; child != box; child = childAfter(child!)) {
      if (child == card || child == attached) continue;
      child!.layout(free, parentUsesSize: true);
      between += child.size.height;
    }
    final wide = BoxConstraints(maxWidth: constraints.maxWidth);
    if (card == null) {
      attached?.layout(wide, parentUsesSize: true);
      box.layout(free, parentUsesSize: true);
      _heights?.say(this, null);
    } else {
      // What is attached keeps a row, and gets more where the card leaves it.
      var row = 0.0;
      if (attached != null) {
        attached.layout(wide, parentUsesSize: true);
        row = [
          attached.size.height,
          _rowHeight + _aroundRow,
          // A row can be high at the largest text.
          math.max(_lowestRow, (room - between - leastBox) / 3),
        ].reduce(math.min);
      }
      card.layout(
        free.copyWith(
          maxHeight: math.max(_lowestCard, room - between - row - leastBox),
        ),
        parentUsesSize: true,
      );
      var above = between;
      var given = 0.0;
      if (attached != null) {
        attached.layout(
          wide.copyWith(
            maxHeight: math.max(
              row,
              room - between - leastBox - card.size.height,
            ),
          ),
          parentUsesSize: true,
        );
        above += attached.size.height;
        given = _attachedHeight - attached.size.height;
      }
      box.layout(
        free.copyWith(
          maxHeight: math.max(leastBox, room - above - card.size.height),
        ),
        parentUsesSize: true,
      );
      final height = box.size.height;
      given += math.max(0.0, math.min(mostBox, height + _missing) - height);
      _heights?.say(this, given == 0 ? null : -given);
    }
    var width = 0.0;
    var height = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      width = math.max(width, child.size.width);
      height += child.size.height;
    }
    size = constraints.constrain(
      Size(constraints.hasBoundedWidth ? constraints.maxWidth : width, height),
    );
    var top = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      (child.parentData! as _StackParentData).offset = Offset(
        (size.width - child.size.width) / 2,
        top,
      );
      top += child.size.height;
    }
  }

  @override
  void detach() {
    _heights?.say(this, null);
    super.detach();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    markNeedsLayout();
  }

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// Whether a card waits under what is attached, which then has room for a row.
class UnderWaitingCard extends InheritedWidget {
  const UnderWaitingCard({
    super.key,
    required this.waits,
    required super.child,
  });

  final bool waits;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<UnderWaitingCard>()?.waits ??
      false;

  @override
  bool updateShouldNotify(UnderWaitingCard oldWidget) =>
      waits != oldWidget.waits;
}

/// Around what is attached as it is without a card: that height counts to the
/// page, whatever of it is shown.
class AttachedHeight extends SingleChildRenderObjectWidget {
  const AttachedHeight({super.key, required super.child});

  @override
  _RenderTellsHeight createRenderObject(BuildContext context) =>
      _RenderTellsHeight((stack, height) => stack._attachedHeight = height);
}

/// Around what stands in a row under a card: one is always in sight.
class AttachedRow extends SingleChildRenderObjectWidget {
  const AttachedRow({super.key, required super.child});

  @override
  _RenderTellsHeight createRenderObject(BuildContext context) =>
      _RenderTellsHeight((stack, height) => stack._rowHeight = height);
}

class _RenderTellsHeight extends RenderProxyBox {
  _RenderTellsHeight(this._tell);

  final void Function(_RenderStack stack, double height) _tell;

  @override
  void performLayout() {
    super.performLayout();
    RenderObject? above = parent;
    while (above != null && above is! _RenderStack) {
      above = above.parent;
    }
    if (above is _RenderStack) _tell(above, size.height);
  }
}

/// Around the draft's field in a [ComposerUnderCard]. Says how high it would be
/// with room for all its lines. In the layout that gives it another height, it
/// takes its place too: the line with the cursor stays in sight as it gets lower,
/// and no iOS bounce follows as it gets higher.
class ComposerDraftField extends StatefulWidget {
  const ComposerDraftField({super.key, required this.child});

  final Widget child;

  @override
  State<ComposerDraftField> createState() => _ComposerDraftFieldState();
}

class _ComposerDraftFieldState extends State<ComposerDraftField> {
  late ScrollBehavior _behavior;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final behavior = ScrollConfiguration.of(context);
    _behavior = behavior.copyWith(
      physics: _KeepsCursor(_place, parent: behavior.getScrollPhysics(context)),
    );
  }

  /// As laid out last. Null before a layout that changed something.
  double? _height;

  /// Where the draft stands in a field of [height], that stood at [offset] and was
  /// [first] high at first.
  double _place(double offset, double height, double first) {
    final before = _height ?? first;
    _height = height;
    if (height >= before) return offset;
    return switch (_cursor()) {
      (final top, final bottom) => math.max(
        math.min(offset, top),
        bottom - height,
      ),
      null => offset,
    };
  }

  /// The top and the bottom of the line with the cursor in the whole draft. Asked
  /// while the field is laid out.
  (double, double)? _cursor() {
    RenderEditable? field;
    void visit(Element element) {
      if (element case StatefulElement(state: final EditableTextState state)) {
        field = state.renderEditable;
      } else if (field == null) {
        element.visitChildren(visit);
      }
    }

    (context as Element).visitChildren(visit);
    final selection = field?.selection;
    if (field == null || selection == null || !selection.isValid) return null;
    final bottom =
        field!
            .getEndpointsForSelection(
              TextSelection.fromPosition(selection.extent),
            )
            .first
            .point
            .dy +
        field!.offset.pixels;
    return (bottom - field!.preferredLineHeight, bottom);
  }

  @override
  Widget build(BuildContext context) => _Draft(
    child: ScrollConfiguration(behavior: _behavior, child: widget.child),
  );
}

class _KeepsCursor extends ScrollPhysics {
  const _KeepsCursor(this.place, {super.parent});

  final double Function(double offset, double height, double first) place;

  @override
  _KeepsCursor applyTo(ScrollPhysics? ancestor) =>
      _KeepsCursor(place, parent: buildParent(ancestor));

  // What it stood at before can be from an older layout: with that, Flutter
  // leaves an offset past the end to iOS, which bounces it back.
  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    final offset = place(
      super.adjustPositionForNewDimensions(
        oldPosition: oldPosition,
        newPosition: newPosition,
        isScrolling: isScrolling,
        velocity: velocity,
      ),
      newPosition.viewportDimension,
      oldPosition.viewportDimension,
    );
    return isScrolling
        ? offset
        : clampDouble(
            offset,
            newPosition.minScrollExtent,
            newPosition.maxScrollExtent,
          );
  }
}

class _Draft extends SingleChildRenderObjectWidget {
  const _Draft({required super.child});

  @override
  _RenderDraft createRenderObject(BuildContext context) => _RenderDraft();
}

class _RenderDraft extends RenderProxyBox {
  /// Where it said last how much is missing.
  _RenderStack? _told;

  _RenderStack? get _stack {
    RenderObject? above = parent;
    while (above != null && above is! _RenderStack) {
      above = above.parent;
    }
    return above as _RenderStack?;
  }

  @override
  void performLayout() {
    super.performLayout();
    final stack = _told = _stack;
    if (stack == null) return;
    stack._missing = stack._rule.$1
        ? math.max(
            0,
            child!.getMaxIntrinsicHeight(constraints.maxWidth) - size.height,
          )
        : 0;
  }

  /// A box without a draft's field misses nothing.
  @override
  void detach() {
    _told?._missing = 0;
    _told = null;
    super.detach();
  }
}
