import 'package:conduit_core/features/hermes/services/hermes_answer_pieces.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show drawnAroundPluginDrawings;
import 'package:flutter/foundation.dart' show immutable, listEquals;
import 'package:flutter/widgets.dart';

import '../../../shared/widgets/markdown/answer_keeper.dart';
import '../../../shared/widgets/markdown/renderer/fading_words.dart'
    show FadingOrder;
import '../../../shared/widgets/markdown/streaming_markdown_widget.dart'
    show AnswerSelectionArea;
import 'plugin_drawing_line.dart';

/// What a row shows of its answer: its [words], and the [steps] they are drawn
/// in where a Hermes session has them.
@immutable
final class AnswerText {
  const AnswerText(this.words) : steps = null;

  AnswerText.inSteps(List<HermesAnswerPiece> this.steps)
    : words = steps.map((step) => step.text).join(_between);

  static const empty = AnswerText('');
  static const _between = '\n\n';

  final String words;
  final List<HermesAnswerPiece>? steps;

  /// Where each step after the first begins in [words].
  List<int> get stepStarts {
    final starts = <int>[];
    var at = 0;
    for (final step in steps ?? const <HermesAnswerPiece>[]) {
      if (at > 0) starts.add(at);
      at += step.text.length + _between.length;
    }
    return starts;
  }

  @override
  bool operator ==(Object other) =>
      other is AnswerText &&
      other.words == words &&
      listEquals(other.steps, steps);

  @override
  int get hashCode => words.hashCode;
}

/// Draws a text of a step, whose state goes by the answer's and [scope].
typedef AnswerStepBuilder = Widget Function(
  String source, {
  required String scope,
  required bool isStreaming,
  required bool isFirst,
  required bool isLast,
  required bool isSelectable,
  required bool isNew,
  required FadingOrder order,
});

/// The [steps] of an answer under each other, each as a text of its own, up to
/// what is [out] of their words.
///
/// Where a plugin's drawing stands in a step there is a line for it, between the
/// texts around it. A step that the next one follows is over. It stays the widget it is, so a
/// frame builds the last step alone.
class AnswerSteps extends StatefulWidget {
  const AnswerSteps({
    required this.steps,
    required this.out,
    required this.isStreaming,
    required this.isFirst,
    required this.isLast,
    required this.keeper,
    required this.composerTargetId,
    required this.drawnWith,
    required this.builder,
    super.key,
  });

  final List<HermesAnswerPiece> steps;

  /// How much of [AnswerText.words] is shown.
  final int out;
  final bool isStreaming;
  final bool isFirst;
  final bool isLast;
  final AnswerKeeper keeper;
  final String? composerTargetId;

  /// What else [builder] draws by: with the same, a step is drawn the same.
  final List<Object?> drawnWith;
  final AnswerStepBuilder builder;

  @override
  State<AnswerSteps> createState() => _AnswerStepsState();
}

typedef _DrawnStep = ({
  HermesAnswerPiece step,
  int out,
  bool isStreaming,
  bool isFirst,
  bool isLast,
  bool isSelectable,
});

class _AnswerStepsState extends State<AnswerSteps> {
  final GlobalKey _column = GlobalKey();
  final FadingOrder _order = FadingOrder();
  final List<(_DrawnStep, List<Widget>)> _drawn = [];

  /// How many steps were there when the answer came on screen.
  int? _there;

  /// Whether the answer is at rest, and can be selected across its steps.
  bool _rests = false;
  bool _looksSoon = false;

  @override
  void initState() {
    super.initState();
    widget.keeper.addListener(_lookSoon);
  }

  @override
  void didUpdateWidget(AnswerSteps oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.keeper, widget.keeper)) {
      oldWidget.keeper.removeListener(_lookSoon);
      widget.keeper.addListener(_lookSoon);
    }
    if (!listEquals(oldWidget.drawnWith, widget.drawnWith)) _drawn.clear();
    // Written again in its place, it has other steps.
    final first = widget.steps.first.text;
    final before = oldWidget.steps.first.text;
    if (!identical(first, before) && !first.startsWith(before)) {
      _there = null;
      _drawn.clear();
    }
    // What changes is no text to select until it has come to rest again.
    if (widget.isStreaming || !listEquals(oldWidget.steps, widget.steps)) {
      _rests = false;
    }
  }

  @override
  void dispose() {
    widget.keeper.removeListener(_lookSoon);
    super.dispose();
  }

  /// Once the steps have said what they still prepare.
  void _lookSoon() {
    if (_looksSoon || _rests || !mounted) return;
    _looksSoon = true;
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        _looksSoon = false;
        if (!mounted || widget.isStreaming || !widget.keeper.isWhole) return;
        setState(() => _rests = true);
      })
      ..scheduleFrame();
  }

  List<Widget> _textsOf(int index, _DrawnStep drawn, {required bool isNew}) {
    final texts = drawnAroundPluginDrawings(
      drawn.step.source(drawn.out),
      streaming: drawn.isStreaming,
    );
    return [
      for (final (place, text) in texts.indexed)
        if (text == null)
          PluginDrawingLine(key: ValueKey((index, place)))
        else
          RepaintBoundary(
            key: ValueKey((index, place)),
            child: widget.builder(
              text,
              scope: [
                if (index > 0 || place > 0) '|$index',
                if (place > 0) '.$place',
              ].join(),
              isStreaming: drawn.isStreaming && place == texts.length - 1,
              isFirst: drawn.isFirst || place > 0,
              isLast: drawn.isLast || place < texts.length - 1,
              isSelectable: drawn.isSelectable && texts.length == 1,
              isNew: isNew || place > 0 && index < _drawn.length,
              order: _order,
            ),
          ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final steps = widget.steps;
    final shown = <int>[];
    var start = 0;
    for (final step in steps) {
      if (shown.isNotEmpty && widget.out <= start) break;
      final out = widget.out - start;
      shown.add(out < step.text.length ? out : step.text.length);
      start += step.text.length + AnswerText._between.length;
    }
    final there = _there ??= shown.length;
    if (_drawn.length > shown.length) _drawn.length = shown.length;
    for (final (index, out) in shown.indexed) {
      final isLast = index == shown.length - 1;
      final drawn = (
        step: steps[index],
        out: out,
        isStreaming: widget.isStreaming && isLast,
        isFirst: widget.isFirst && index == 0,
        isLast: widget.isLast && isLast,
        isSelectable: steps.length == 1,
      );
      if (index < _drawn.length && _drawn[index].$1 == drawn) continue;
      final texts = _textsOf(index, drawn, isNew: index >= there);
      if (index < _drawn.length) {
        _drawn[index] = (drawn, texts);
      } else {
        _drawn.add((drawn, texts));
      }
    }
    final column = Column(
      key: _column,
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [for (final (_, texts) in _drawn) ...texts],
    );
    if (widget.isStreaming ||
        _drawn.length == 1 && _drawn.single.$2.length < 2) {
      return column;
    }
    if (!_rests) {
      _lookSoon();
      return column;
    }
    return AnswerSelectionArea(
      composerTargetId: widget.composerTargetId,
      child: column,
    );
  }
}
