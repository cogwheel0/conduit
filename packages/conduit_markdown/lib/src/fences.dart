/// Where fenced code begins and ends, in list items and quotes too, as
/// CommonMark reads it: the one rule for it, whoever asks.
library;

/// What a line is to the fences around it.
enum FenceRole { none, opening, code, closing }

/// A list item or a quote that is open.
typedef _Container = ({bool quote, int width});

/// A place in a line, behind the marks of some containers. [base] is the column
/// their content begins at, which can be inside the tab at [offset].
typedef _Place = ({int offset, int column, int base});

final _sectionOpening = RegExp(
  r'[^\S\t]{0,3}<details(?:\s[^>]*)?(?:>|$)',
  caseSensitive: false,
);
final _sectionTag = RegExp(r'</?details(?![\w-])', caseSensitive: false);
final _marker = RegExp(r'(?:[-*+]|(\d{1,9})[.)])(?=[ \t]|$)');
final _opening = RegExp(r'(?:(`{3,})[^`]*|(~{3,}).*)$');
final _run = RegExp(r'(?:`+|~+)(?=[ \t]*$)');
final _heading = RegExp(r'#{1,6}(?:[ \t]|$)');
final _rule = RegExp(r'([-*_])[ \t]*(?:\1[ \t]*){2,}$');
final _underline = RegExp(r'(?:=+|-+)[ \t]*$');

/// Reads a text line by line, and says of each what it is to a fence.
///
/// A `<details>` section stands by itself, and its body is stored escaped, so a
/// quote's mark can be `&gt;` there. Without [sections] a tag is a word.
final class FenceScanner {
  FenceScanner({this.sections = true});

  FenceScanner._(FenceScanner other)
    : _open = [...other._open],
      _paragraph = other._paragraph,
      _inCodeByIndent = other._inCodeByIndent,
      sections = other.sections,
      _depth = other._depth,
      _fenceDepth = other._fenceDepth,
      _sectionEnd = other._sectionEnd,
      _fence = other._fence;

  /// How many quotes and items are followed into each other, as each costs a look
  /// at the rest of the line. Nobody means more, and what is in them is no code
  /// here.
  static const _deepest = 128;

  List<_Container> _open = [];
  bool _paragraph = false;
  bool _indentedCode = false;

  /// Whether code by its indent goes on if the next line has that, too: over
  /// blank lines.
  bool _inCodeByIndent = false;
  final bool sections;

  /// How many sections are open, and how many were as the fence was opened.
  int _depth = 0;
  int _fenceDepth = 0;
  String? _fence;

  /// Where in the last line the section ended that was open, behind its tag.
  int? get sectionEnd => _sectionEnd;
  int? _sectionEnd;

  /// This, to read on without it.
  FenceScanner copy() => FenceScanner._(this);

  /// The backticks or tildes that opened the code the next line stands in.
  String? get fence => _fence;

  /// How many list items and quotes are open, one in the other.
  int get containers => _open.length;

  /// Whether a list item or a quote is open.
  bool get inContainer => _open.isNotEmpty;

  /// Whether the last line was code by its indent alone, in its container.
  bool get inIndentedCode => _indentedCode;

  /// Whether the last line was a paragraph's, which goes on in the next one
  /// wherever that begins.
  bool get inParagraph => _paragraph;

  /// Begins a line in the containers that are open.
  String get margin => [
    for (final container in _open)
      container.quote ? (inSection ? '&gt; ' : '> ') : ' ' * container.width,
  ].join();

  /// Whether a section is open.
  bool get inSection => _depth > 0;

  /// Whether a section that began in the code now open, or closed last, still is
  /// open.
  bool get inExample => _depth > _fenceDepth;

  /// Ends what is open but sections.
  void reset() {
    _fence = null;
    _open = [];
    _paragraph = false;
    _inCodeByIndent = false;
  }

  /// Ends the code that is open.
  void close() => _fence = null;

  /// Of [line]: how many of the open containers it is in, where their content
  /// begins, how far that is indented, and the content.
  ({int depth, int offset, int indent, String content}) place(String line) {
    final (depth, place) = _enter(line);
    final (indent, offset) = _indent(line, place);
    return (
      depth: depth,
      offset: place.offset,
      indent: indent,
      content: line.substring(offset),
    );
  }

  /// Whether a line in [depth] of the open containers has left only list items.
  bool leavesItems(int depth) =>
      depth < _open.length && !_open.skip(depth).any((it) => it.quote);

  /// The spaces that put a line in [depth] of the open containers, list items
  /// from there on, into all of them.
  String itemMargin(int depth) =>
      _open.skip(depth).map((it) => ' ' * it.width).join();

  FenceRole read(String line) {
    final role = _read(line);
    _inCodeByIndent = _indentedCode || _inCodeByIndent && line.trim().isEmpty;
    return role;
  }

  FenceRole _read(String line) {
    _indentedCode = false;
    _sectionEnd = null;
    if (sections && line.contains('<') && _readTags(line)) {
      return FenceRole.none;
    }
    var (depth, place) = _enter(line);
    if (_fence case final fence?) {
      if (depth == _open.length) {
        final (indent, offset) = _indent(line, place);
        final run = indent > 3 ? null : _run.matchAsPrefix(line, offset)?[0];
        if (run == null || run[0] != fence[0] || run.length < fence.length) {
          return FenceRole.code;
        }
        _fence = null;
        return FenceRole.closing;
      }
      // Its container ends, and the code with it.
      _fence = null;
      _paragraph = false;
    }

    var lazy = _paragraph && depth < _open.length;
    final siblings = !lazy;
    void enter(_Container? container) {
      _open.length = depth;
      if (container != null) {
        _open.add(container);
        depth++;
      }
      lazy = false;
      _paragraph = false;
    }

    while (true) {
      final (indent, offset) = _indent(line, place);
      if (offset == line.length) {
        // Blank: an item goes on, a quote without its mark doesn't.
        _open.length = depth;
        _paragraph = false;
        return FenceRole.none;
      }
      if (depth == _deepest) {
        _paragraph = true;
        return FenceRole.none;
      }
      if (indent > 3) {
        _indentedCode = !_paragraph;
        if (!_paragraph) _open.length = depth;
        return FenceRole.none;
      }
      final mark = _quoteMark(line, offset);
      if (mark > 0) {
        enter((quote: true, width: 0));
        place = _afterQuote(line, offset, mark, place, indent);
        continue;
      }
      final opening = _opening.matchAsPrefix(line, offset);
      if (opening != null) {
        enter(null);
        _fence = opening[1] ?? opening[2];
        _fenceDepth = _depth;
        return FenceRole.opening;
      }
      if (_rule.matchAsPrefix(line, offset) != null) {
        if (_paragraph &&
            !lazy &&
            _underline.matchAsPrefix(line, offset) != null) {
          _paragraph = false;
          return FenceRole.none;
        }
        enter(null);
        return FenceRole.none;
      }
      final item = _marker.matchAsPrefix(line, offset);
      if (item != null) {
        final after = (
          offset: item.end,
          column: place.base + indent + item.end - offset,
          base: place.base + indent + item.end - offset,
        );
        final (gap, content) = _indent(line, after);
        final empty = content == line.length;
        // One in the middle of a paragraph has something in it, and begins
        // with 1 but in another item, as the parser has it.
        final interrupts = _paragraph && siblings;
        final nested = _open.isNotEmpty && !_open.last.quote;
        if (!interrupts ||
            !empty && (nested || item[1] == null || item[1] == '1')) {
          final space = empty || gap > 4 ? 1 : gap;
          enter((quote: false, width: indent + item.end - offset + space));
          place = _skip(line, after, space);
          continue;
        }
      }
      if (_heading.matchAsPrefix(line, offset) != null) {
        enter(null);
        return FenceRole.none;
      }
      if (_paragraph &&
          !lazy &&
          _underline.matchAsPrefix(line, offset) != null) {
        _paragraph = false;
        return FenceRole.none;
      }
      if (!lazy) _open.length = depth;
      _paragraph = true;
      return FenceRole.none;
    }
  }

  /// Whether [line] has a tag that may begin or end a section.
  static bool hasTag(String line) =>
      line.contains('<') && _sectionTag.hasMatch(line);

  /// Whether [line] begins or ends a section. Code goes on over the tags of one
  /// that begins in it, and ends with the section it is in.
  bool _readTags(String line) {
    // In code, unless its container ends in this line, and the code with it.
    if (_fence != null &&
        _fenceDepth == 0 &&
        _enter(line).$1 == _open.length) {
      return false;
    }
    if (!inSection &&
        (_sectionOpening.matchAsPrefix(line) == null ||
            _inCodeByIndent && place(line).indent > 3)) {
      return false;
    }
    if (_fenceDepth == 0) _fence = null;
    var found = false;
    var ends = _fence == null;
    for (final tag in _sectionTag.allMatches(line)) {
      final wasOpen = inSection;
      _depth += line.startsWith('/', tag.start + 1) ? -1 : 1;
      if (_depth < 0) _depth = 0;
      if (wasOpen && !inSection) {
        final end = line.indexOf('>', tag.end);
        _sectionEnd = end < 0 ? line.length : end + 1;
      }
      ends |= _depth < _fenceDepth;
      found = true;
    }
    if (found && ends) reset();
    return found && ends;
  }

  (int, _Place) _enter(String line) {
    _Place place = (offset: 0, column: 0, base: 0);
    for (final (depth, container) in _open.indexed) {
      final (indent, offset) = _indent(line, place);
      if (container.quote) {
        final mark = indent > 3 ? 0 : _quoteMark(line, offset);
        if (mark == 0) return (depth, place);
        place = _afterQuote(line, offset, mark, place, indent);
      } else if (indent >= container.width || offset == line.length) {
        place = _skip(line, place, container.width);
      } else {
        return (depth, place);
      }
    }
    return (_open.length, place);
  }

  int _quoteMark(String line, int offset) => line.startsWith('>', offset)
      ? 1
      : inSection && line.startsWith('&gt;', offset)
      ? 4
      : 0;

  _Place _afterQuote(
    String line,
    int offset,
    int mark,
    _Place before,
    int indent,
  ) {
    final column = before.base + indent + 1;
    final place = (offset: offset + mark, column: column, base: column);
    return _indent(line, place).$1 > 0 ? _skip(line, place, 1) : place;
  }

  /// How far what is behind [place] is indented, and where it begins.
  static (int, int) _indent(String line, _Place place) {
    var column = place.column;
    var offset = place.offset;
    for (; offset < line.length; offset++) {
      final unit = line.codeUnitAt(offset);
      if (unit == 0x20) {
        column++;
      } else if (unit == 0x09) {
        column += 4 - column % 4;
      } else {
        break;
      }
    }
    return (column - place.base, offset);
  }

  /// [place], [columns] of its indent further.
  static _Place _skip(String line, _Place place, int columns) {
    final base = place.base + columns;
    var column = place.column;
    var offset = place.offset;
    while (offset < line.length && column < base) {
      final unit = line.codeUnitAt(offset);
      if (unit != 0x20 && unit != 0x09) break;
      final next = unit == 0x20 ? column + 1 : column + 4 - column % 4;
      if (next > base) break;
      column = next;
      offset++;
    }
    return (offset: offset, column: column, base: base);
  }
}

/// Which of [lines] belong to fenced code, its fences included, wherever it is.
List<bool> fencedLines(List<String> lines, {bool sections = true}) => [
  for (final role in fenceRoles(lines, sections: sections))
    role != FenceRole.none,
];

/// What each of [lines] is to a fence.
List<FenceRole> fenceRoles(List<String> lines, {bool sections = true}) {
  if (!lines.any((line) => line.contains('```') || line.contains('~~~'))) {
    return List<FenceRole>.filled(lines.length, FenceRole.none);
  }
  final scanner = FenceScanner(sections: sections);
  return [
    for (final line in lines)
      scanner.read(
        line.endsWith('\r') ? line.substring(0, line.length - 1) : line,
      ),
  ];
}
