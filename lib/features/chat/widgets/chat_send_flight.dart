import 'dart:math' as math;

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSendPlaceholderHandle;
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../shared/widgets/adaptive_toolbar_components.dart';
import 'painted_when.dart';

/// Carries the text of a message just sent from the composer into its bubble
/// in the transcript.
///
/// Sits above both the composer's [ChatSendFlightSource] and the bubbles'
/// [ChatSendFlightTarget]s. A flight starts only through [launch], which the
/// chat page calls for a send typed into its composer, with the id of the
/// user message that send created.
class ChatSendFlightScope extends StatefulWidget {
  const ChatSendFlightScope({
    super.key,
    required this.clipTop,
    this.currentMessageId,
    required this.child,
  });

  /// The id a message has now, for a server that replaces the ids minted
  /// for its messages while their turn runs.
  final String? Function(String id)? currentMessageId;

  /// How far below the scope's top edge the bars over the transcript end: the
  /// flying text never draws above it.
  final double clipTop;

  final Widget child;

  /// How long the spring takes to settle, near enough.
  static const double response = 0.42;

  /// A sent text taller than this share of the scope jumps into place.
  static const double maxHeightFraction = 0.45;

  static ChatSendFlightScopeState? _of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_ScopeMarker>()?.state;

  @override
  State<ChatSendFlightScope> createState() => ChatSendFlightScopeState();
}

class ChatSendFlightScopeState extends State<ChatSendFlightScope>
    with SingleTickerProviderStateMixin {
  static final SpringDescription _spring = SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: math
        .pow(2 * math.pi / ChatSendFlightScope.response, 2)
        .toDouble(),
    ratio: 1,
  );

  /// Frames a launched flight waits for its bubble to be built and shown
  /// before it gives up. A new chat's transcript is hidden while it settles.
  static const int _framesToWait = 30;

  // Made with the state: a ticker cannot be made once the page is leaving.
  late final AnimationController _progress;
  final OverlayPortalController _portal = OverlayPortalController(
    debugLabel: 'ChatSendFlight',
  );

  _ChatSendFlightSourceState? _source;
  final Map<String, List<_ChatSendFlightTargetState>> _targets = {};
  _Flight? _flight;

  @override
  void initState() {
    super.initState();
    _progress = AnimationController.unbounded(vsync: this)
      ..addStatusListener(_onStatus);
  }

  bool _copyPainted = false;

  /// Whether the last frame shows the copy.
  @visibleForTesting
  bool get showsCopy => _portal.isShowing && _copyPainted;

  /// Whether a flight is waiting for its bubble or flying.
  @visibleForTesting
  bool get isActive => _flight != null;

  /// Has the composer's text stand where it is, as Send is pressed, until its
  /// message shows ([launch]), its send ends without one, or something new is
  /// typed there. The field may be emptied under it.
  void lift() {
    if (!mounted) return;
    _end();
    final media = context.getInheritedWidgetOfExactType<MediaQuery>()?.data;
    final source = _source;
    final box = _laidOut(source?._box);
    if (source == null || box == null) return;
    // The field may already hold a newer draft than the one that was sent.
    if (source.widget.controller.text != source.widget.sent.text) return;
    final from = _TextSnapshot.capture(box);
    if (from == null) return;
    final scopeBox = _laidOut(context.findRenderObject() as RenderBox?);
    if (scopeBox == null) {
      from.dispose();
      return;
    }
    final flight = _Flight(
      still:
          (media?.disableAnimations ?? false) ||
          from.bounds.height >
              scopeBox.size.height * ChatSendFlightScope.maxHeightFraction,
      source: source,
      sentText: source.widget.controller.text,
      from: from,
      fromTransform: box.getTransformTo(null),
    );
    _flight = flight;
    source._setHidden(flight.sentText);
    _portal.show();
  }

  /// Starts the text that stands ([lift]), or else the composer's while it still
  /// is the draft that was sent, toward the bubble of [messageId], when it
  /// shows within half a second. Never waits: it returns at once, and a
  /// flight it cannot make is skipped.
  void launch(String messageId) {
    if (!mounted) return;
    if (_flight?.messageId == messageId) return;
    if (_flight?.messageId != null || _flight == null) lift();
    final flight = _flight;
    if (flight == null) return;
    flight.messageId = messageId;
    final waiting = _targets[messageId];
    if (waiting != null && waiting.isNotEmpty) {
      _land(flight, waiting.last);
    } else {
      _awaitTarget(flight, _framesToWait);
    }
  }

  void _awaitTarget(_Flight flight, int frames) {
    SchedulerBinding.instance
      ..addPostFrameCallback((_) {
        if (!identical(_flight, flight) || flight.target != null) return;
        if (frames <= 1) return _end();
        _awaitTarget(flight, frames - 1);
      })
      ..ensureVisualUpdate();
  }

  /// Whether [messageId] names the message [flight] goes to, by the id it
  /// was sent with or the one its server gave it since.
  bool _goesTo(_Flight flight, String messageId) =>
      flight.messageId == messageId ||
      flight.messageId != null &&
          widget.currentMessageId?.call(flight.messageId!) == messageId;

  void _attachTarget(_ChatSendFlightTargetState target) {
    final id = target.widget.messageId;
    (_targets[id] ??= []).add(target);
    final flight = _flight;
    if (flight == null || !_goesTo(flight, id)) return;
    if (flight.target == null) return _land(flight, target);
    // The bubble built anew, also under a new id: before its first paint, and
    // before the old one goes, which is only after this frame's.
    flight.target = target;
    target._setHidden(true);
  }

  void _detachTarget(_ChatSendFlightTargetState target, String messageId) {
    final list = _targets[messageId];
    list?.remove(target);
    if (list != null && list.isEmpty) _targets.remove(messageId);
    final flight = _flight;
    if (flight == null || !identical(flight.target, target)) return;
    // The same bubble, now under its message's new id.
    if (target.widget.messageId != messageId &&
        _goesTo(flight, target.widget.messageId)) {
      return;
    }
    target._setHidden(false);
    final next = list?.lastOrNull;
    if (next == null) return _end();
    flight.target = next;
  }

  /// Hides the bubble's text before its first paint, so it never shows
  /// beside the field's, and takes off once the bubble is laid out.
  void _land(_Flight flight, _ChatSendFlightTargetState target) {
    if (flight.still) return _end();
    flight.target = target;
    target._setHidden(true);
    SchedulerBinding.instance
      ..addPostFrameCallback((_) => _takeOff(flight))
      ..ensureVisualUpdate();
  }

  void _takeOff(_Flight flight) {
    if (!mounted || !identical(_flight, flight) || flight.started) return;
    final targetBox = _laidOut(flight.target?._box);
    final scopeBox = _laidOut(context.findRenderObject() as RenderBox?);
    final to = targetBox == null ? null : _TextSnapshot.capture(targetBox);
    if (targetBox != null && !isPainted(targetBox) && flight.framesLeft > 0) {
      to?.dispose();
      flight.framesLeft--;
      SchedulerBinding.instance
        ..addPostFrameCallback((_) => _takeOff(flight))
        ..ensureVisualUpdate();
      return;
    }
    if (targetBox == null ||
        scopeBox == null ||
        to == null ||
        !isPainted(targetBox) ||
        targetBox.size.height >
            scopeBox.size.height * ChatSendFlightScope.maxHeightFraction) {
      to?.dispose();
      return _end();
    }
    flight
      ..to = to
      ..started = true;
    flight.source._syncHidden();
    _progress
      ..value = 0
      ..animateWith(SpringSimulation(_spring, 0, 1, 0));
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) _end(arrived: true);
  }

  /// Ends the flight now, wherever it is: the bubble's text shows again and
  /// the copy goes with the next frame. The field's shows again too, unless
  /// the text [arrived] in its bubble: then it stays hidden until its send
  /// ends or the field changes.
  void _end({bool arrived = false}) {
    final flight = _flight;
    if (flight == null) return;
    _flight = null;
    _progress.stop();
    for (final target in [
      for (final MapEntry(:key, :value) in _targets.entries)
        if (_goesTo(flight, key)) ...value,
      ?flight.target,
    ]) {
      target._setHidden(false);
    }
    if (arrived) {
      flight.source._hold();
    } else {
      flight.source._setHidden(null);
    }
    _whenBuildable(() {
      if (mounted && _flight == null && _portal.isShowing) _portal.hide();
    });
    // The copy may still paint in this frame; its painters go after it.
    SchedulerBinding.instance.addPostFrameCallback((_) => flight.dispose());
  }

  /// New words are in the field where the old ones still stand: these go.
  void _typedOver(_ChatSendFlightSourceState source) {
    if (_standsAt(source)) _end();
  }

  /// The send of the text that stands ended without a message.
  void _drop() {
    if (_flight case final flight? when flight.messageId == null) _end();
  }

  bool _standsAt(_ChatSendFlightSourceState source) {
    final flight = _flight;
    return flight != null && !flight.started && flight.source == source;
  }

  /// The field is built anew as its box changes shape, which it does when the words
  /// of several lines go: the text that stands there stays that field's.
  void _attachSource(_ChatSendFlightSourceState source) {
    final before = _source;
    _source = source;
    final flight = _flight;
    if (flight == null || before == null || flight.source != before) return;
    flight.source = source;
    source._setHidden(flight.sentText);
  }

  void _detachSource(_ChatSendFlightSourceState source) {
    if (!identical(_source, source)) return;
    _source = null;
    if (_flight?.source == source) _end();
  }

  bool _onScrollStart(ScrollStartNotification notification) {
    // The bubble shows the text as a landing would.
    if (notification.dragDetails != null) _end(arrived: true);
    return false;
  }

  @override
  void dispose() {
    final flight = _flight;
    _flight = null;
    flight?.dispose();
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _ScopeMarker(
      state: this,
      child: NotificationListener<ScrollStartNotification>(
        onNotification: _onScrollStart,
        child: OverlayPortal(
          controller: _portal,
          overlayChildBuilder: _buildCopy,
          child: widget.child,
        ),
      ),
    );
  }

  Widget _buildCopy(BuildContext context) {
    return ExcludeSemantics(
      child: IgnorePointer(
        child: _FlightCopy(
          scope: this,
          direction: Directionality.maybeOf(context) ?? TextDirection.ltr,
        ),
      ),
    );
  }
}

class _ScopeMarker extends InheritedWidget {
  const _ScopeMarker({required this.state, required super.child});

  final ChatSendFlightScopeState state;

  @override
  bool updateShouldNotify(_ScopeMarker oldWidget) =>
      !identical(state, oldWidget.state);
}

/// Runs [callback] now, or, while the tree is built or torn down, as the next
/// frame begins, when widgets may change again.
void _whenBuildable(VoidCallback callback) {
  final binding = SchedulerBinding.instance;
  if (binding.schedulerPhase != SchedulerPhase.persistentCallbacks) {
    return callback();
  }
  binding.scheduleFrameCallback((_) => callback());
}

RenderBox? _laidOut(RenderBox? box) =>
    box != null && box.attached && box.hasSize ? box : null;

class _Flight {
  _Flight({
    required this.still,
    required this.source,
    required this.sentText,
    required this.from,
    required this.fromTransform,
  });

  /// Whether the text stands until its bubble is there, and doesn't fly: with Reduce
  /// Motion, and when it is long.
  final bool still;

  /// Null until the message has one.
  String? messageId;
  _ChatSendFlightSourceState source;
  final String sentText;
  final _TextSnapshot from;
  final Matrix4 fromTransform;
  _ChatSendFlightTargetState? target;
  _TextSnapshot? to;

  /// Where the bubble's text was as the copy was last painted.
  ({Matrix4 transform, double viewportTop})? goal;
  bool started = false;
  int framesLeft = ChatSendFlightScopeState._framesToWait;

  void dispose() {
    from.dispose();
    to?.dispose();
    to = null;
  }
}

/// The chat page's end of a flight: the scope over the page, and the launch
/// for a send typed into its composer.
class ChatPageSendFlight {
  final _scope = GlobalKey<ChatSendFlightScopeState>();

  /// [onPrepared], after a send typed into the composer showed its message:
  /// the text flies there.
  void Function(ChatSendPlaceholderHandle) launching(
    void Function(ChatSendPlaceholderHandle) onPrepared,
  ) => (handle) {
    if (handle.userMessageId case final id?) launch(id);
    onPrepared(handle);
  };

  void launch(String userMessageId) =>
      _scope.currentState?.launch(userMessageId);

  /// [page] under the scope, clipped below the bars over the transcript.
  Widget scope(
    BuildContext context,
    Widget page, {
    String? Function(String id)? currentMessageId,
  }) => ChatSendFlightScope(
    key: _scope,
    clipTop:
        MediaQuery.paddingOf(context).top +
        conduitAdaptiveToolbarHeightOf(context),
    currentMessageId: currentMessageId,
    child: page,
  );
}

/// What the composer's field showed when its draft was sent. The text sent
/// to a backend can differ from it, as a mention does.
class ChatSendFlightDraft {
  String? text;
  VoidCallback? _onSettle;
  VoidCallback? _onLift;

  /// Send was pressed: what the field shows stands there on, though it is emptied.
  void lift(String text) {
    this.text = text;
    _onLift?.call();
  }

  /// The send ended, whether it was taken, refused or failed: a field that
  /// still holds its text shows it again.
  void settle() {
    text = null;
    _onSettle?.call();
  }

  /// The composer's text [field] over [controller], as the source of the
  /// drafts this records.
  Widget source(TextEditingController controller, Widget field) =>
      ChatSendFlightSource(controller: controller, sent: this, child: field);
}

/// The composer's text field, whose text a flight takes off from.
class ChatSendFlightSource extends StatefulWidget {
  const ChatSendFlightSource({
    super.key,
    required this.controller,
    required this.sent,
    required this.child,
  });

  /// The draft the composer last sent, as the field showed it.
  final ChatSendFlightDraft sent;

  /// The field's controller: the field stays hidden only while it still
  /// holds the text that flies.
  final TextEditingController controller;
  final Widget child;

  @override
  State<ChatSendFlightSource> createState() => _ChatSendFlightSourceState();
}

class _ChatSendFlightSourceState extends State<ChatSendFlightSource> {
  ChatSendFlightScopeState? _scope;
  _RenderHideable? _box;
  String? _hiddenWhile;

  /// The text arrived in its bubble before its send ended.
  bool _holding = false;

  @override
  void initState() {
    super.initState();
    widget.sent
      .._onSettle = _release
      .._onLift = _lift;
  }

  void _lift() => _scope?.lift();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = ChatSendFlightScope._of(context);
    if (identical(scope, _scope)) return;
    _scope?._detachSource(this);
    _scope = scope?.._attachSource(this);
  }

  @override
  void didUpdateWidget(ChatSendFlightSource oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.sent, widget.sent)) {
      if (oldWidget.sent._onSettle == _release) {
        oldWidget.sent
          .._onSettle = null
          .._onLift = null;
      }
      widget.sent
        .._onSettle = _release
        .._onLift = _lift;
      _release();
    }
    if (identical(oldWidget.controller, widget.controller)) return;
    if (_hiddenWhile != null) {
      oldWidget.controller.removeListener(_onChanged);
      widget.controller.addListener(_onChanged);
      _onChanged();
    }
  }

  /// Hides the field's text while it is [text]; null shows it again.
  void _setHidden(String? text) {
    if (!mounted) return;
    if (_hiddenWhile == null && text != null) {
      widget.controller.addListener(_onChanged);
    } else if (_hiddenWhile != null && text == null) {
      widget.controller.removeListener(_onChanged);
    }
    _hiddenWhile = text;
    _holding = false;
    _syncHidden();
  }

  /// Keeps the text that arrived hidden while its send runs on.
  void _hold() {
    if (_hiddenWhile == null) return;
    if (widget.sent.text == null) return _setHidden(null);
    _holding = true;
    _syncHidden();
  }

  void _release() {
    _scope?._drop();
    if (_holding) _setHidden(null);
  }

  // Any change once the text arrived gives the field back for good.
  void _onChanged() {
    _holding ? _setHidden(null) : _syncHidden();
    final text = widget.controller.text;
    if (text.isNotEmpty && text != _hiddenWhile) _scope?._typedOver(this);
  }

  // Emptied, the field would draw its hint through the words that stand there.
  void _syncHidden() => _box?.hidden = _hides;

  bool get _hides {
    final hidden = _hiddenWhile;
    final text = widget.controller.text;
    return hidden != null &&
        (text == hidden ||
            text.isEmpty && (_scope?._standsAt(this) ?? false));
  }

  @override
  void dispose() {
    if (_hiddenWhile != null) widget.controller.removeListener(_onChanged);
    if (widget.sent._onSettle == _release) {
      widget.sent
        .._onSettle = null
        .._onLift = null;
    }
    _hiddenWhile = null;
    _box = null;
    _scope?._detachSource(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _Hideable(
    onRenderObject: (box) => _box = box,
    hidden: _box?.hidden ?? _hides,
    // A touch on the field gives its text back even when it moves no caret.
    child: Listener(onPointerDown: (_) => _release(), child: widget.child),
  );
}

/// The text of a sent message in its bubble, which a flight lands on.
///
/// While text flies into it, it is laid out as ever and only not painted, so
/// the transcript keeps its place and screen readers keep the message.
class ChatSendFlightTarget extends StatefulWidget {
  const ChatSendFlightTarget({
    super.key,
    required this.messageId,
    required this.child,
  });

  final String messageId;
  final Widget child;

  @override
  State<ChatSendFlightTarget> createState() => _ChatSendFlightTargetState();
}

class _ChatSendFlightTargetState extends State<ChatSendFlightTarget> {
  ChatSendFlightScopeState? _scope;
  _RenderHideable? _box;
  bool _hidden = false;

  @override
  void initState() {
    super.initState();
    _scope = ChatSendFlightScope._of(context);
    _scope?._attachTarget(this);
  }

  @override
  void didUpdateWidget(ChatSendFlightTarget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.messageId == widget.messageId) return;
    _scope?._detachTarget(this, oldWidget.messageId);
    _scope?._attachTarget(this);
  }

  void _setHidden(bool hidden) {
    _hidden = hidden;
    _box?.hidden = hidden;
  }

  @override
  void dispose() {
    // Its render object went first.
    _box = null;
    _scope?._detachTarget(this, widget.messageId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _Hideable(
    onRenderObject: (box) => _box = box,
    hidden: _hidden,
    child: widget.child,
  );
}

class _Hideable extends SingleChildRenderObjectWidget {
  const _Hideable({
    required this.onRenderObject,
    required this.hidden,
    required super.child,
  });

  final ValueSetter<_RenderHideable> onRenderObject;
  final bool hidden;

  @override
  _RenderHideable createRenderObject(BuildContext context) {
    final box = _RenderHideable(hidden);
    onRenderObject(box);
    return box;
  }

  @override
  void updateRenderObject(BuildContext context, _RenderHideable renderObject) {
    renderObject.hidden = hidden;
    onRenderObject(renderObject);
  }
}

/// Laid out, hit tested and read by screen readers as ever; only not painted
/// while [hidden].
class _RenderHideable extends RenderProxyBox {
  _RenderHideable(this._hidden);

  bool get hidden => _hidden;
  bool _hidden;
  set hidden(bool value) {
    if (value == _hidden) return;
    _hidden = value;
    markNeedsPaint();
  }

  /// What the last paint did, which is what the screen shows.
  bool _painted = false;

  @override
  bool paintsChild(RenderObject child) => _painted;

  @override
  void paint(PaintingContext context, Offset offset) {
    _painted = !_hidden;
    if (_painted) super.paint(context, offset);
  }
}

class _FlightCopy extends LeafRenderObjectWidget {
  const _FlightCopy({required this.scope, required this.direction});

  final ChatSendFlightScopeState scope;
  final TextDirection direction;

  @override
  _RenderFlightCopy createRenderObject(BuildContext context) =>
      _RenderFlightCopy(scope, direction);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderFlightCopy renderObject,
  ) {
    renderObject.direction = direction;
  }
}

/// Paints the flying text, and repaints only itself as the spring moves.
class _RenderFlightCopy extends RenderBox {
  _RenderFlightCopy(this.scope, this.direction);

  final ChatSendFlightScopeState scope;
  TextDirection direction;

  @override
  bool get isRepaintBoundary => true;

  @override
  bool get sizedByParent => true;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    scope._progress.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    scope._progress.removeListener(markNeedsPaint);
    super.detach();
  }

  @override
  bool hitTestSelf(Offset position) => false;

  Offset _anchor(Rect rect) =>
      direction == TextDirection.rtl ? rect.topRight : rect.topLeft;

  @override
  void paint(PaintingContext context, Offset offset) {
    scope._copyPainted = _paintCopy(context, offset);
  }

  bool _paintCopy(PaintingContext context, Offset offset) {
    final flight = scope._flight;
    if (flight == null) return false;
    final to = flight.to;
    if (to == null) {
      final toLocal = Matrix4.tryInvert(getTransformTo(null));
      if (toLocal == null) return false;
      final canvas = context.canvas
        ..save()
        ..translate(offset.dx, offset.dy)
        ..transform(toLocal.storage);
      _paintSnapshot(canvas, flight.from, flight.fromTransform, Offset.zero, 1);
      canvas.restore();
      return true;
    }
    final targetBox = _laidOut(flight.target?._box);
    final scopeBox = _laidOut(scope.context.findRenderObject() as RenderBox?);
    if (scopeBox == null) return false;
    final t = scope._progress.value;
    // Followed live: the bubble moves as its turn is pinned to the top.
    final goal = targetBox == null
        ? flight.goal
        : (
            transform: targetBox.getTransformTo(null),
            viewportTop: _viewportTop(targetBox),
          );
    if (goal == null) return false;
    flight.goal = goal;
    final toTransform = goal.transform;
    final fromAnchor = MatrixUtils.transformPoint(
      flight.fromTransform,
      _anchor(flight.from.bounds),
    );
    final toAnchor = MatrixUtils.transformPoint(
      toTransform,
      _anchor(to.bounds),
    );
    final at = Offset.lerp(fromAnchor, toAnchor, t)!;
    final fade = ((t - 0.15) / 0.6).clamp(0.0, 1.0);

    final toLocal = Matrix4.tryInvert(getTransformTo(null));
    if (toLocal == null) return false;
    var clip = MatrixUtils.transformRect(
      scopeBox.getTransformTo(null),
      Offset.zero & scopeBox.size,
    );
    clip = Rect.fromLTRB(
      clip.left,
      math.max(clip.top + scope.widget.clipTop, goal.viewportTop),
      clip.right,
      clip.bottom,
    );

    final canvas = context.canvas
      ..save()
      ..translate(offset.dx, offset.dy)
      ..transform(toLocal.storage)
      ..clipRect(clip);
    _paintSnapshot(
      canvas,
      flight.from,
      flight.fromTransform,
      at - fromAnchor,
      1 - fade,
    );
    _paintSnapshot(canvas, to, toTransform, at - toAnchor, fade);
    canvas.restore();
    return true;
  }

  static double _viewportTop(RenderBox box) {
    for (var node = box.parent; node != null; node = node.parent) {
      if (node is RenderAbstractViewport && node is RenderBox) {
        final viewport = node as RenderBox;
        return MatrixUtils.transformPoint(
          viewport.getTransformTo(null),
          Offset.zero,
        ).dy;
      }
    }
    return double.negativeInfinity;
  }

  static void _paintSnapshot(
    Canvas canvas,
    _TextSnapshot snapshot,
    Matrix4 transform,
    Offset shift,
    double opacity,
  ) {
    if (opacity <= 0) return;
    canvas
      ..save()
      ..translate(shift.dx, shift.dy)
      ..transform(transform.storage);
    if (opacity < 1) {
      canvas.saveLayer(
        snapshot.bounds,
        Paint()..color = Color.fromRGBO(0, 0, 0, opacity),
      );
    }
    snapshot.paint(canvas);
    if (opacity < 1) canvas.restore();
    canvas.restore();
  }
}

/// The text below a box as it was laid out, to paint after it changed or
/// while it is hidden: an editor's text when there is one, else every
/// paragraph's.
class _TextSnapshot {
  _TextSnapshot._(this._paragraphs, this.bounds);

  /// The text below [root], in its coordinates; null when there is none, or
  /// when it holds inline widgets, which cannot be painted apart.
  static _TextSnapshot? capture(RenderBox root) {
    final editables = <RenderEditable>[];
    final paragraphs = <RenderParagraph>[];
    void visit(RenderObject node) {
      if (node is RenderEditable) {
        if (!node.obscureText) editables.add(node);
        return;
      }
      if (node is RenderParagraph) paragraphs.add(node);
      node.visitChildren(visit);
    }

    root.visitChildren(visit);
    final taken = <_Paragraph>[];
    var complete = true;
    if (editables.isNotEmpty) {
      for (final editable in editables) {
        final paragraph = _Paragraph.ofEditable(editable, root);
        if (paragraph == null) complete = false;
        if (paragraph != null) taken.add(paragraph);
      }
    } else {
      for (final render in paragraphs) {
        final paragraph = _Paragraph.ofParagraph(render, root);
        if (paragraph == null) complete = false;
        if (paragraph != null) taken.add(paragraph);
      }
    }
    if (taken.isEmpty || !complete) {
      for (final paragraph in taken) {
        paragraph.painter.dispose();
      }
      return null;
    }
    var bounds = taken.first.bounds;
    for (final paragraph in taken.skip(1)) {
      bounds = bounds.expandToInclude(paragraph.bounds);
    }
    return _TextSnapshot._(taken, bounds);
  }

  final List<_Paragraph> _paragraphs;

  /// Where the text shows, in the coordinates it was taken in.
  final Rect bounds;

  void paint(Canvas canvas) {
    for (final paragraph in _paragraphs) {
      paragraph.paint(canvas);
    }
  }

  void dispose() {
    for (final paragraph in _paragraphs) {
      paragraph.painter.dispose();
    }
  }
}

class _Paragraph {
  _Paragraph._(this.painter, this.transform, this.visible, this.bounds);

  /// Lays [text] out again as [render] did and places it where [render]
  /// painted it, in [root]'s coordinates. Null for empty text, text that
  /// holds inline widgets, or text that does not show.
  static _Paragraph? _of(
    RenderBox render,
    RenderBox root, {
    required InlineSpan? text,
    required TextPainter Function(InlineSpan text) painterFor,
    required double minWidth,
    required double maxWidth,
    required List<TextBox> Function(TextSelection selection) boxesFor,
  }) {
    if (text == null || !render.hasSize || _hasPlaceholder(text)) return null;
    final length = text.toPlainText().length;
    if (length == 0) return null;
    final all = TextSelection(baseOffset: 0, extentOffset: length);
    final boxes = boxesFor(all);
    if (boxes.isEmpty) return null;
    final painter = painterFor(text)
      ..layout(minWidth: minWidth, maxWidth: maxWidth);
    final own = painter.getBoxesForSelection(all);
    final visible = Offset.zero & render.size;
    var shown = Rect.zero;
    for (final box in boxes) {
      final rect = box.toRect().intersect(visible);
      if (rect.isEmpty) continue;
      shown = shown.isEmpty ? rect : shown.expandToInclude(rect);
    }
    if (own.isEmpty || shown.isEmpty) {
      painter.dispose();
      return null;
    }
    final toRoot = render.getTransformTo(root);
    final shift = boxes.first.toRect().topLeft - own.first.toRect().topLeft;
    return _Paragraph._(
      painter,
      toRoot.clone()..translateByDouble(shift.dx, shift.dy, 0, 1),
      visible.shift(-shift),
      MatrixUtils.transformRect(toRoot, shown),
    );
  }

  static bool _hasPlaceholder(InlineSpan text) {
    var found = false;
    text.visitChildren((span) {
      if (span is PlaceholderSpan) found = true;
      return !found;
    });
    return found;
  }

  static _Paragraph? ofEditable(RenderEditable editable, RenderBox root) {
    final multiline = editable.maxLines != 1;
    // RenderEditable keeps room at the end of each line for the caret.
    final width = multiline && editable.hasSize
        ? math.max(0.0, editable.size.width - 1 - editable.cursorWidth)
        : double.infinity;
    return _of(
      editable,
      root,
      text: editable.text,
      painterFor: (text) => TextPainter(
        text: text,
        textAlign: editable.textAlign,
        textDirection: editable.textDirection,
        textScaler: editable.textScaler,
        locale: editable.locale,
        strutStyle: editable.strutStyle,
        textWidthBasis: editable.textWidthBasis,
        textHeightBehavior: editable.textHeightBehavior,
      ),
      minWidth: 0,
      maxWidth: width,
      boxesFor: editable.getBoxesForSelection,
    );
  }

  static _Paragraph? ofParagraph(RenderParagraph paragraph, RenderBox root) {
    if (!paragraph.hasSize) return null;
    final constraints = paragraph.constraints;
    final wraps =
        paragraph.softWrap || paragraph.overflow == TextOverflow.ellipsis;
    return _of(
      paragraph,
      root,
      text: paragraph.text,
      painterFor: (text) => TextPainter(
        text: text,
        textAlign: paragraph.textAlign,
        textDirection: paragraph.textDirection,
        textScaler: paragraph.textScaler,
        maxLines: paragraph.maxLines,
        ellipsis: paragraph.overflow == TextOverflow.ellipsis ? '…' : null,
        locale: paragraph.locale,
        strutStyle: paragraph.strutStyle,
        textWidthBasis: paragraph.textWidthBasis,
        textHeightBehavior: paragraph.textHeightBehavior,
      ),
      minWidth: constraints.minWidth,
      maxWidth: wraps ? constraints.maxWidth : double.infinity,
      boxesFor: paragraph.getBoxesForSelection,
    );
  }

  final TextPainter painter;

  /// From the painter's coordinates to the snapshot's.
  final Matrix4 transform;

  /// Where the text showed, in the painter's coordinates.
  final Rect visible;

  /// Where the text showed, in the snapshot's coordinates.
  final Rect bounds;

  void paint(Canvas canvas) {
    canvas
      ..save()
      ..transform(transform.storage)
      ..clipRect(visible);
    painter.paint(canvas, Offset.zero);
    canvas.restore();
  }
}
