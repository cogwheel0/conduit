import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show stoppedAnswersProvider;
import 'package:conduit_core/features/chat/services/text_pace.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show WordsBegin, closedMarkupEnd;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/touch_exploration.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/markdown/answer_keeper.dart';

/// A piece of an answer's text, let out at a steady rate while it is written
/// ([TextPace]). Its [keeper] waits for the last words, and the buttons with it.
///
/// Only what is drawn is behind: the answer's row has the whole text, and all
/// that reads or copies it goes by that.
class PacedAnswerText extends ConsumerStatefulWidget {
  const PacedAnswerText({
    required this.answerId,
    required this.scopeId,
    required this.text,
    this.steps = const [],
    required this.isStreaming,
    required this.awaitsFollowUps,
    required this.keeper,
    required this.builder,
    super.key,
  });

  final String answerId;

  /// Another one is another text, which is there at once.
  final String scopeId;
  final String text;

  /// Where the steps after the first begin in [text], each drawn by itself.
  final List<int> steps;
  final bool isStreaming;

  /// Whether follow-ups may still come after the answer's end.
  final bool awaitsFollowUps;
  final AnswerKeeper keeper;

  /// Draws the text so far. More of it may come, and its words may fade in.
  final Widget Function(
    String text, {
    required bool isStreaming,
    required bool fades,
  })
  builder;

  @override
  ConsumerState<PacedAnswerText> createState() => _PacedAnswerTextState();
}

class _PacedAnswerTextState extends ConsumerState<PacedAnswerText>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker((_) => _tick());

  /// Null while the text is drawn as it is.
  TextPace? _pace;

  /// Where the text begins that [_pace] is for.
  int _from = 0;
  var _wordsBegin = WordsBegin();

  /// Where the last step begins, in which [_wordsBegin] reads.
  int _step = 0;

  /// How much of the whole text was drawn last.
  int _drawn = 0;
  bool _isPaced = false;
  Duration? _released;

  /// A display with more frames than this gets a release every other one.
  static const _shortest = Duration(milliseconds: 10);

  bool get _stopped =>
      ref.read(stoppedAnswersProvider).contains(widget.answerId);

  static Duration get _now => SchedulerBinding.instance.currentFrameTimeStamp;

  @override
  void initState() {
    super.initState();
    // Built anew while its answer runs, it was on screen before.
    if (!widget.keeper.isOnScreen) _drawn = widget.text.length;
    touchExploration.addListener(_readingChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _look();
  }

  void _readingChanged() => setState(_look);

  void _look() {
    _isPaced =
        !context.reduceMotion &&
        // A screen reader reads what is drawn: it gets it in the pieces that
        // arrive.
        !readsByTouch(context) &&
        TickerMode.valuesOf(context).enabled;
    _follow();
  }

  @override
  void didUpdateWidget(PacedAnswerText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.scopeId != oldWidget.scopeId) {
      _letGo();
      _drawn = widget.text.length;
    }
    if (!widget.text.startsWith(oldWidget.text)) _pace?.replaced();
    _follow();
  }

  /// Where the paced words begin: behind the last section of the last step, or
  /// where they began, for a step ends the sections in it. Null within one.
  int? _beginOfWords() {
    final step = widget.steps.lastOrNull ?? 0;
    if (step != _step) {
      _step = step;
      _wordsBegin = WordsBegin();
    }
    final begin = _wordsBegin.of(widget.text.substring(step));
    if (begin == null) return null;
    if (begin > 0 || step == 0) return step + begin;
    return _pace != null && _from <= step ? _from : step;
  }

  void _follow() {
    if (!widget.isStreaming && _pace == null) return;
    final from = _isPaced && !_stopped ? _beginOfWords() : null;
    if (from == null) return _letGo();
    final words = widget.text.substring(from);
    var pace = _pace;
    final isNew = pace == null || from != _from;
    if (isNew) {
      if (!widget.isStreaming) return _letGo();
      _from = from;
      pace = _pace = _drawn > from
          ? TextPace.shownTo(words, _drawn - from, now: _now, asWritten: true)
          : TextPace(
              words,
              target: closedMarkupEnd(words, asWritten: true),
              now: _now,
              asWritten: true,
            );
    }
    pace.starts = [
      for (final step in widget.steps)
        if (step > from) step - from,
    ];
    if (!isNew && !pace.isContinuedBy(words)) {
      pace.reset(words, pace.target(words, done: !widget.isStreaming));
    }
    final target = pace.target(words, done: !widget.isStreaming);
    if (!pace.caughtUp(target)) {
      if (!widget.isStreaming) widget.keeper.preparing(this);
      if (!_ticker.isActive) _ticker.start();
    } else if (!widget.isStreaming) {
      _letGo();
    }
  }

  /// All of the text is drawn from now on.
  void _letGo() {
    _pace = null;
    _ticker.stop();
    widget.keeper.prepared(this);
  }

  void _tick() {
    final pace = _pace!;
    final now = _now;
    if (_released case final last? when now - last < _shortest) return;
    _released = now;
    final words = widget.text.substring(_from);
    final done = !widget.isStreaming;
    final target = pace.target(words, done: done);
    final before = pace.shown;
    final shown = pace.step(
      words,
      target: target,
      done: done,
      now: now,
      drain: widget.awaitsFollowUps ? TextPace.drainAwaiting : TextPace.drain,
    );
    final all = pace.caughtUp(target);
    if (shown == before && !all) return;
    setState(() {
      if (all) _ticker.stop();
      if (all && done) _letGo();
    });
  }

  @override
  void dispose() {
    touchExploration.removeListener(_readingChanged);
    _ticker.dispose();
    final keeper = widget.keeper;
    SchedulerBinding.instance.addPostFrameCallback(
      (_) => keeper.prepared(this),
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(stoppedAnswersProvider, (_, stopped) {
      if (!stopped.contains(widget.answerId)) return;
      setState(_letGo);
      // Also where its end comes before the next frame.
      _drawn = widget.text.length;
    });
    final pace = _pace;
    _drawn = pace == null ? widget.text.length : _from + pace.shown;
    return widget.builder(
      widget.text.substring(0, _drawn),
      isStreaming: widget.isStreaming || pace != null,
      fades: _isPaced && !_stopped,
    );
  }
}
