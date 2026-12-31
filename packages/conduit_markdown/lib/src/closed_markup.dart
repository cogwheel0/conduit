/// How much of an answer still being written can be drawn without showing
/// markup that has not closed yet. The Mac app has the same rule
/// (`streaming_cut` and `stable_chunks` in `views/chat/markdown.rs`), and
/// `text_pace.json` holds both to the same cases: change them together.
library;

import 'fences.dart';

// In UTF-8 bytes, as the Mac counts them.
const _holdDisplayMath = 4000;
const _holdInline = 300;
const _holdWrittenMath = 160;
const _holdStrong = 200;
const _holdEmphasis = 80;
const _holdLink = 600;
const _chunkMin = 1000;

/// How many bytes [text] takes in UTF-8 from [start] to [end].
int utf8LengthOf(String text, [int start = 0, int? end]) {
  var bytes = 0;
  for (var at = start; at < (end ?? text.length); at++) {
    final unit = text.codeUnitAt(at);
    // A pair takes four, two for each of its halves.
    bytes += unit < 0x80
        ? 1
        : unit < 0x800 || unit & 0xF800 == 0xD800
        ? 2
        : 3;
  }
  return bytes;
}

/// Fenced code and display math, read line by line.
class _Blocks {
  final _fences = FenceScanner(sections: false);
  int? _math;

  static final _marks = RegExp(r'(?:[ \t]*(?:>|[-*+][ \t]|\d{1,9}[.)][ \t]))*');
  static final _dollars = RegExp(r'[ \t]*(\${2,})(.*)$');

  bool get inMath => _math != null;
  bool get inBlock => inMath || _fences.fence != null;

  FenceRole read(String line) {
    if (_math case final run?) {
      final (:depth, offset: _, :indent, :content) = _fences.place(line);
      if (depth == _fences.containers) {
        final dollars = _dollars.matchAsPrefix(content);
        if (indent < 4 &&
            dollars != null &&
            dollars[1]!.length >= run &&
            dollars[2]!.trim().isEmpty) {
          _math = null;
        }
        return FenceRole.none;
      }
      _math = null;
    }
    final role = _fences.read(line);
    if (role == FenceRole.none &&
        line.contains(r'$$') &&
        !_fences.inIndentedCode) {
      final dollars = _dollars.matchAsPrefix(
        line,
        _marks.matchAsPrefix(line)!.end,
      );
      if (dollars != null && !dollars[2]!.contains(r'$')) {
        _math = dollars[1]!.length;
      }
    }
    return role;
  }

  /// Whether the code whose opening line was read last begins in [rest].
  bool codeBegins(String rest) {
    final fences = _fences.copy();
    for (final line in rest.split('\n')) {
      switch (fences.read(line)) {
        case FenceRole.closing:
          return true;
        case FenceRole.code:
          if (fences.place(line).content.trim().isNotEmpty) return true;
        case FenceRole.none || FenceRole.opening:
          if (line.trim().isNotEmpty) return true;
      }
    }
    return false;
  }
}

final _bareMarker = RegExp(r' *(?:[-*+>]|#{1,6}|\d{1,9}[.)])\s*$');
final _listOrTable = RegExp(r'\s*(?:\||[-*+] |\d+[.)] )');
final _letterOrDigit = RegExp(r'[\p{Alphabetic}\p{N}]', unicode: true);

/// Where the last part of [text] begins that is not settled: every place
/// before it stays drawn as it is, whatever is written after it, and no markup
/// reaches over it.
int lastChunkStart(String text) {
  if (text.length * 3 < _chunkMin * 2 || utf8LengthOf(text) < _chunkMin * 2) {
    return 0;
  }
  final blocks = _Blocks();
  var start = 0;
  var bytes = 0;
  var previous = '';
  // The end of a chunk that can end here, if the next line with text lets it.
  int? ends;
  for (var from = 0; from < text.length;) {
    final newline = text.indexOf('\n', from);
    final to = newline < 0 ? text.length : newline + 1;
    final line = text.substring(from, newline < 0 ? to : newline);
    final blank = line.trim().isEmpty;
    if (!blank && ends != null) {
      if (!line.startsWith(' ') &&
          !line.startsWith('\t') &&
          _listOrTable.matchAsPrefix(line) == null) {
        bytes -= utf8LengthOf(text, start, ends);
        start = ends;
      }
      ends = null;
    }
    blocks.read(line);
    bytes += utf8LengthOf(text, from, to);
    from = to;
    if (!blank) {
      previous = line;
    } else if (ends == null &&
        !blocks.inBlock &&
        bytes >= _chunkMin &&
        _listOrTable.matchAsPrefix(previous) == null) {
      ends = to;
    }
  }
  return start;
}

/// Where [text] ends without the markup that has not closed in it: a formula,
/// bold or a link being written, half a fence, a list's mark alone. Each is
/// held for so many bytes at most, so that a stray mark costs a moment.
///
/// Where it stands [asWritten] by the model a `$` can be a price, and `<` begins
/// a tag. Without it a `$` that is no formula is `\$`.
int closedMarkupEnd(String text, {bool asWritten = false}) {
  final length = text.length;
  var cut = length;
  void hold(int at, int cap) {
    if (at < cut && length - at <= cap && utf8LengthOf(text, at) <= cap) {
      cut = at;
    }
  }

  final blocks = _Blocks();
  int? display, inlineMath, writtenDisplay, writtenInline;
  int? codeAt;
  var codeTicks = 0;
  final emphasis = <({int mark, int count, int at})>[];
  final brackets = <int>[];
  int? linkAt;
  var linkDepth = 0;
  void endLineSpans() => inlineMath = codeAt = linkAt = writtenInline = null;

  for (var from = 0; from < length;) {
    final newline = text.indexOf('\n', from);
    final complete = newline >= 0;
    final end = complete ? newline : length;
    final line = text.substring(from, end);
    final role = blocks.inMath || display == null && writtenDisplay == null
        ? blocks.read(line)
        : FenceRole.none;
    switch (role) {
      case FenceRole.none:
        break;
      case FenceRole.code:
        // A closing fence being typed is no code.
        if (!complete && _closingBegins(line, blocks._fences)) {
          hold(from, _holdInline);
        }
        from = end + 1;
        continue;
      case FenceRole.closing:
        if (!complete) hold(from, _holdInline);
        from = end + 1;
        continue;
      case FenceRole.opening:
        endLineSpans();
        emphasis.clear();
        brackets.clear();
        // Its box comes with the first of its code, never empty.
        if (!complete || !blocks.codeBegins(text.substring(end + 1))) {
          hold(from, _holdInline);
        }
        from = end + 1;
        continue;
    }
    if (complete && line.trim().isEmpty) {
      endLineSpans();
      writtenDisplay = null;
      emphasis.clear();
      brackets.clear();
      from = end + 1;
      continue;
    }
    if (!complete &&
        display == null &&
        _bareMarker.matchAsPrefix(line) != null) {
      hold(from, _holdInline);
    }

    int? after(int at) => at < length ? text.codeUnitAt(at) : null;
    int run(int at, int mark) {
      var to = at;
      while (to < end && text.codeUnitAt(to) == mark) {
        to++;
      }
      return to - at;
    }

    // A `$` that may be a formula or a price, `count` units wide.
    int dollar(int at, int width) {
      if (text.startsWith(width == 2 ? r'\$' : r'$', at + width)) {
        if (writtenDisplay != null) {
          writtenDisplay = null;
        } else if (text.substring(from, at).trim().isEmpty) {
          writtenDisplay = at;
          writtenInline = null;
        }
        return at + width * 2;
      }
      if (writtenDisplay == null) {
        final next = after(at + width);
        writtenInline =
            writtenInline == null &&
                (next == null || !_isSpace(next) && !_isDigit(next))
            ? at
            : null;
      }
      return at + width;
    }

    for (var at = from; at < end;) {
      final unit = text.codeUnitAt(at);
      if (codeAt != null) {
        if (unit == _tick) {
          final count = run(at, _tick);
          if (count == codeTicks) codeAt = null;
          at += count;
        } else {
          at++;
        }
        continue;
      }
      if (unit == _backslash) {
        final next = after(at + 1);
        final inMath = inlineMath != null || display != null;
        if (next == null) {
          hold(at, _holdInline);
        } else if (next == 0x5B && !inMath) {
          display = at;
        } else if (next == 0x5D && display != null) {
          display = null;
        } else if (next == 0x28 && !inMath) {
          inlineMath = at;
        } else if (next == 0x29 && inlineMath != null) {
          inlineMath = null;
        } else if (next == _dollar && !asWritten && !inMath) {
          at = dollar(at, 2);
          continue;
        }
        at += 2;
        continue;
      }
      if (unit == _dollar) {
        if (asWritten) {
          at = display == null && inlineMath == null ? dollar(at, 1) : at + 1;
        } else if (after(at + 1) == _dollar) {
          display = display == null ? at : null;
          inlineMath = null;
          at += 2;
        } else {
          if (display == null) inlineMath = inlineMath == null ? at : null;
          at++;
        }
        continue;
      }
      if (display != null ||
          inlineMath != null ||
          writtenDisplay != null ||
          writtenInline != null) {
        at++;
        continue;
      }
      switch (unit) {
        case _tick:
          codeAt = at;
          codeTicks = run(at, _tick);
          at += codeTicks;
          continue;
        case 0x2A || 0x5F || 0x7E:
          final count = run(at, unit);
          _flank(emphasis, unit, count, at, text);
          at += count;
          continue;
        case 0x5B:
          brackets.add(at);
        case 0x5D when brackets.isNotEmpty:
          final open = brackets.removeLast();
          final next = after(at + 1);
          if (next == 0x28) {
            linkAt = open;
            linkDepth = 0;
            at += 2;
            continue;
          }
          // `](` may be next.
          if (next == null) brackets.add(open);
        case 0x28 when linkAt != null:
          linkDepth++;
        case 0x29 when linkAt != null:
          if (linkDepth == 0) {
            linkAt = null;
          } else {
            linkDepth--;
          }
        case 0x3C when asWritten:
          final next = after(at + 1);
          if (next == null) {
            hold(at, _holdInline);
          } else if (next == 0x2F || next == 0x21 || _isLetter(next)) {
            final close = line.indexOf('>', at - from);
            if (close >= 0) {
              at = from + close + 1;
              continue;
            }
            if (!complete) hold(at, _holdInline);
          }
      }
      at++;
    }
    if (complete) {
      endLineSpans();
      emphasis.removeWhere((it) => it.count < 2);
      brackets.clear();
    }
    from = end + 1;
  }

  if (display case final at?) hold(at, _holdDisplayMath);
  if (inlineMath case final at?) hold(at, _holdInline);
  if (writtenDisplay case final at?) hold(at, _holdDisplayMath);
  if (writtenInline case final at?) hold(at, _holdWrittenMath);
  if (codeAt case final at?) hold(at, _holdInline);
  for (final (mark: _, :count, :at) in emphasis) {
    hold(at, count >= 2 ? _holdStrong : _holdEmphasis);
  }
  if (brackets.isNotEmpty) hold(brackets.first, _holdInline);
  if (linkAt case final at?) hold(at, _holdLink);
  // A picture is held from its `!`.
  if (cut > 0 &&
      cut < length &&
      text.codeUnitAt(cut) == 0x5B &&
      text.codeUnitAt(cut - 1) == 0x21) {
    cut--;
  }
  return cut;
}

const _tick = 0x60;
const _dollar = 0x24;
const _backslash = 0x5C;

bool _isDigit(int unit) => unit >= 0x30 && unit <= 0x39;
bool _isLetter(int unit) =>
    unit >= 0x41 && unit <= 0x5A || unit >= 0x61 && unit <= 0x7A;
bool _isSpace(int unit) => String.fromCharCode(unit).trim().isEmpty;
bool _isMark(int unit) =>
    unit > 0x20 && unit < 0x7F && !_isDigit(unit) && !_isLetter(unit);

/// Whether [line], in the code of [fences], can still become its closing line.
bool _closingBegins(String line, FenceScanner fences) {
  final (depth: _, offset: _, :indent, :content) = fences.place(line);
  final mark = fences.fence?[0];
  if (mark == null || indent > 3 || !content.startsWith(mark)) return false;
  return content.replaceAll(mark, '').trim().isEmpty &&
      !content.trimRight().contains(RegExp(r'\s'));
}

/// Opens or closes emphasis at a run of [count] marks, as CommonMark's flanking
/// rules have it.
void _flank(
  List<({int mark, int count, int at})> open,
  int mark,
  int count,
  int at,
  String text,
) {
  if (mark == 0x7E && count != 2) return;
  bool closes() {
    final last = open.lastIndexWhere(
      (it) => it.mark == mark && it.count <= count,
    );
    if (last < 0) return false;
    open.length = last;
    return true;
  }

  final before = at == 0 ? null : text.codeUnitAt(at - 1);
  final next = at + count < text.length ? text.codeUnitAt(at + count) : null;
  final spaceBefore = before == null || _isSpace(before);
  final markBefore = before != null && _isMark(before);
  if (next == null) {
    // The run ends the text so far.
    if (spaceBefore || markBefore || !closes()) {
      open.add((mark: mark, count: count, at: at));
    }
    return;
  }
  final spaceNext = _isSpace(next);
  final markNext = _isMark(next);
  final left = !spaceNext && (!markNext || spaceBefore || markBefore);
  final right = !spaceBefore && (!markBefore || spaceNext || markNext);
  final (canOpen, canClose) = switch (mark) {
    0x5F => (left && (!right || markBefore), right && (!left || markNext)),
    // One inside a word or a number (`2*3`) seldom is emphasis.
    0x2A when count == 1 => (
      left && !(before != null && _wordEndsAt(text, at)),
      right,
    ),
    _ => (left, right),
  };
  if (canClose && closes()) return;
  if (canOpen) open.add((mark: mark, count: count, at: at));
}

bool _wordEndsAt(String text, int at) {
  final low = text.codeUnitAt(at - 1) & 0xFC00 == 0xDC00;
  return _letterOrDigit.hasMatch(
    text.substring(at - (low && at > 1 ? 2 : 1), at),
  );
}
