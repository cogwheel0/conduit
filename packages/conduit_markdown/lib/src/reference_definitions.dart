/// Those of [lines], each shaped like `[label]: target` in [text] and in its
/// order, that are not words to show.
///
/// Right under a line of a paragraph Markdown reads no definition: such a line
/// goes on with the text, as in a log ("[10:30]: started"). There only one that
/// leads to a bare `#` is left out: an Open WebUI pipe marks an answer with
/// `[openai_responses:v2:reasoning:ID]: #` on the next line, wherever it is.
Iterable<RegExpMatch> definitionsToHide(
  String text,
  Iterable<RegExpMatch> lines,
) sync* {
  (int, bool)? above;
  for (final line in lines) {
    final inParagraph = continuesParagraph(text, line.start, above: above);
    above = (line.end, inParagraph);
    if (!inParagraph || _marker.hasMatch(line[0]!)) yield line;
  }
}

final _marker = RegExp(r'\]:[ \t]*#[ \t]*$');

/// The start of a line in a quote or a list, as a pattern.
const definitionContainers =
    r'(?: {0,3}(?:(?:>|(?:[-*+]|\d{1,9}[.)])[ \t])[ \t]*)+)?';

/// Whether the line that begins at [start] is the first of a list item or a
/// quote, which goes on with no paragraph above it.
bool beginsContainer(String text, int start) {
  if (_item.matchAsPrefix(text, start) != null) return true;
  if (_quote.matchAsPrefix(text, start) == null) return false;
  final above = start < 2 ? 0 : text.lastIndexOf('\n', start - 2) + 1;
  return start == 0 || _quote.matchAsPrefix(text, above) == null;
}

final _item = RegExp(r'[ \t>]*(?:[-*+]|\d{1,9}[.)])[ \t]');

/// Where the end of [text], still being written, begins that may become one of
/// [definitionsToHide]; null where nothing there can.
int? unfinishedDefinition(String text) {
  final match = _unfinished.firstMatch(text);
  if (match == null) return null;
  return _unfinishedMarker.hasMatch(match[0]!) ||
          beginsContainer(text, match.start) ||
          !continuesParagraph(text, match.start)
      ? match.start
      : null;
}

/// A name with nothing after it yet, or with an address and what may be its
/// title. Only one in round brackets goes on in the next line.
final _unfinished = RegExp(
  '^$definitionContainers'
  r' {0,3}\[(?:[^\]\n]*|[^\]\n]+\](?::[ \t]*(?:\n[ \t]*)?(?:<[^>\n]*|(?:<[^>\n]*>|[^\s<]\S*)'
  r'''(?:[ \t]+(?:"[^"\n]*"?|'[^'\n]*'?|\((?:[^)\n]|\n(?![ \t]*\n))*\)?)?)?'''
  r'[ \t]*)?)?)(?![\s\S])',
  multiLine: true,
);
final _unfinishedMarker = RegExp(r'\]:[ \t]*#?[ \t]*$');

/// Whether the line that begins at [start] stands right under a line of a
/// paragraph. [above] is where the definition before it ends, and whether that
/// one did.
bool continuesParagraph(String text, int start, {(int, bool)? above}) {
  var next = start;
  // An underline makes what is above it a heading, or else is text itself.
  var underlined = false;
  while (next > 0) {
    final end = next - 1;
    if (end == above?.$1) return above!.$2 != underlined;
    next = end == 0 ? 0 : text.lastIndexOf('\n', end - 1) + 1;
    final line = text.substring(next, end).replaceFirst(_quote, '');
    if (line.trim().isEmpty || _noParagraph.hasMatch(line)) return underlined;
    if (_underline.hasMatch(line)) {
      underlined = !underlined;
    } else if (!_setIn.hasMatch(line)) {
      return !underlined;
    }
    // Set in, it is code, or goes on with what is above.
  }
  return underlined;
}

final _quote = RegExp(r'^(?: {0,3}>[ \t]?)+', multiLine: true);
final _setIn = RegExp(r'^(?: {4}| {0,3}\t)');
final _underline = RegExp(r'^ {0,3}=+[ \t]*$');

/// A heading, a rule or an underline like one, a fence (or one that
/// `ConduitMarkdownPreprocessor` put away), a tag alone, or the end of a
/// section.
final _noParagraph = RegExp(
  r'^ {0,3}(?:#{1,6}(?:[ \t]|$)|-+[ \t]*$|'
  r'([-*_])(?:[ \t]*\1){2,}[ \t]*$|`{3}|~{3}|</?[a-zA-Z][^<>]*>[ \t]*$)|'
  '\u0001\u0000[ \\t]*\$|'
  r'(?:</(?:details|summary|think|thinking|reasoning|reason|thought)>|\|>|▷|-->)'
  r'[ \t]*$',
  caseSensitive: false,
);
