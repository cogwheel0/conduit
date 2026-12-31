import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show stoppedAnswersProvider;
import 'package:conduit_core/features/chat/services/text_pace.dart';
import 'package:conduit_markdown/conduit_markdown.dart' show closedMarkupEnd;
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

  /// How much of the whole text was drawn last.
  int _drawn = 0;
  bool _stopped = false;
  bool _isPaced = false;
  Duration? _released;

  /// A display with more frames than this gets a release every other one.
  static const _shortest = Duration(milliseconds: 10);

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
    if (widget.isStreaming && !oldWidget.isStreaming) _stopped = false;
    _follow();
  }

  /// Where the text begins that is only words: behind the last tool call or
  /// thinking, whose own text is no part of the answer. Null within one.
  static int? _wordsBegin(String text) {
    final closed = text.lastIndexOf('</details>');
    if (text.lastIndexOf('<details') > closed) return null;
    return closed < 0 ? 0 : closed + '</details>'.length;
  }

  void _follow() {
    if (!widget.isStreaming && _pace == null) return;
    final from = _isPaced && !_stopped ? _wordsBegin(widget.text) : null;
    if (from == null) return _letGo();
    final words = widget.text.substring(from);
    var pace = _pace;
    if (pace == null || from != _from) {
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
    } else if (!pace.isContinuedBy(words)) {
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
      if (!stopped.contains(widget.answerId) || _stopped) return;
      setState(() {
        _stopped = true;
        _letGo();
      });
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
