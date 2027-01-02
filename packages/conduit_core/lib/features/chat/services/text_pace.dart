import 'dart:math' as math;

import 'package:characters/characters.dart';
import 'package:conduit_markdown/conduit_markdown.dart'
    show OpenMarkup, utf8LengthOf;

/// An answer's text let out at a steady rate while it is written, a few
/// characters a frame, however it arrives: at about the rate it comes at, a
/// moment behind. What is out only grows, never ends in markup that is open,
/// and is all of the text soon after its end.
///
/// The Mac app has the same rule (`views/chat/pace.rs`) with the same numbers,
/// and `text_pace.json` holds both to the same cases: change them together. It
/// has no clock: whoever draws says what time it is.
class TextPace {
  /// For [text], of which [target] is ready at [now].
  TextPace(
    String text, {
    required int target,
    required Duration now,
    this.asWritten = false,
  }) : _last = now {
    final ready = _whole(text, target);
    final fresh = utf8LengthOf(text, 0, ready) <= _fresh;
    _shown = _arrived = fresh ? 0 : ready;
    _see(text);
  }

  /// For [text] that is on screen already, up to [shown].
  TextPace.shownTo(
    String text,
    int shown, {
    required Duration now,
    this.asWritten = false,
  }) : _last = now {
    reset(text, shown);
  }

  /// Everything is out this long after the answer's end.
  static const drain = Duration(milliseconds: 250);

  /// The same while its follow-ups are still on their way.
  static const drainAwaiting = Duration(milliseconds: 400);

  // Seconds, and characters a second.
  static const _arrivalSmoothing = 0.3;
  static const _delay = 0.15;
  static const _catchUp = 0.25;
  static const _minRate = 60.0;
  static const _maxStep = 0.05;
  static const _maxBacklog = 6000;

  /// In UTF-8 bytes, as the Mac counts them.
  static const _fresh = 400;

  /// Whether the text is as the model wrote it (see [OpenMarkup]).
  final bool asWritten;

  int _shown = 0;
  int _arrived = 0;
  double _carry = 0;
  double _arrivalRate = 0;
  Duration _last;
  Duration? _ended;

  /// Where texts begin in the text that are drawn by themselves, in order: what
  /// is open before such a place is not open behind it.
  List<int> starts = const [];

  /// How the text stands where it was read to last, and where it is out to.
  late _Markup _read = _Markup(asWritten);
  late _Markup _out = _Markup(asWritten);
  int _seenLength = 0;
  String _seenTail = '';

  /// How much of the text is out.
  int get shown => _shown;

  bool caughtUp(int target) => _shown >= target;

  /// How much of [text] may be out: all of it once [done].
  int target(String text, {required bool done}) {
    if (done) return text.length;
    if (!isContinuedBy(text)) _forget();
    final end = _closedEnd(_read, text, text.length, settled: text.length);
    return math.max(end, math.min(_shown, text.length));
  }

  /// Whether [text] still begins with what is out.
  bool isContinuedBy(String text) =>
      text.length >= _seenLength &&
      text.startsWith(_seenTail, _seenLength - _seenTail.length);

  /// The text that follows is not the last one with more behind it, though it
  /// may still begin with what is out.
  void replaced() => _forget();

  /// For another [text] in its place: all of it is out up to [target].
  void reset(String text, int target) {
    _shown = _arrived = _whole(text, target);
    _carry = 0;
    _forget();
    _see(text);
  }

  /// Lets [text] out toward [target] as of [now], and says how much is out.
  int step(
    String text, {
    required int target,
    required bool done,
    required Duration now,
    Duration drain = drain,
  }) {
    final goal = math.max(_whole(text, target), math.min(_shown, text.length));
    _shown = _whole(text, math.min(_shown, goal));
    final passed = math.min(
      math.max(0, (now - _last).inMicroseconds) / 1e6,
      _maxStep,
    );
    _last = now;
    if (done) _ended ??= now;
    final arrived = _characters(
      text,
      _whole(text, math.min(_arrived, goal)),
      goal,
    );
    _arrived = goal;
    final keep = 1 - math.min(passed / _arrivalSmoothing, 1);
    _arrivalRate = _arrivalRate * keep + arrived / _arrivalSmoothing;
    final backlog = _characters(text, _shown, goal);
    if (backlog == 0) {
      _carry = 0;
      return _shown;
    }
    if (backlog > _maxBacklog) {
      _shown = goal;
      _carry = 0;
      _see(text);
      return _shown;
    }
    var rate = math.max(
      _arrivalRate + (backlog - _arrivalRate * _delay) / _catchUp,
      _minRate,
    );
    if (_ended case final ended?) {
      final left = (ended + drain - now).inMicroseconds / 1e6;
      rate = math.max(rate, backlog / math.max(left, 1 / 60));
    }
    _carry += rate * passed;
    final whole = _carry.floor();
    _carry -= whole;
    if (whole < 1) return _shown;
    final reached = _clusterEnd(
      text,
      _advance(text, _shown, whole, goal),
      goal,
    );
    _shown = reached >= goal
        ? goal
        : math.max(
            _shown,
            _clusterEnd(
              text,
              _closedFrom(
                text,
                reached,
                starts.where((at) => at > reached && at < goal).firstOrNull ??
                    goal,
              ),
              goal,
            ),
          );
    _see(text);
    return _shown;
  }

  void _see(String text) {
    _seenLength = _shown;
    _seenTail = text.substring(math.max(0, _shown - 64), _shown);
  }

  void _forget() {
    _read = _Markup(asWritten);
    _out = _Markup(asWritten);
  }

  /// [OpenMarkup.closedEnd] in the text that [end] is in.
  int _closedEnd(_Markup markup, String text, int end, {required int settled}) {
    final start = starts.lastWhere((at) => at <= end, orElse: () => 0);
    if (start == 0) return markup.of(0).closedEnd(text, end, settled: settled);
    return start +
        markup
            .of(start)
            .closedEnd(
              text.substring(start),
              end - start,
              settled: math.max(settled - start, 0),
            );
  }

  /// The first place from [at] on where no markup is open: a span the answer
  /// closed by [goal] goes out whole.
  int _closedFrom(String text, int at, int goal) {
    bool isOpen(int end) => _closedEnd(_out, text, end, settled: at) < end;

    if (!isOpen(at)) return at;
    final next = _advance(text, at, 1, goal);
    var tries = 0;
    // Where a span can close: behind its marks, at a line's end and behind the
    // first character of the next one, which a code block's box comes with.
    for (final end in _closings(text, at, next, goal)) {
      if (end >= goal || ++tries > 64) return goal;
      if (!isOpen(end)) return end;
    }
    return goal;
  }

  Iterable<int> _closings(String text, int from, int next, int goal) sync* {
    yield next;
    for (var at = from; at < goal; at++) {
      final unit = text.codeUnitAt(at);
      if (!_closes(unit)) continue;
      if (at + 1 > next) yield at + 1;
      if (unit != 0x0A) continue;
      for (var first = at + 1; first < goal; first++) {
        if (text[first].trim().isEmpty) continue;
        final end = _advance(text, first, 1, goal);
        if (end > next) yield end;
        break;
      }
    }
  }

  /// `*`, `_`, `~`, `` ` ``, `$`, `)`, `]`, a line's end, and the `>` of a tag.
  bool _closes(int unit) => switch (unit) {
    0x2A || 0x5F || 0x7E || 0x60 || 0x24 || 0x29 || 0x5D || 0x0A => true,
    0x3E => asWritten,
    _ => false,
  };

  static bool _splitsPair(String text, int at) =>
      at > 0 &&
      at < text.length &&
      text.codeUnitAt(at) & 0xFC00 == 0xDC00 &&
      text.codeUnitAt(at - 1) & 0xFC00 == 0xD800;

  static int _whole(String text, int at) {
    final end = math.min(at, text.length);
    return _splitsPair(text, end) ? end - 1 : end;
  }

  static int _characters(String text, int from, int to) {
    var count = 0;
    for (var at = from; at < to; at++) {
      if (!_splitsPair(text, at)) count++;
    }
    return count;
  }

  static int _advance(String text, int from, int count, int to) {
    var at = from;
    for (var left = count; left > 0 && at < to; left--) {
      at += _splitsPair(text, at + 1) ? 2 : 1;
    }
    return math.min(at, to);
  }

  /// [at], or the end of the emoji or the letter with its marks it stands in.
  static int _clusterEnd(String text, int at, int to) {
    if (at <= 0 || at >= to) return at;
    final range = CharacterRange.at(text, at);
    return math.min(range.stringBeforeLength + range.current.length, to);
  }
}

/// How one of the texts that [TextPace.starts] parts stands.
class _Markup {
  _Markup(this._asWritten);

  final bool _asWritten;
  int? _start;
  late OpenMarkup _open;

  OpenMarkup of(int start) {
    if (start != _start) {
      _start = start;
      _open = OpenMarkup(asWritten: _asWritten);
    }
    return _open;
  }
}
