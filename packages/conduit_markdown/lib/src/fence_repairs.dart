import 'package:meta/meta.dart';

import 'fences.dart';

/// A line whose words have a fence behind them.
final fenceBehindWords = RegExp(r'[^`\s][ \t]*```\s*$');
final _listMarkBeforeFence = RegExp(r'^(?:[-*+]|\d{1,9}[.)])[ \t]+`');
final _fenceAlone = RegExp(r'`{3,}\s*$');
final _fenceOpening = RegExp(r'`{3,}[^`]*$');

/// The space and the marks of lists and quotes that a line begins with.
final behindMarks = RegExp(r'(?:[ \t]|>|&gt;|[-*+][ \t]|\d{1,9}[.)][ \t])*');
final _listMark = RegExp(r'(?:[-*+]|\d{1,9}[.)])[ \t]');

/// What a line is to the fences of its text: nothing, words with a fence behind
/// them, code or a fence, or that in a list item or a quote, or where a fence was
/// mended.
enum FencedLine { none, words, code, nested }

/// A text whose fences were read ([readFences]).
typedef FencedText = ({
  /// As it is to be drawn.
  String text,

  /// What each line is, of the lines it had before.
  List<FencedLine> lines,

  /// The lines that are code by their indent alone, where they stand.
  Set<int> indented,

  /// The sections that stand outside code, first line to last.
  Map<int, int> sections,

  /// The fence that closes the code it ends in.
  String? open,
});

/// [text] with its fences as the model meant them. One that CommonMark
/// reads as a fence is left alone, in a list item or a quote too. Mended are:
///
/// * a fence glued behind words, which gets a line of its own;
/// * an opening fence indented too far for its container, which moves to it,
///   its code along with it;
/// * a closing fence indented too far;
/// * code in a list item that isn't indented as the item is, which is;
/// * a fence never closed, which is closed where its container ends, or before a
///   section in the one it is in.
///
/// Fences of tildes are rare, and only closed with their container.
String repairFences(String text) =>
    _hasFence(text) ? readFences(text).text : text;

bool _hasFence(String text) => text.contains('```') || text.contains('~~~');

/// [repairFences], and what it made of each line: the one rule for what is
/// fenced code, for who draws a text and for who escapes it before.
///
/// With [sections] the lines of each go by as they are, where one isn't code,
/// and any other tag is a word: it is about to be escaped.
FencedText readFences(String text, {Map<int, int>? sections}) =>
    _FenceRepair(text, sections).run();

/// How many lines behind a fence the next one still has a say in what the first
/// is. Long code under a step can stand at the margin, so it is a lot of them; but
/// one that is never closed doesn't keep all that follows waiting.
const farthestFence = 1000;

/// Reads the fences of a text that is still being written, line by line, as
/// [readFences] does the whole.
final class FenceReader {
  final _repair = _FenceRepair.growing();

  /// Whether nothing further on can change what the lines so far are, and no
  /// fence is open.
  bool get settled => _repair._lines.isEmpty && _repair._scanner.fence == null;

  /// The list items and quotes that are open once it is [settled].
  FenceScanner get containers => _repair._scanner;

  /// How often a line was read, or gone over for the next fence.
  @visibleForTesting
  int get linesRead => _repair._linesRead;

  /// Takes in [line], and gives the lines that are settled by it: itself, those
  /// that waited for it, or none.
  List<(String, FencedLine)> add(String line) => _repair.add(line);
}

/// The next fence behind a line. None is one that may still come, and far one that
/// is too far to have a say, if there is one.
enum _Next { none, far, bare, opening }

final class _FenceRepair {
  _FenceRepair(String text, this._sections)
    : _text = text,
      _lines = text.split('\n'),
      _scanner = FenceScanner(sections: _sections == null);

  /// One that takes in a text line by line ([add]).
  _FenceRepair.growing()
    : _text = null,
      _sections = null,
      _lines = [],
      _scanner = FenceScanner() {
    _out.add('');
  }

  /// Null while it grows.
  final String? _text;

  /// All lines, or while the text grows those that wait: the first for a fence
  /// further on, the others for that one.
  final List<String> _lines;

  /// The number of the first of [_lines].
  var _first = 0;
  var _linesRead = 0;
  final _out = <String>[];
  final Map<int, int>? _sections;
  FenceScanner _scanner;

  /// The number of the line that the wait of the first of [_lines] is counted
  /// from, if that waits.
  int? _waitsFrom;

  /// The number of the open fence's line.
  var _openedAt = 0;

  /// How far the open fence was moved, which its code is, too.
  var _moved = 0;

  /// Whether the code of the open fence isn't indented as its item is.
  var _astray = false;

  /// Whether the open fence was behind words.
  var _glued = false;

  /// Whether the open fence has any code yet.
  var _hasCode = false;

  /// Whether the code of the open fence is in a fence of its own.
  var _inner = false;

  /// The number of the last line whose tags are known to be the open fence's code.
  var _exampleTo = -1;

  /// What reads on for the end of an example, if the first of [_lines] waits for
  /// that.
  FenceScanner? _ahead;

  /// The next fence behind each line, and where it is. No line further on has a
  /// say, so that an answer still being written changes little of what it has.
  late List<({_Next fence, int at})> _next;

  List<({_Next fence, int at})> _nextFences() {
    _linesRead += _lines.length;
    final next = List.filled(_lines.length, (fence: _Next.none, at: 0));
    for (var index = _lines.length - 2; index >= 0; index--) {
      final fence = _fenceOf(_lines[index + 1]);
      next[index] = fence == _Next.none
          ? next[index + 1]
          : (fence: fence, at: index + 1);
    }
    return next;
  }

  /// What [line] is to one before it that looks for the next fence.
  static _Next _fenceOf(String line) {
    if (!line.contains('```')) return _Next.none;
    final at = behindMarks.matchAsPrefix(line)!.end;
    if (_fenceAlone.matchAsPrefix(line, at) != null ||
        fenceBehindWords.hasMatch(line)) {
      return _Next.bare;
    }
    return _fenceOpening.matchAsPrefix(line, at) != null
        ? _Next.opening
        : _Next.none;
  }

  /// The next fence behind the line at [index], as the one numbered [from] sees
  /// it. While the text grows, the line waits if there is none.
  _Next _nextFrom(int from, int index) {
    final (:fence, :at) = _next[index];
    final last = _first + (fence == _Next.none ? _lines.length - 1 : at);
    if (last - from > farthestFence) return _Next.far;
    if (fence == _Next.none && _text == null) _waitsFrom = from;
    return fence;
  }

  List<(String, FencedLine)> add(String line) {
    _lines.add(line);
    // Nearly every line: nothing waits, and it can't end a wait.
    if (_lines.length == 1 && !line.contains('```')) {
      _next = _noFence;
      final role = _read(0, line);
      if (_waitsFrom != null) return const [];
      _lines.clear();
      _first++;
      if (_scanner.fence == null) _keepLast();
      return [(line, role)];
    }
    final waitsFrom = _waitsFrom;
    if (_ahead case final ahead?) {
      if (_endsExample(ahead, line, _lines.length - 1) == null) return const [];
      _ahead = null;
    } else if (waitsFrom != null &&
        _fenceOf(line) == _Next.none &&
        _first + _lines.length - 1 - waitsFrom <= farthestFence) {
      return const [];
    }
    _waitsFrom = null;
    _next = _nextFences();
    final settled = <(String, FencedLine)>[];
    for (final (index, line) in _lines.indexed) {
      final role = _read(index, line);
      if (_waitsFrom != null) break;
      settled.add((line, role));
    }
    _lines.removeRange(0, settled.length);
    _first += settled.length;
    if (_scanner.fence == null) _keepLast();
    return settled;
  }

  static const _noFence = [(fence: _Next.none, at: 0)];

  /// Outside code, what the next line is hangs on the last one only.
  void _keepLast() {
    if (_out.length > 1) _out.removeRange(0, _out.length - 1);
  }

  /// What [line], at [index], is. If it waits, nothing is changed: it is to be
  /// read again.
  FencedLine _read(int index, String line) {
    _linesRead++;
    return _scanner.fence != null && _code(index, line)
        ? _role
        : _outside(index, line);
  }

  FencedLine _outside(int index, String line) {
    _openedAt = _first + index;
    final glued = _glued;
    _glued = false;
    if (_words(line)) return _role;
    if (_glued) return FencedLine.words;
    _glued = glued;
    return FencedLine.none;
  }

  FencedText run() {
    _next = _nextFences();
    final roles = List<FencedLine>.filled(_lines.length, FencedLine.none);
    final indented = <int>{};
    final sections = <int, int>{};
    for (var index = 0; index < _lines.length; index++) {
      final line = _lines[index];
      if (_scanner.fence != null && _code(index, line)) {
        roles[index] = _role;
        continue;
      }
      if (_sections?[index] case final last?) {
        sections[index] = last;
        _out.addAll(_lines.getRange(index, last + 1));
        _scanner.reset();
        index = last;
        continue;
      }
      roles[index] = _outside(index, line);
      if (roles[index] == FencedLine.none && _scanner.inIndentedCode) {
        indented.add(index);
      }
    }
    final fence = _scanner.fence;
    final open = fence == null ? null : '${_scanner.margin}$fence';
    if (open != null && fence!.startsWith('`')) {
      if (_out.last.isEmpty) _out.removeLast();
      _out.add(open);
    }
    final text = _out.join('\n');
    return (
      text: text == _text ? _text! : text,
      lines: roles,
      indented: indented,
      sections: sections,
      open: open,
    );
  }

  FencedLine get _role =>
      _scanner.inContainer || _moved > 0 || _astray || _glued
      ? FencedLine.nested
      : FencedLine.code;

  FenceRole _add(String line) {
    _out.add(line);
    return _scanner.read(line);
  }

  void _opened({int moved = 0, bool glued = false}) {
    _moved = moved;
    _glued = glued;
    _astray = false;
    _hasCode = false;
    _inner = false;
  }

  bool _begin({int moved = 0}) {
    _opened(moved: moved);
    return true;
  }

  /// Whether all of [line] is a fence that opens code.
  bool _words(String line) {
    _endItem(line);
    if (!line.contains('```')) {
      return _add(line) == FenceRole.opening && _begin();
    }
    final after = _scanner.copy();
    if (after.read(line) == FenceRole.opening) {
      _out.add(line);
      _scanner = after;
      return _begin();
    }
    // Behind the marks that the line itself has, too.
    final (:depth, :offset, :indent, :content) = after.place(line);
    final begins = content.isEmpty ? _scanner.place(line) : null;
    final at = begins?.offset ?? offset;
    final far = begins?.indent ?? indent;
    final words = begins?.content ?? content;
    if (far > 3 && _fenceOpening.matchAsPrefix(words) != null) {
      _add('${line.substring(0, at)}$words');
      return _begin(moved: far);
    }
    if (fenceBehindWords.hasMatch(line) && !_closesSpan(line)) {
      _add(line.substring(0, line.lastIndexOf('```')));
      _add('${_scanner.margin}```');
      _opened(glued: true);
      return false;
    }
    _add(line);
    return false;
  }

  /// Whether [line] is the open fence's; else that is closed before it. One that
  /// waits changes nothing.
  bool _code(int index, String line) {
    final fence = _scanner.fence!;
    if (_scanner.inSection &&
        _first + index > _exampleTo &&
        FenceScanner.hasTag(line)) {
      final example = _isExample(index);
      if (_waitsFrom != null) return true;
      if (!example) {
        _closeBefore();
        return false;
      }
    }
    var (:depth, :offset, :indent, :content) = _scanner.place(line);
    if (fence.startsWith('`') &&
        _scanner.leavesItems(depth) &&
        content.trim().isNotEmpty) {
      _astray = _astray || _isAstray(index, content);
      if (_waitsFrom != null) return true;
      if (_astray) {
        line =
            line.substring(0, offset) +
            _scanner.itemMargin(depth) +
            line.substring(offset);
        (:depth, :offset, :indent, :content) = _scanner.place(line);
      }
    }
    final after = _scanner.copy();
    final role = after.read(line);
    if (role != FenceRole.code && role != FenceRole.closing) {
      _closeBefore();
      return false;
    }
    if (_moved == 0 && !line.contains('```')) {
      _hasCode |= content.trim().isNotEmpty;
      _out.add(line);
      _scanner = after;
      return true;
    }
    if (_moved > 0 && indent > 0) {
      final kept = indent > _moved ? indent - _moved : 0;
      indent = kept;
      line = '${line.substring(0, offset)}${' ' * kept}$content';
    }
    if (fence.startsWith('`')) {
      final alone = _fenceAlone.matchAsPrefix(content)?[0]?.trimRight();
      if (indent > 3 && alone != null && alone.length >= fence.length) {
        final next = _inner ? _Next.bare : _nextFrom(_first + index, index);
        if (_waitsFrom != null) return true;
        if (next != _Next.bare) {
          _add('${line.substring(0, offset)}$content');
          return true;
        }
        _inner = false;
      } else if (alone == null &&
          _fenceOpening.matchAsPrefix(content) != null) {
        _inner = true;
      }
      if (fence.length == 3 &&
          fenceBehindWords.hasMatch(content) &&
          !_listMarkBeforeFence.hasMatch(content) &&
          !_closesSpan(line)) {
        _add(line.substring(0, line.lastIndexOf('```')));
        _add('${_scanner.margin}```');
        return true;
      }
    }
    _hasCode |= content.trim().isNotEmpty;
    _add(line);
    return true;
  }

  /// Whether the tags from line [index] on are code: sections that begin and end
  /// before the fence that closes it. Else the model forgot that fence.
  bool _isExample(int index) {
    final ahead = _scanner.copy();
    for (var at = index; at < _lines.length; at++) {
      _linesRead++;
      if (_endsExample(ahead, _lines[at], at - index) case final ends?) {
        if (ends) _exampleTo = _first + at;
        return ends;
      }
    }
    if (_text == null) {
      _ahead = ahead;
      _waitsFrom = _first + index;
    }
    return false;
  }

  /// Whether [line], [behind] the first tag, closes the code around an example, or
  /// can't any more. Null if that may still come.
  static bool? _endsExample(FenceScanner ahead, String line, int behind) {
    final fence = ahead.fence!;
    final role = ahead.read(line);
    if (ahead.fence == null) {
      return role == FenceRole.closing && !ahead.inExample;
    }
    final opening = _fenceOpening.matchAsPrefix(ahead.place(line).content);
    return behind > farthestFence ||
            opening != null && opening[0]!.startsWith(fence)
        ? false
        : null;
  }

  /// Whether [content], line [index] and left of the open fence's item, is its
  /// code or closes it all the same.
  bool _isAstray(int index, String content) {
    final goesOn = !_hasCode || _out.last.trim().isNotEmpty;
    final closes = _fenceAlone.matchAsPrefix(content) != null;
    if (closes ? goesOn : !goesOn) return closes;
    final next = _nextFrom(_openedAt, index);
    if (_waitsFrom != null) return false;
    if (closes) return next != _Next.bare;
    return switch (next) {
      _Next.bare => true,
      _Next.opening || _Next.far => false,
      _Next.none => !_hasCode && _listMark.matchAsPrefix(content) == null,
    };
  }

  /// Has a list item end before [line] where it does: `package:markdown` takes
  /// any line behind one that isn't blank for more of the item.
  void _endItem(String line) {
    if (!_scanner.inContainer || _scanner.inParagraph || _out.last.isEmpty) {
      return;
    }
    final (:depth, :offset, :indent, :content) = _scanner.place(line);
    if (_scanner.leavesItems(depth) &&
        content.trim().isNotEmpty &&
        behindMarks.matchAsPrefix(_out.last)!.end < _out.last.length &&
        _listMark.matchAsPrefix(content) == null) {
      _add(line.substring(0, offset).trimRight());
    }
  }

  void _closeBefore() {
    var end = _out.length;
    while (behindMarks.matchAsPrefix(_out[end - 1])!.end ==
        _out[end - 1].length) {
      end--;
    }
    _out.insert(end, '${_scanner.margin}${_scanner.fence}');
    _scanner.close();
  }
}

/// Whether the backticks that end [line] close a code span of its own: an odd
/// number of runs of three come before them, and it begins with none.
bool _closesSpan(String line) {
  final end = line.lastIndexOf('```');
  var index = behindMarks.matchAsPrefix(line)!.end;
  if (line.startsWith('```', index)) return false;
  var runs = 0;
  while (index < end) {
    if (line.codeUnitAt(index) != 0x60) {
      index += 1;
      continue;
    }
    final start = index;
    while (index < end && line.codeUnitAt(index) == 0x60) {
      index += 1;
    }
    if (index - start == 3) runs += 1;
  }
  return runs.isOdd;
}
