import 'fences.dart';

/// A line whose words have a fence behind them.
final fenceBehindWords = RegExp(r'[^`\s][ \t]*```\s*$');
final _listMarkBeforeFence = RegExp(r'^(?:[-*+]|\d{1,9}[.)])[ \t]+`');
final _fenceAlone = RegExp(r'`{3,}\s*$');
final _fenceOpening = RegExp(r'`{3,}[^`]*$');
final _behindMarks = RegExp(r'(?:[ \t]|>|&gt;|[-*+][ \t]|\d{1,9}[.)][ \t])*');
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
/// * a fence never closed, which is closed where its container ends.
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
  FenceScanner _scanner = FenceScanner();
  String _before = '';

  /// The lines of the block that is open, or whose end a fence further on can
  /// still have a say in.
  final _held = <String>[];
  var _ahead = FenceScanner();
  var _left = false;

  /// The first of the held lines that a wait for a fence further on is counted
  /// from, if what one of them is hangs on such a fence.
  int? _waitsFrom;

  /// Whether nothing further on can change what the lines so far are, and no
  /// fence is open.
  bool get settled => _held.isEmpty;

  /// The list items and quotes that are open once it is [settled].
  FenceScanner get containers => _scanner;

  /// Takes in [line], and gives the lines that are settled by it: itself, those
  /// that waited for it, or none.
  List<(String, FencedLine)> add(String line) {
    final hasFence = _hasFence(line);
    if (_held.isEmpty) {
      if (!hasFence) {
        _scanner.read(line);
        _before = line;
        return [(line, FencedLine.none)];
      }
      _ahead = _scanner.copy();
      _left = false;
      _waitsFrom = null;
    }
    _held.add(line);
    final fence = _ahead.fence;
    final role = _ahead.read(line);
    final leaves = role == FenceRole.none && fence != null;
    // Any other line leaves the block as it is.
    final waitsFrom = _waitsFrom;
    final tells = waitsFrom != null
        ? line.contains('```') || _held.length - 1 - waitsFrom > farthestFence
        : leaves && !_left || hasFence && _canClose(line, fence, role);
    if (!tells) return const [];

    final repair = _FenceRepair.after(_held, _scanner.copy(), _before);
    final lines = repair.run().lines;
    if (repair._waitsFrom != null || repair._scanner.fence != null) {
      _waitsFrom = repair._waitsFrom;
      _ahead = repair._scanner.copy();
      _left = _ahead.fence == null;
      return const [];
    }
    _scanner = repair._scanner;
    _before = line;
    final settled = [
      for (final (index, held) in _held.indexed) (held, lines[index]),
    ];
    _held.clear();
    return settled;
  }

  /// Whether [line], which holds a fence and is [role] to the open [fence], can
  /// close that: in words, or indented too far, only as many backticks can.
  bool _canClose(String line, String? fence, FenceRole role) =>
      fence == null ||
      role != FenceRole.code ||
      fence.startsWith('`') && line.contains(fence);
}

/// The next fence behind a line. None is one that may still come, and far one that
/// is too far to have a say, if there is one.
enum _Next { none, far, bare, opening }

final class _FenceRepair {
  _FenceRepair(String text, this._sections)
    : _text = text,
      _lines = text.split('\n'),
      _scanner = FenceScanner(sections: _sections == null);

  /// [_lines] behind the line [before], which [_scanner] has read.
  _FenceRepair.after(this._lines, this._scanner, String before)
    : _text = '',
      _sections = null {
    _out.add(before);
  }

  final String _text;
  final List<String> _lines;
  final _out = <String>[];
  final Map<int, int>? _sections;
  final FenceScanner _scanner;

  /// The first line that a wait for a fence behind the last line is counted
  /// from, if what a line is hangs on one.
  int? _waitsFrom;

  /// The line of the open fence.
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

  /// The next fence behind each line, and where it is. No line further on has a
  /// say, so that an answer still being written changes little of what it has.
  late final List<({_Next fence, int at})> _next = () {
    final next = List.filled(_lines.length, (fence: _Next.none, at: 0));
    for (var index = _lines.length - 2; index >= 0; index--) {
      final line = _lines[index + 1];
      final at = _behindMarks.matchAsPrefix(line)!.end;
      next[index] = !line.contains('```')
          ? next[index + 1]
          : _fenceAlone.matchAsPrefix(line, at) != null ||
                fenceBehindWords.hasMatch(line)
          ? (fence: _Next.bare, at: index + 1)
          : _fenceOpening.matchAsPrefix(line, at) != null
          ? (fence: _Next.opening, at: index + 1)
          : next[index + 1];
    }
    return next;
  }();

  /// The next fence behind line [index], as line [from] sees it.
  _Next _nextFrom(int from, int index) {
    final (:fence, :at) = _next[index];
    final last = fence == _Next.none ? _lines.length - 1 : at;
    return last - from > farthestFence ? _Next.far : fence;
  }

  void _waitFrom(int line) {
    final first = _waitsFrom;
    if (first == null || line < first) _waitsFrom = line;
  }

  FencedText run() {
    final roles = List<FencedLine>.filled(_lines.length, FencedLine.none);
    final indented = <int>{};
    final sections = <int, int>{};
    for (var index = 0; index < _lines.length; index++) {
      final line = _lines[index];
      if (_scanner.fence != null && _code(index, line)) {
        roles[index] = _role;
        continue;
      }
      _openedAt = index;
      if (_sections?[index] case final last?) {
        sections[index] = last;
        _out.addAll(_lines.getRange(index, last + 1));
        _scanner.reset();
        index = last;
        continue;
      }
      final glued = _glued;
      _glued = false;
      if (_words(line)) {
        roles[index] = _role;
      } else if (_glued) {
        roles[index] = FencedLine.words;
      } else {
        _glued = glued;
        if (_scanner.inIndentedCode) indented.add(index);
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
      text: text == _text ? _text : text,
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
      _add(line);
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

  /// Whether [line] is the open fence's; else that is closed before it.
  bool _code(int index, String line) {
    final fence = _scanner.fence!;
    var (:depth, :offset, :indent, :content) = _scanner.place(line);
    if (fence.startsWith('`') &&
        _scanner.leavesItems(depth) &&
        content.trim().isNotEmpty) {
      _astray |= _isAstray(index, content);
      if (_astray) {
        line =
            line.substring(0, offset) +
            _scanner.itemMargin(depth) +
            line.substring(offset);
        (:depth, :offset, :indent, :content) = _scanner.place(line);
      }
    }
    if (_scanner.copy().read(line) case final role
        when role != FenceRole.code && role != FenceRole.closing) {
      _closeBefore();
      return false;
    }
    if (_moved > 0 && indent > 0) {
      final kept = indent > _moved ? indent - _moved : 0;
      indent = kept;
      line = '${line.substring(0, offset)}${' ' * kept}$content';
    }
    if (fence.startsWith('`')) {
      final alone = _fenceAlone.matchAsPrefix(content)?[0]?.trimRight();
      if (indent > 3 && alone != null && alone.length >= fence.length) {
        final next = _nextFrom(index, index);
        if (!_inner && next != _Next.bare) {
          if (next == _Next.none) _waitFrom(index);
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

  /// Whether [content], line [index] and left of the open fence's item, is its
  /// code or closes it all the same.
  bool _isAstray(int index, String content) {
    final goesOn = !_hasCode || _out.last.trim().isNotEmpty;
    final next = _nextFrom(_openedAt, index);
    final closes = _fenceAlone.matchAsPrefix(content) != null;
    if (closes ? goesOn : !goesOn) return closes;
    if (next == _Next.none) _waitFrom(_openedAt);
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
        _behindMarks.matchAsPrefix(_out.last)!.end < _out.last.length &&
        _listMark.matchAsPrefix(content) == null) {
      _add(line.substring(0, offset).trimRight());
    }
  }

  void _closeBefore() {
    var end = _out.length;
    while (_behindMarks.matchAsPrefix(_out[end - 1])!.end ==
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
  var index = _behindMarks.matchAsPrefix(line)!.end;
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
