import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Scrolls a reversed list, whose newest row is first, so that what is read stays where
/// it is as rows come, go or grow below it. At its end the list goes along with them.
///
/// The offset is corrected within the layout, as the chat's timeline does it, so no
/// frame shows the rows moved. The list's rows are [StillListRow]s.
class StillListScrollController extends ScrollController {
  /// Where a row is in the list as it was built last, the newest 0: which way to look
  /// for one that is no longer laid out.
  int? Function(Object id)? indexOf;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _StillListPosition(
    indexOf: (id) => indexOf?.call(id),
    physics: physics,
    context: context,
    initialPixels: initialScrollOffset,
    keepScrollOffset: keepScrollOffset,
    oldPosition: oldPosition,
    debugLabel: debugLabel,
  );
}

/// A row that its list knows by [id], also once it was built anew.
class StillListRow extends SingleChildRenderObjectWidget {
  const StillListRow({super.key, required this.id, required super.child});

  final Object id;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderRow(id);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _RenderRow).id = id;
}

class _RenderRow extends RenderProxyBox {
  _RenderRow(this.id);

  Object id;

  /// As last laid out: the list reads it while it lays out others.
  double height = 0;

  @override
  void performLayout() {
    super.performLayout();
    height = size.height;
  }
}

class _StillListPosition extends ScrollPositionWithSingleContext {
  _StillListPosition({
    required this.indexOf,
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  final int? Function(Object id) indexOf;

  static const _epsilon = 0.5;

  /// How often one layout goes a page further for a row that was pushed out of it.
  static const _mostLooks = 6;

  RenderSliverMultiBoxAdaptor? _found;

  /// The rows read as the last layout settled, and how far the top of each was from the
  /// list's end: one that grows pushes what is below it.
  List<(Object, double)> _read = const [];

  /// Where the page was then, and the top of what there was to read.
  double _at = 0;
  double _top = 0;

  /// Where the page was before the layout under way, and where Flutter's own
  /// corrections had taken it by the time the list knew its size.
  double? _from;
  double? _began;
  bool _moved = false;
  int _looks = 0;

  @override
  void correctBy(double correction) {
    _from ??= pixels;
    super.correctBy(correction);
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    if (hasPixels) _from ??= pixels;
    final settles = super.applyContentDimensions(
      minScrollExtent,
      maxScrollExtent,
    );
    if (!settles) return false;
    final began = _began ??= pixels;
    // Those corrections can have taken a page off the end that was sent there, or back
    // from a top that is lower now.
    final from = _from ?? began;
    final atEnd = from <= _epsilon;
    // Pulled past its end, it is left to that.
    if (from >= -_epsilon &&
        (atEnd ? _looks++ < _mostLooks : _read.isNotEmpty)) {
      final target = atEnd ? minScrollExtent : _stays(from) ?? began;
      if ((target - pixels).abs() > _epsilon) {
        correctPixels(target);
        _moved = true;
        return false;
      }
    }
    _note();
    // A page that runs on after a swipe does so on a line of its own, which doesn't know
    // of this: it would go back to it.
    if (_moved && activity is BallisticScrollActivity) {
      activity!.resetActivity();
    }
    _moved = false;
    return true;
  }

  /// The offset at which what was read is where it was, moved as far as the page was, to
  /// [from]; or one to look for it at. Null where it can't be found.
  double? _stays(double from) {
    final now = {for (final (id, _, top) in _rows()) id: top};
    for (final (id, before) in _read) {
      if (now[id] case final top?) {
        // Pulled past the top, it is left to that, too.
        final past = math.max(0, from - _top);
        return (from + top - before).clamp(
          minScrollExtent,
          maxScrollExtent + past,
        );
      }
    }
    // Sent somewhere else, as by the scroll bar, the page has others to read.
    if ((from - _at).abs() > viewportDimension) return null;
    if (_looks++ >= _mostLooks) return null;
    final wanted = [for (final (id, _) in _read) ?indexOf(id)].firstOrNull;
    if (wanted == null) return null;
    final lowest = [for (final id in now.keys) ?indexOf(id)].firstOrNull;
    final page = lowest != null && wanted < lowest
        ? -viewportDimension
        : viewportDimension;
    return (pixels + page).clamp(minScrollExtent, maxScrollExtent);
  }

  void _note() {
    _from = null;
    _began = null;
    _looks = 0;
    _at = pixels;
    _top = maxScrollExtent;
    final rows = _rows().toList();
    final first = rows.indexWhere((row) => row.$2 >= pixels);
    // The lowest that is whole, or the one that fills the page.
    _read = [
      for (final (id, _, top) in rows.skip(
        first < 0 ? math.max(0, rows.length - 1) : first,
      ))
        (id, top),
    ];
  }

  /// The rows laid out, the newest first, by how far the foot and the top of each are
  /// from the list's end.
  Iterable<(Object, double, double)> _rows() sync* {
    final sliver = _sliver;
    if (sliver == null) return;
    for (
      var child = sliver.firstChild;
      child != null;
      child = sliver.childAfter(child)
    ) {
      final offset = sliver.childScrollOffset(child);
      if (offset == null) continue;
      if (_rowOf(child) case final row?) {
        yield (row.id, offset, offset + row.height);
      }
    }
  }

  static _RenderRow? _rowOf(RenderObject? row) {
    while (row != null && row is! _RenderRow) {
      row = row is RenderObjectWithChildMixin ? row.child : null;
    }
    return row as _RenderRow?;
  }

  RenderSliverMultiBoxAdaptor? get _sliver {
    if (_found?.attached ?? false) return _found;
    RenderSliverMultiBoxAdaptor? found;
    void look(RenderObject object) {
      if (found != null) return;
      object is RenderSliverMultiBoxAdaptor
          ? found = object
          : object.visitChildren(look);
    }

    context.notificationContext?.findRenderObject()?.visitChildren(look);
    return _found = found;
  }
}
