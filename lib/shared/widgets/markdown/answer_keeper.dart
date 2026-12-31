import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// What of an answer is still to be laid out: text prepared off the frame, or
/// blocks shown over several. Whoever has such work says so while it builds.
class AnswerKeeper extends ChangeNotifier {
  AnswerKeeper() {
    _Fingers.instance;
  }

  final Set<Object> _preparing = {};
  final Set<Object> _textless = {};
  final Set<Object> _making = {};
  final Set<Object> _made = {};
  final Set<_FormulaInTheMakingState> _givenUp = {};
  final Set<_DrawnFormulaState> _waiting = {};
  bool _disposed = false;

  /// Whether a formula the engine is drawing counts as still to come: for an
  /// answer written on screen, whose end can wait for it.
  bool awaitsFormulas = false;

  /// Whether a formula is drawn without waiting for the others: while the
  /// answer is being written. After that all of them come in one frame, with
  /// the buttons if those still wait.
  bool drawsAtOnce = false;

  /// Whether the answer's row has been drawn once: a text that comes now is new,
  /// one that came with the row was there before.
  bool isOnScreen = false;

  bool get isWhole => _preparing.isEmpty;

  /// Whether none of its texts is still to be read: a place in it can be found.
  bool get hasText => _textless.isEmpty;

  /// Told once [hasText] is true again.
  VoidCallback? onText;

  void preparing(Object part, {bool hasText = true}) {
    _preparing.add(part);
    if (hasText) {
      _textThere(part);
    } else {
      _textless.add(part);
    }
  }

  void _textThere(Object part) {
    if (_textless.remove(part) && _textless.isEmpty) _afterBuild(_tellText);
  }

  /// Tells the listeners once nothing is left: the frame to come shows it all.
  void prepared(Object part) {
    _textThere(part);
    if (_preparing.remove(part) && _preparing.isEmpty) _tellNextFrame();
  }

  /// The answer waits for no formula any longer.
  void stopAwaitingFormulas() {
    awaitsFormulas = false;
    if (isWhole) return;
    _preparing
      ..removeAll(_making)
      ..removeAll(_made);
    _made.clear();
    if (isWhole) _tellNextFrame();
  }

  void _formulaStarts(Object formula) {
    _making.add(formula);
    if (awaitsFormulas) preparing(formula);
  }

  /// The engine never started for the formulas under [text], and no try is
  /// left: they stay as their source, and nothing waits for them.
  void engineGivenUp(BuildContext text) {
    for (final formula in _under(text, _making.whereType())) {
      _givenUp.add(formula);
      _formulaDone(formula);
    }
  }

  /// The engine runs after all: the formulas under [text] come in one frame, as
  /// those of any answer. The buttons don't wait for them again.
  void engineRuns(BuildContext text) {
    for (final formula in _under(text, _givenUp)) {
      _givenUp.remove(formula);
      _making.add(formula);
    }
  }

  static List<_FormulaInTheMakingState> _under(
    BuildContext text,
    Iterable<_FormulaInTheMakingState> formulas,
  ) => formulas.where((formula) {
    var isUnder = false;
    formula.context.visitAncestorElements((above) {
      isUnder = identical(above, text);
      return !isUnder;
    });
    return isUnder;
  }).toList();

  void _formulaDone(Object formula) {
    if (!_making.remove(formula)) return;
    if (_preparing.contains(formula)) _made.add(formula);
    if (_making.isEmpty || drawsAtOnce) _drawSoon();
  }

  bool _drawScheduled = false;

  void _drawSoon() {
    if (_drawScheduled || _disposed) return;
    _drawScheduled = true;
    SchedulerBinding.instance
      ..addPostFrameCallback((_) {
        _drawScheduled = false;
        _draw();
      })
      ..scheduleFrame();
  }

  /// Draws what waits, all of it in one frame, but not under a finger or as the
  /// page moves.
  void _draw() {
    if (_disposed || (_making.isNotEmpty && !drawsAtOnce)) return;
    if (_waiting.isEmpty) return _allDrawn();
    final fingers = _Fingers.instance;
    if (fingers.anyDown) {
      fingers.onceUp(_drawSoon);
      return;
    }
    final formulas = _waiting.toList();
    final moving = Scrollable.maybeOf(
      formulas.first.context,
      axis: Axis.vertical,
    )?.position.isScrollingNotifier;
    if (moving != null && moving.value) {
      void rests() {
        moving.removeListener(rests);
        _drawSoon();
      }

      moving.addListener(rests);
      return;
    }
    _waiting.clear();
    for (final formula in formulas) {
      formula.draw();
    }
    _allDrawn();
  }

  void _allDrawn() {
    if (_made.isEmpty) return;
    _preparing.removeAll(_made);
    _made.clear();
    if (isWhole) _tellNextFrame();
  }

  void _tellNextFrame() => _afterBuild(_tellWhole);

  static void _afterBuild(VoidCallback tell) {
    final scheduler = SchedulerBinding.instance;
    if (scheduler.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      scheduler.addPostFrameCallback((_) => tell());
    } else {
      tell();
    }
  }

  void _tellText() {
    if (!_disposed && hasText) onText?.call();
  }

  void _tellWhole() {
    if (!_disposed && isWhole) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// An answer's buttons, or their [room] until all above them is laid out. It
/// stands below the text and is built with it, so after the text said what it
/// lacks.
class AnswerButtons extends StatefulWidget {
  const AnswerButtons({
    required this.keeper,
    required this.room,
    required this.child,
    super.key,
  });

  final AnswerKeeper keeper;
  final Widget room;
  final Widget child;

  @override
  State<AnswerButtons> createState() => _AnswerButtonsState();
}

class _AnswerButtonsState extends State<AnswerButtons> {
  /// Buttons on screen stay, whatever the answer still gets.
  bool _shown = false;

  @override
  Widget build(BuildContext context) =>
      (_shown |= widget.keeper.isWhole) ? widget.child : widget.room;
}

/// Gives the formulas under it their answer's [keeper].
class AnswerKeeperScope extends InheritedWidget {
  const AnswerKeeperScope({
    required this.keeper,
    required super.child,
    super.key,
  });

  final AnswerKeeper keeper;

  static AnswerKeeper? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AnswerKeeperScope>()?.keeper;

  @override
  bool updateShouldNotify(AnswerKeeperScope oldWidget) =>
      !identical(keeper, oldWidget.keeper);
}

/// Around a formula the engine is still to draw, from where it is placed: a
/// formula in a block is itself built only as it is laid out, after the
/// answer's buttons.
class FormulaInTheMaking extends StatefulWidget {
  const FormulaInTheMaking({
    required this.isDrawn,
    required this.child,
    super.key,
  });

  /// Whether the engine has drawn it already, as it is placed.
  final bool isDrawn;
  final Widget child;

  /// The formula around [context] is drawn, or never will be.
  static void done(BuildContext context) =>
      context.findAncestorStateOfType<_FormulaInTheMakingState>()?._done();

  @override
  State<FormulaInTheMaking> createState() => _FormulaInTheMakingState();
}

class _FormulaInTheMakingState extends State<FormulaInTheMaking> {
  AnswerKeeper? _keeper;

  /// Whether the drawing has been on screen, or is from the start: whatever
  /// builds it anew then draws it at once.
  late bool _wasDrawn;
  late bool _isDone;

  @override
  void initState() {
    super.initState();
    _wasDrawn = _isDone = widget.isDrawn;
  }

  void _done() {
    if (_isDone) return;
    _isDone = true;
    _keeper?._formulaDone(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final keeper = AnswerKeeperScope.maybeOf(context);
    if (_isDone || identical(keeper, _keeper)) return;
    _keeper?._formulaDone(this);
    _keeper = keeper?.._formulaStarts(this);
  }

  @override
  void dispose() {
    final keeper = _keeper;
    if (keeper != null) {
      keeper._givenUp.remove(this);
      SchedulerBinding.instance.addPostFrameCallback(
        (_) => keeper._formulaDone(this),
      );
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// A formula as [drawn], or its [source] until the others of its answer are
/// drawn as well.
class DrawnFormula extends StatefulWidget {
  const DrawnFormula({required this.source, required this.drawn, super.key});

  final Widget source;
  final Widget drawn;

  @override
  State<DrawnFormula> createState() => _DrawnFormulaState();
}

class _DrawnFormulaState extends State<DrawnFormula> {
  AnswerKeeper? _keeper;
  bool _drawn = false;

  @override
  void initState() {
    super.initState();
    final keeper = context
        .getInheritedWidgetOfExactType<AnswerKeeperScope>()
        ?.keeper;
    _keeper = keeper;
    _place = context.findAncestorStateOfType<_FormulaInTheMakingState>();
    _drawn =
        keeper == null || (_place?._wasDrawn ?? true);
    if (_drawn) {
      _place?._wasDrawn = true;
    } else {
      keeper!
        .._waiting.add(this)
        .._drawSoon();
    }
  }

  _FormulaInTheMakingState? _place;

  void draw() {
    _place?._wasDrawn = true;
    setState(() => _drawn = true);
  }

  @override
  void dispose() {
    _keeper?._waiting.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _FormulaPlace(child: _drawn ? widget.drawn : widget.source);
}

/// A formula's place, the same box whether its source or its drawing is in it.
class _FormulaPlace extends SingleChildRenderObjectWidget {
  const _FormulaPlace({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => RenderProxyBox();
}

/// The fingers on the screen, wherever they are.
class _Fingers {
  _Fingers._() {
    GestureBinding.instance.pointerRouter.addGlobalRoute(_seen);
  }

  static final instance = _Fingers._();

  final Set<int> _down = {};
  final List<VoidCallback> _onceUp = [];

  bool get anyDown => _down.isNotEmpty;

  void onceUp(VoidCallback then) {
    if (!_onceUp.contains(then)) _onceUp.add(then);
  }

  void _seen(PointerEvent event) {
    if (event is PointerDownEvent) _down.add(event.pointer);
    if (event is! PointerUpEvent && event is! PointerCancelEvent) return;
    _down.remove(event.pointer);
    if (_down.isNotEmpty) return;
    final then = List.of(_onceUp);
    _onceUp.clear();
    for (final callback in then) {
      callback();
    }
  }
}
