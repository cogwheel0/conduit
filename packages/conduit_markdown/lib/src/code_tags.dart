import 'package:markdown/markdown.dart' as md;

import 'escaped_text.dart' show unescapeStoredText;

final _tag = RegExp(r'&lt;(/?details)(?![\w-])', caseSensitive: false);
final _marked = RegExp(
  r'&(?:amp;)*#0060;/?details(?![\w-])',
  caseSensitive: false,
);

/// Whether [line] of code is escaped, and by [markedCode].
bool isMarkedCode(String line) =>
    line.contains('#0060;') && _marked.hasMatch(line);

/// A line of code that was [escaped], with its section tags as `&#0060;details`:
/// every reader of entities takes that for a `<`, and nobody writes it so.
///
/// Code is stored as it was written, and shown so. A line with a section's tag
/// can't be: were it no code to the parser, the tag would open a section. The
/// mark tells such a line from one that says `&lt;details` itself. One that has
/// the mark as it was written is escaped, too, so that taking it off is right for
/// every line that has it.
String markedCode(String escaped) =>
    escaped.replaceAllMapped(_tag, (match) => '&#0060;${match[1]}');

/// [code] as the model wrote it: each line with the mark without its escapes.
///
/// For the code that is shown, copied or run, and no Markdown any more: a tag
/// that comes out of it must not be parsed again.
String codeAsWritten(String code) => !code.contains('#0060;')
    ? code
    : [
        for (final line in code.split('\n'))
          isMarkedCode(line)
              ? unescapeStoredText(line.replaceAll('&#0060;', '&lt;'))
              : line,
      ].join('\n');

/// Gives the code blocks among [nodes], from the parser, their code as the model
/// wrote it ([codeAsWritten]).
void showCodeAsWritten(Iterable<md.Node> nodes) {
  for (final node in nodes) {
    if (node is! md.Element) continue;
    final children = node.children ?? const [];
    if (node.tag != 'pre') {
      showCodeAsWritten(children);
    } else if (children.firstOrNull case final md.Element code
        when code.textContent.contains('#0060;')) {
      final written = codeAsWritten(code.textContent);
      code.children!
        ..clear()
        ..add(md.Text(written));
    }
  }
}

/// A picture whose description is as it was written: the parser's own escapes it
/// for HTML, which the app doesn't make of it, and a `<` is then no other than a
/// `&lt;` in code.
class PictureSyntax extends md.ImageSyntax {
  @override
  md.Element createNode(
    String destination,
    String? title, {
    required List<md.Node> Function() getChildren,
  }) {
    final children = getChildren();
    return super.createNode(destination, title, getChildren: () => children)
      ..attributes['alt'] = [
        for (final child in children)
          (child is md.Element ? child.attributes['alt'] : null) ??
              child.textContent,
      ].join();
  }
}
