import 'markdown_code_regions.dart' show offsetsInCode;
import 'math_spans.dart';

/// Where a definition line `[name]: address "title"` leads, both as written.
typedef Reference = ({String address, String title});

/// A name as Markdown compares them.
String referenceName(String label) =>
    label.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase().toUpperCase();

/// [text] with each link that names one of [references], by [referenceName], as
/// a link with that address of its own: a renderer that reads an answer block by
/// block finds no definition in another one. No picture, footnote, checkbox, tag
/// or line of indented code is changed. [unmask] gives the code that stands masked in a name.
///
/// A number alone (`[1]`) keeps its brackets as the link's words: only the
/// renderer knows whether a source has it.
///
/// With [wordsOnly] such a link is its words, and a number stays as it is.
String linkByReference(
  String text,
  Map<String, Reference> references, {
  required String Function(String) unmask,
  required bool wordsOnly,
}) {
  if (references.isEmpty || !text.contains('[')) return text;
  // An index in a formula is no link.
  final math = MathTokenizer();
  final prose = text.contains(r'$') || text.contains(r'\')
      ? tokenizeMathOutsideDetailsTags(math, text)
      : text;

  Reference? named(String label) => label.length > 999
      ? null
      : references[referenceName(unmask(math.restore(label)))];

  final code = _bracketsInCode(prose);
  final out = StringBuffer();
  var written = 0;
  var tagBudget = _tagBudget;
  final open = <_Bracket>[];
  var index = 0;
  while (index < prose.length) {
    switch (prose.codeUnitAt(index)) {
      case 0x5C: // Backslash
        index += 2;
        continue;
      case 0x3C when tagBudget > 0: // <
        final (:end, :read) = _afterTag(prose, index, tagBudget);
        tagBudget -= read;
        if (end != null) {
          index = end;
          continue;
        }
      case 0x0A: // No link goes past its paragraph.
        final blank = _blankLine.matchAsPrefix(prose, index);
        if (blank != null) open.clear();
      case 0x5B when code.contains(index): // [
        final end = prose.indexOf('\n', index);
        index = end < 0 ? prose.length : end;
        continue;
      case 0x5B:
        if (open.isNotEmpty) open.last.holdsBrackets = true;
        open.add(
          _Bracket(
            index,
            picture:
                index > 0 &&
                prose[index - 1] == '!' &&
                !_escapedAt(prose, index - 1),
          ),
        );
      case 0x5D when open.isNotEmpty: // ]
        final bracket = open.removeLast();
        var end = index + 1;
        final inline = _inlineTarget.matchAsPrefix(prose, index);
        Reference? reference;
        var byItself = false;
        if (inline != null) {
          end = inline.end;
        } else {
          final full = _label.matchAsPrefix(prose, end);
          final given = full?[1];
          final own = bracket.holdsBrackets
              ? null
              : prose.substring(bracket.start + 1, index);
          if (given == null ||
              given.trim().isEmpty ||
              // Two numbers side by side are two of them.
              own != null &&
                  _numbers.hasMatch(given) &&
                  _numbers.hasMatch(own)) {
            if (own != null && _names(prose, bracket.start, end, own)) {
              reference = named(own);
              byItself = reference != null;
            }
            if (reference != null && given != null && given.trim().isEmpty) {
              end = full!.end;
            }
          } else {
            reference = given.startsWith('^') ? null : named(given);
            if (reference != null) end = full!.end;
          }
        }
        if (inline == null &&
            (reference == null || bracket.holdsLink && !bracket.picture)) {
          // With a link in it already, the name after it is one of its own.
          break;
        }
        if (!bracket.picture) {
          if (reference != null) {
            final words = prose.substring(bracket.start + 1, index);
            final number = byItself && _numbers.hasMatch(words);
            out.write(prose.substring(written, bracket.start));
            if (wordsOnly) {
              out.write(number ? '[$words]' : words);
            } else {
              final (:address, :title) = reference;
              out.write(
                '[${number ? '[$words]' : words}]'
                '($address${title.isEmpty ? '' : ' $title'})',
              );
            }
            written = end;
          }
          for (final outer in open.reversed) {
            if (outer.holdsLink) break;
            outer.holdsLink = true;
          }
        }
        index = end;
        continue;
    }
    index++;
  }
  if (written == 0) return text;
  out.write(prose.substring(written));
  return math.restore(out.toString());
}

/// [address] and [title] of a definition line, as an inline link has them. Null
/// for an address that no link can have.
Reference? inlineReference(String address, String title) {
  var target = address;
  if (target.startsWith('<')) {
    if (!target.endsWith('>') || target.length < 3) return null;
    target = target.substring(1, target.length - 1);
    if (target.trim().isEmpty || target.contains('<')) return null;
  }
  return (
    address: target.replaceAllMapped(_notInAddress, (match) {
      final char = match[0]!;
      return Uri.encodeComponent(char[char.length - 1])
          .replaceAll('(', '%28')
          .replaceAll(')', '%29');
    }),
    title: title
        .replaceAll(_lineBreaks, ' ')
        .replaceAllMapped(
          _inTitle,
          (match) => match[0]!.length == 1 ? '\\${match[0]}' : match[0]!,
        ),
  );
}

/// What would end the address, or the cell of a table it stands in.
final _notInAddress = RegExp(r'\\?[()|]|[ \t]');
final _lineBreaks = RegExp(r'\s*\n\s*');

/// A bar as well, and a bracket within the brackets of a title.
final _inTitle = RegExp(r'\\.|\||(?<!^)\(');
final _blankLine = RegExp(r'\n[ \t]*(?:\n|$)');
final _label = RegExp(r'\[((?:[^\[\]\\]|\\.)*)\]', dotAll: true);
final _inlineTarget = RegExp(
  r'''\]\([ \t\n]*(?:<[^<>\n]*>|(?:[^\s()\\<]|\\.|\((?:[^\s()\\]|\\.)*\))*)'''
  r'''(?:[ \t\n]+(?:"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|'''
  r'''\((?:[^()\\]|\\.)*\)))?[ \t\n]*\)''',
);

/// What cites sources, as `CitationParser` reads it.
final _numbers = RegExp(r'^\d+(?:#[^,\]\s]+)?(?:,\s*\d+(?:#[^,\]\s]+)?)*$');
final _listMarker = RegExp(r'^[ \t>]*(?:[-*+]|\d{1,9}[.)])[ \t]+$');
final _lineStart = RegExp(r'^[ \t>]*$');

/// The first bracket of each line of [text] that is indented code, in a list or
/// a quote too. The parser is asked only where a line is set in that far.
Set<int> _bracketsInCode(String text) {
  final deep = <int>[];
  for (var at = text.indexOf('['); at >= 0;) {
    var start = at;
    while (start > 0 && text.codeUnitAt(start - 1) != 0x0A) {
      start--;
    }
    if (_mayBeCode.matchAsPrefix(text, start) != null) deep.add(at);
    final end = text.indexOf('\n', at);
    at = end < 0 ? -1 : text.indexOf('[', end);
  }
  return deep.isEmpty
      ? const {}
      // A block of code put away ends a paragraph, as a heading does.
      : offsetsInCode(
          text.replaceAllMapped(
            _blockPutAway,
            (block) => '# '.padRight(block[0]!.length, 'x'),
          ),
          deep,
          blocksOnly: true,
        );
}

final _mayBeCode = RegExp(r'(?:[>*+\-\d.)]| (?!   ))*(?: {4}| {0,3}\t)');
final _blockPutAway = RegExp('\u0000[^\u0000\\n]*\u0001\u0000');

/// Whether the bracket at [start], up to [end], can name a definition by its
/// own [words].
bool _names(String text, int start, int end, String words) {
  if (words.startsWith('^') ||
      start > 0 && text[start - 1] == '^' && _numbers.hasMatch(words)) {
    return false;
  }
  // Only a short start of a line can be one of these.
  var from = start;
  while (from > 0 && text.codeUnitAt(from - 1) != 0x0A) {
    if (start - from-- > 40) return true;
  }
  final line = text.substring(from, start);
  // A definition the parser reads by itself, or a checkbox.
  if (end < text.length && text[end] == ':' && _lineStart.hasMatch(line)) {
    return false;
  }
  return !((words == 'x' || words == 'X') && _listMarker.hasMatch(line));
}

/// Aggregate cap on looking for the ends of tags in one text, so that many
/// without one cost no quadratic time.
const _tagBudget = 1024 * 1024;

/// Where the tag at [start] ends, null for none, and how much was read.
({int? end, int read}) _afterTag(String text, int start, int budget) {
  final first = start + 1 < text.length ? text.codeUnitAt(start + 1) : 0;
  final letter = first | 0x20;
  if (first != 0x2F && (letter < 0x61 || letter > 0x7A)) {
    return (end: null, read: 1);
  }
  int? quote;
  final last = start + budget < text.length ? start + budget : text.length;
  for (var index = start + 1; index < last; index++) {
    final unit = text.codeUnitAt(index);
    if (quote != null) {
      if (unit == quote) quote = null;
    } else if (unit == 0x22 || unit == 0x27) {
      // Only after an equals sign: elsewhere it is an apostrophe.
      if (text.codeUnitAt(index - 1) == 0x3D) quote = unit;
    } else if (unit == 0x3E) {
      return (end: index + 1, read: index - start);
    } else if (unit == 0x3C ||
        unit == 0x0A && _blankLine.matchAsPrefix(text, index) != null) {
      return (end: null, read: index - start);
    }
  }
  return (end: null, read: last - start);
}

bool _escapedAt(String text, int index) {
  var slashes = 0;
  while (index - slashes > 0 && text[index - slashes - 1] == r'\') {
    slashes++;
  }
  return slashes.isOdd;
}

class _Bracket {
  _Bracket(this.start, {required this.picture});

  final int start;
  final bool picture;
  bool holdsBrackets = false;
  bool holdsLink = false;
}
