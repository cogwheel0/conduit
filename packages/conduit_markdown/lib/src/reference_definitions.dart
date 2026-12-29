import 'package:markdown/markdown.dart' as md;

/// In a pattern for a definition, right after the `[` of its label: not a
/// footnote's name, whose text has the shape of an address when it is one word.
const notAFootnote = r'(?!\^[^\]\s]+\])';

/// Those of [lines], each shaped like `[label]: target` in [text] and in its
/// order, that are not words to show.
///
/// Right under a line of a paragraph Markdown reads no definition: such a line
/// goes on with the text, as in a log ("[10:30]: started"). There only one that
/// leads to a bare `#` is left out: an Open WebUI pipe marks an answer with
/// `[openai_responses:v2:reasoning:ID]: #` on the next line, wherever it is.
///
/// One that the parser doesn't read as a definition is text, too.
Iterable<RegExpMatch> definitionsToHide(
  String text,
  Iterable<RegExpMatch> lines,
) sync* {
  (int, bool)? above;
  for (final line in lines) {
    final inParagraph =
        continuesParagraph(text, line.start, above: above) ||
        !_isDefinition(line[0]!);
    above = (line.end, inParagraph);
    if (!inParagraph || _marker.hasMatch(line[0]!)) yield line;
  }
}

/// Whether the parser reads [line], with a title on the next one, as nothing
/// but a definition.
bool _isDefinition(String line) {
  final document = md.Document(withDefaultBlockSyntaxes: false);
  final parser = md.BlockParser([
    for (final part in line.split('\n'))
      md.Line(part.replaceFirst(_containers, '')),
  ], document);
  const md.LinkReferenceDefinitionSyntax().parse(parser);
  return parser.isDone && document.linkReferences.isNotEmpty;
}

final _containers = RegExp(r'^[ \t>]+');
final _marker = RegExp(r'\]:[ \t]*#[ \t]*$');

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

final _quote = RegExp(r'^(?: {0,3}>[ \t]?)+');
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
