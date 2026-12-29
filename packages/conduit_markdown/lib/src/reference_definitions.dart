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
/// One that the parser doesn't read as a definition is text, too, and so is what
/// it leaves of one, a next line that is no title: each goes up to its `end`.
///
/// Where something stands for the code in [text], [asWritten] puts it back: the
/// parser is asked about the line as it was written.
Iterable<({RegExpMatch line, int end})> definitionsToHide(
  String text,
  Iterable<RegExpMatch> lines, {
  String Function(String part)? asWritten,
}) sync* {
  (int, bool)? above;
  for (final line in lines) {
    final written = line[0]!;
    final left = continuesParagraph(text, line.start, above: above)
        ? null
        : _leftOf(asWritten?.call(written) ?? written);
    above = (line.end, left != 0);
    if (left != null) {
      final parts = written.split('\n');
      final after = parts.skip(parts.length - left);
      yield (
        line: line,
        end: after.fold(line.end, (end, part) => end - part.length - 1),
      );
    } else if (_marker.hasMatch(written)) {
      yield (line: line, end: line.end);
    }
  }
}

/// How many lines the parser leaves of a definition, which [line] may be with
/// what looks like a title on the next one, or null where it reads none.
int? _leftOf(String line) {
  final document = md.Document(withDefaultBlockSyntaxes: false);
  final parser = md.BlockParser([
    for (final part in line.split('\n'))
      md.Line(part.replaceFirst(_containers, '')),
  ], document);
  const md.LinkReferenceDefinitionSyntax().parse(parser);
  if (document.linkReferences.isEmpty) return null;
  var left = 0;
  for (; !parser.isDone; parser.advance()) {
    left++;
  }
  return left;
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
