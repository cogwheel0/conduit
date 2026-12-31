import 'dart:math' as math;
import 'dart:ui' show BoxHeightStyle, ClipOp;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// When the last word of a text comes in, for the parts it is drawn in: none
/// comes in before the one in front of it.
class FadingOrder {
  Duration _last = Duration.zero;
}

/// Lets the words its [child] gets while [enabled] come in one after the other,
/// as the Mac app does. That is painted over the finished text: nothing is laid
/// out or built for it.
class FadingWords extends SingleChildRenderObjectWidget {
  const FadingWords({
    required this.enabled,
    required this.isWanted,
    required this.isNew,
    required this.order,
    required super.child,
    super.key,
  });

  final bool enabled;

  /// Whether words may still be coming in once the text has ended: else those
  /// that are, are there at once.
  final bool isWanted;

  /// Whether the text it is built with is new as well.
  final bool isNew;
  final FadingOrder order;

  @override
  RenderFadingWords createRenderObject(BuildContext context) =>
      RenderFadingWords(enabled: enabled, isNew: isNew, order: order);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderFadingWords renderObject,
  ) {
    renderObject.enabled = enabled;
    if (!isWanted) renderObject.showAll();
  }
}

/// Around text that scrolls sideways or is clipped: what paints that cannot be
/// painted over from outside, so [FadingWords] around it is done here.
class FadingWordsSpot extends SingleChildRenderObjectWidget {
  const FadingWordsSpot({required super.child, super.key});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      RenderFadingWordsSpot();
}

/// A stretch of one paragraph's text that comes in from [starts] on.
class _Fading {
  _Fading(this.start, this.end, this.starts);

  final int start;
  int end;
  final Duration starts;
}

class RenderFadingWords extends RenderProxyBox {
  RenderFadingWords({
    required bool enabled,
    required bool isNew,
    required FadingOrder order,
  }) : _enabled = enabled,
       _order = order,
       _texts = isNew ? [] : null;

  final FadingOrder _order;

  static const _fade = Duration(milliseconds: 220);
  static const _stagger = Duration(milliseconds: 24);

  /// The text of each paragraph as laid out last; null before the first time.
  List<String>? _texts;
  List<RenderParagraph> _paragraphs = const [];
  final Map<int, List<_Fading>> _fading = {};
  bool _frameAsked = false;

  /// The time of the frame laid out or painted last.
  Duration _time = Duration.zero;

  bool _enabled;
  Duration? _disabled;

  set enabled(bool value) {
    if (value == _enabled) return;
    _enabled = value;
    // The last words can come in the frame that ends the text.
    _disabled = value ? null : _now;
  }

  /// Has all words there at once, also those the frame brings.
  void showAll() {
    if (_disabled != null) _disabled = _over;
    if (_fading.isEmpty) return;
    _repaint();
    _fading.clear();
  }

  static const _over = Duration(microseconds: -1);

  static Duration get _now => SchedulerBinding.instance.currentFrameTimeStamp;

  @visibleForTesting
  bool get isFading => _fading.isNotEmpty;

  @visibleForTesting
  int debugLengthOf(int paragraph) => _texts![paragraph].length;

  /// Whether words were painted as they come in, not only known to.
  @visibleForTesting
  bool debugPaintsFading = false;

  /// How strongly the text at [offset] of paragraph [paragraph] is drawn.
  @visibleForTesting
  double strengthAt(int paragraph, int offset) =>
      _fading[paragraph]
          ?.where((it) => it.start <= offset && offset < it.end)
          .map(_strength)
          .firstOrNull ??
      1;

  double _strength(_Fading it) => Curves.easeOut.transform(
    ((_time - it.starts).inMicroseconds / _fade.inMicroseconds).clamp(0, 1),
  );

  @override
  void performLayout() {
    super.performLayout();
    if (_enabled || _disabled != null) {
      _compare(fades: _enabled || _disabled == _now);
    }
  }

  void _compare({required bool fades}) {
    _time = _now;
    final paragraphs = <RenderParagraph>[];
    void visit(RenderObject object) {
      if (object is RenderParagraph) {
        // What stands inside its text is drawn with its place there.
        paragraphs.add(object);
      } else {
        object.visitChildren(visit);
      }
    }

    visitChildren(visit);
    final before = _texts;
    final texts = [
      for (final paragraph in paragraphs)
        paragraph.text.toPlainText(includeSemanticsLabels: false),
    ];
    _paragraphs = paragraphs;
    _texts = texts;
    if (before == null) return;
    for (final (index, text) in texts.indexed) {
      final old = index < before.length ? before[index] : '';
      if (text == old) continue;
      var same = 0;
      final most = math.min(old.length, text.length);
      while (same < most && old.codeUnitAt(same) == text.codeUnitAt(same)) {
        same++;
      }
      final fading = _fading[index] ??= [];
      // What is drawn anew from there on fades no longer as it did.
      for (final it in fading) {
        it.end = math.min(it.end, same);
      }
      fading.removeWhere((it) => it.end <= it.start);
      if (!fades || same == text.length) continue;
      final words = _wordsOf(text, same);
      final staggers = _stagger * (words.length - 1) <= _fade;
      // The end of a word comes in with its beginning.
      final begun = same > 0 && !_isFree(text, same - 1) && !_isFree(text, same)
          ? fading.where((it) => it.end == same).firstOrNull?.starts
          : null;
      for (final (place, (start, end)) in words.indexed) {
        var starts = _time + _stagger * (staggers ? place : 0);
        if (starts < _order._last) starts = _order._last;
        if (place == 0 && begun != null) starts = begun;
        if (starts > _order._last) _order._last = starts;
        fading.add(_Fading(start, end, starts));
      }
    }
    _fading.removeWhere((index, it) => it.isEmpty || index >= texts.length);
  }

  /// Whether what stands at [at] is a space, or a sign that is a word by itself.
  static bool _isFree(String text, int at) {
    final unit = text.codeUnitAt(at);
    return _isSpace(unit) || _isAlone(unit);
  }

  static bool _isSpace(int unit) =>
      unit == 0x20 || unit == 0x0A || unit == 0x09;

  static bool _isAlone(int unit) => unit >= 0x2E80 && unit < 0xD800;

  /// The words of [text] from [start] on, each with the space behind it. Where
  /// there are none between words, each character is one.
  static List<(int, int)> _wordsOf(String text, int start) {
    final words = <(int, int)>[];
    var from = start;
    var hasLetter = false;
    var free = false;
    for (var at = start; at < text.length; at++) {
      final unit = text.codeUnitAt(at);
      if (_isSpace(unit)) {
        free = true;
        continue;
      }
      final alone = _isAlone(unit);
      if (hasLetter && (free || alone)) {
        words.add((from, at));
        from = at;
      }
      hasLetter = true;
      free = alone;
    }
    if (from < text.length) words.add((from, text.length));
    return words;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child case final child?) paintOver(context, offset, this, child);
  }

  /// Paints [child], the only one of [spot], with its words as they are now.
  void paintOver(
    PaintingContext context,
    Offset offset,
    RenderBox spot,
    RenderBox child,
  ) {
    // Nothing to do, and maybe no frame to tell the time by.
    if (_fading.isEmpty) return context.paintChild(child, offset);
    _time = _now;
    final over = _time - _fade;
    _fading.removeWhere((_, it) {
      it.removeWhere((it) => it.starts <= over);
      return it.isEmpty;
    });
    if (_fading.isEmpty) return context.paintChild(child, offset);
    _askFrame();
    final boxes = child.needsCompositing
        ? const <(Rect, double)>[]
        : _boxesIn(spot, offset);
    if (boxes.isEmpty) return context.paintChild(child, offset);
    final all = boxes
        .map((it) => it.$1)
        .reduce((one, other) => one.expandToInclude(other))
        .inflate(1);
    debugPaintsFading = true;
    final canvas = context.canvas;
    canvas
      ..save()
      ..clipRect(all, clipOp: ClipOp.difference, doAntiAlias: false);
    context.paintChild(child, offset);
    canvas
      ..restore()
      ..save()
      ..clipRect(all, doAntiAlias: false)
      ..saveLayer(all, Paint());
    context.paintChild(child, offset);
    for (final (box, strength) in boxes) {
      canvas.drawRect(
        box,
        Paint()
          ..isAntiAlias = false
          ..blendMode = BlendMode.dstOut
          ..color = Color.fromRGBO(0, 0, 0, 1 - strength),
      );
    }
    canvas
      ..restore()
      ..restore();
  }

  /// The words coming in of the paragraphs whose nearest spot is [spot].
  List<(Rect, double)> _boxesIn(RenderBox spot, Offset offset) {
    final boxes = <(Rect, double)>[];
    for (final MapEntry(key: index, value: fading) in _fading.entries) {
      final paragraph = _paragraphs[index];
      if (!paragraph.attached ||
          !paragraph.hasSize ||
          !identical(_spotOf(paragraph), spot)) {
        continue;
      }
      final place = paragraph.getTransformTo(spot);
      for (final it in fading) {
        final strength = _strength(it);
        final selection = TextSelection(
          baseOffset: it.start,
          extentOffset: it.end,
        );
        for (final box in paragraph.getBoxesForSelection(
          selection,
          boxHeightStyle: BoxHeightStyle.max,
        )) {
          final rect = MatrixUtils.transformRect(place, box.toRect());
          if (!rect.isEmpty) boxes.add((rect.shift(offset), strength));
        }
      }
    }
    return boxes;
  }

  RenderObject _spotOf(RenderObject paragraph) {
    var above = paragraph.parent;
    while (above != null && above is! RenderFadingWordsSpot && above != this) {
      above = above.parent;
    }
    return above ?? this;
  }

  void _askFrame() {
    if (_frameAsked) return;
    _frameAsked = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _frameAsked = false;
      if (attached) _repaint();
    });
  }

  void _repaint() {
    markNeedsPaint();
    for (final index in _fading.keys) {
      final spot = _spotOf(_paragraphs[index]);
      if (spot.attached) spot.markNeedsPaint();
    }
  }
}

class RenderFadingWordsSpot extends RenderProxyBox {
  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null) return;
    var above = parent;
    while (above != null && above is! RenderFadingWords) {
      above = above.parent;
    }
    if (above is RenderFadingWords) {
      above.paintOver(context, offset, this, child);
    } else {
      context.paintChild(child, offset);
    }
  }
}
