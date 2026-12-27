import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit_core/features/web_embed/web_embed_touches.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Sent up from a page as the person opens it, before it grows.
class PageOpenedNotification extends Notification {
  const PageOpenedNotification();
}

/// Sent up from a page when a tapped link of its own leads to a part of it that
/// stands at [globalTop], which only what scrolls around the page can show.
class PagePartNotification extends Notification {
  const PagePartNotification(this.globalTop);

  final double globalTop;
}

/// Whether a finger has just tapped a page, as the app saw it: a page can claim
/// one, but not make one.
final class PageTaps {
  Offset? _down;
  DateTime? _at;

  void down(PointerDownEvent event) => _down = event.position;

  void up(PointerUpEvent event) {
    final down = _down;
    if (down == null || (event.position - down).distance > kTouchSlop) return;
    _at = clock.now();
  }

  /// Whether there was one a moment ago. It counts once.
  bool take() {
    final at = _at;
    _at = null;
    return at != null &&
        clock.now().difference(at) < const Duration(seconds: 2);
  }
}

/// Shares the touches on a web view between its page and what scrolls around
/// it, a chat.
///
/// Neither platform's web view sees a touch before Flutter has decided whose it
/// is, so the page says ahead which [parts] of it have a use for a finger. What
/// it holds or can scroll itself is its own, as are sideways drags, a second
/// finger, a finger that rests (a text selection) and taps. Any other drag
/// scrolls the chat. With nothing to scroll around it, the page has them all.
///
/// What the page says is its own word, and it may fill the screen: so along the
/// sides of one that can, a drag up or down is the chat's whatever it says.
final class PageTouches {
  PageTouches(this._state, {bool Function()? fills}) : _fills = fills;

  final State _state;

  /// Whether the page fills a sheet or a screen, with no chat to scroll.
  final bool Function()? _fills;

  /// What the page said last.
  List<WebEmbedTouchPart> parts = const [];

  late final Set<Factory<OneSequenceGestureRecognizer>> recognizers = {
    Factory<OneSequenceGestureRecognizer>(() => _PageDragRecognizer(this)),
  };

  /// Has the page say so. It goes with [listen].
  static final script = UserScript(
    source: webEmbedTouchesScript,
    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    forMainFrameOnly: false,
    allowedOriginRules: const {'*'},
  );

  /// Reads what [script] says in [controller]'s new page.
  void listen(InAppWebViewController controller) {
    parts = const [];
    controller.addJavaScriptHandler(
      handlerName: kWebEmbedTouchesHandler,
      // Nothing to answer: the plugin sends the page what this returns.
      callback: (List<dynamic> arguments) {
        parts = webEmbedTouchParts(arguments.firstOrNull);
      },
    );
  }

  ScrollPosition? get _around => _state.mounted
      ? Scrollable.maybeOf(_state.context, axis: Axis.vertical)?.position
      : null;

  Iterable<WebEmbedTouchPart> _at(Offset point) => parts.where(
    (part) => Rect.fromLTWH(
      part.left,
      part.top,
      part.width,
      part.height,
    ).contains(point),
  );

  /// With the chat's own margin beside the page, a finger's width.
  static const double _side = 32;

  double get _window {
    final around = _around;
    return around != null && around.hasViewportDimension
        ? around.viewportDimension
        : double.infinity;
  }

  bool _atSide(Offset point) {
    final page = _state.context.size;
    return page != null &&
        page.height >= _window &&
        (point.dx < _side || point.dx > page.width - _side);
  }

  bool _holds(Offset point) {
    if (_around == null || (_fills?.call() ?? false)) return true;
    // A part as tall as the chat's viewport, such as a wrapper around the whole
    // page, could fill the screen and leave nowhere to scroll the chat past it.
    return !_atSide(point) &&
        _at(point).any((part) => part.holds && part.height < _window);
  }

  /// Whether a part under [point] has more to show where a finger that moves
  /// by [dy] scrolls it. At its end, the next drag is the chat's.
  bool _scrolls(Offset point, double dy) =>
      !_atSide(point) && _at(point).any((part) => dy < 0 ? part.down : part.up);
}

class _PageDragRecognizer extends HorizontalDragGestureRecognizer {
  _PageDragRecognizer(this._touches);

  /// Before the web view's own long press, which starts to count only then.
  static const _rest = Duration(milliseconds: 300);

  final PageTouches _touches;
  final _began = <int, Offset>{};
  Timer? _resting;

  void _take() {
    _resting?.cancel();
    resolve(GestureDisposition.accepted);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    // A platform view gives its recognizers none, and the chat's would take a
    // finger that moves slowly first, by Android's smaller slop.
    gestureSettings = MediaQuery.maybeGestureSettingsOf(
      _touches._state.context,
    );
    super.addAllowedPointer(event);
    _began[event.pointer] = event.localPosition;
    if (_began.length > 1 || _touches._holds(event.localPosition)) {
      _take();
    } else {
      _resting = Timer(_rest, _take);
    }
  }

  @override
  void handleEvent(PointerEvent event) {
    final from = _began[event.pointer];
    if (event is PointerMoveEvent && from != null) {
      final moved = event.localPosition - from;
      final slop = computeHitSlop(event.kind, gestureSettings);
      if (moved.distance > slop) _resting?.cancel();
      if (moved.dy.abs() > slop && _touches._scrolls(from, moved.dy)) {
        _take();
        // The platform view has won for its team, and this one is done.
        if (!_began.containsKey(event.pointer)) return;
      }
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _forget(event.pointer);
    }
    super.handleEvent(event);
  }

  @override
  void rejectGesture(int pointer) {
    _forget(pointer);
    super.rejectGesture(pointer);
  }

  void _forget(int pointer) {
    _began.remove(pointer);
    if (_began.isEmpty) _resting?.cancel();
  }

  @override
  void dispose() {
    _resting?.cancel();
    super.dispose();
  }
}
