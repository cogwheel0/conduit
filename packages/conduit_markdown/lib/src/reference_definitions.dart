import 'package:markdown/markdown.dart' as md;

import 'linear_inline_syntaxes.dart' show conduitGitHubWebExtensionSet;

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
/// parser is asked about the line as it was written. Where it stops within what
/// was taken for code, all of it stays, for the parser that draws the text.
Iterable<({RegExpMatch line, int end})> definitionsToHide(
  String text,
  Iterable<RegExpMatch> lines, {
  String Function(String part)? asWritten,
}) sync* {
  (int, bool)? above;
  for (final line in lines) {
    final written = line[0]!;
    final length = continuesParagraph(text, line.start, above: above)
        ? null
        : _definitionIn(written, asWritten ?? (part) => part);
    above = (line.end, length != written.length);
    if (length != null || isPipeMarker(written)) {
      yield (line: line, end: line.start + (length ?? written.length));
    }
  }
}

/// How much of [line] is a definition to the parser: all of it, or its first line
/// if the next is no title. Null where it reads none, or ends in between.
int? _definitionIn(String line, String Function(String part) asWritten) {
  final document = md.Document(extensionSet: conduitGitHubWebExtensionSet);
  final source = asWritten(line).split('\n');
  final parser = md.BlockParser([
    for (final part in source) md.Line(part.replaceFirst(_containers, '')),
  ], document);
  const md.LinkReferenceDefinitionSyntax().parse(parser);
  if (document.linkReferences.isEmpty) return null;
  var read = source.length;
  for (; !parser.isDone; parser.advance()) {
    read--;
  }
  for (var end = 0; end <= line.length; end++) {
    end = line.indexOf('\n', end);
    if (end < 0) end = line.length;
    if ('\n'.allMatches(asWritten(line.substring(0, end))).length == read - 1) {
      return end;
    }
  }
  return null;
}

final _containers = RegExp(r'^[ \t>]+');

/// Whether [line] is what an Open WebUI pipe marks an answer with: hidden wherever
/// it stands.
bool isPipeMarker(String line) => _marker.hasMatch(line);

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
