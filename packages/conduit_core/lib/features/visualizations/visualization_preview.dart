/// How much of a visualization's HTML to show while it still streams, and
/// the repairs made to it before it runs, as Open WebUI 0.14.0's web client
/// makes them (`safeCut.ts`, `frame.ts`).
library;

final RegExp _partialEntity = RegExp(
  r'&(?:#[xX]?[\da-f]*|[a-z\d]*)$',
  caseSensitive: false,
);
final RegExp _rawTextTag = RegExp(
  r'^<\s*(script|style|textarea|title)(?=[\s/>])',
  caseSensitive: false,
);

/// The length of [source]'s longest prefix that ends outside any tag,
/// comment, character reference or raw-text element (`script`, `style`,
/// `textarea`, `title`), so a preview never asks the browser to repair a
/// partial attribute or style sheet (`findSafeCut`). A `<` starts a tag only
/// where HTML's tag-open state reads one; any other is text.
int visualizationSafeCut(String source) {
  var cursor = 0;
  var safe = 0;
  while (cursor < source.length) {
    if (source.codeUnitAt(cursor) == 0x26 /* & */ &&
        _partialEntity.matchAsPrefix(source, cursor) != null) {
      break;
    }
    if (source.codeUnitAt(cursor) != 0x3C /* < */ ) {
      safe = ++cursor;
      continue;
    }
    if (cursor + 1 == source.length) break;
    if (!_opensTag(source.codeUnitAt(cursor + 1))) {
      safe = ++cursor;
      continue;
    }
    if (source.startsWith('<!--', cursor)) {
      final end = _commentEnd(source, cursor);
      if (end < 0) break;
      cursor = safe = end;
      continue;
    }
    if (source.startsWith('<![CDATA[', cursor)) {
      final end = source.indexOf(']]>', cursor + 9);
      if (end < 0) break;
      cursor = safe = end + 3;
      continue;
    }
    var end = cursor + 1;
    String? quote;
    for (; end < source.length; end++) {
      final c = source[end];
      if (quote != null) {
        if (c == quote) quote = null;
      } else if (c == '"' || c == "'") {
        quote = c;
      } else if (c == '>') {
        break;
      }
    }
    if (end == source.length) break;
    final tag = _rawTextTag.firstMatch(source.substring(cursor, end + 1));
    if (tag != null) {
      final close = RegExp(
        '</${tag.group(1)}\\s*>',
        caseSensitive: false,
      ).allMatches(source, end + 1).firstOrNull;
      if (close == null) break;
      end = close.end - 1;
    }
    cursor = safe = end + 1;
  }
  return safe;
}

/// Whether a `<` followed by [next] opens a tag: an ASCII letter, `/`, `!`
/// or `?`.
bool _opensTag(int next) {
  final lower = next | 0x20;
  return (lower >= 0x61 /* a */ && lower <= 0x7A /* z */ ) ||
      next == 0x2F /* / */ ||
      next == 0x21 /* ! */ ||
      next == 0x3F /* ? */;
}

/// Where the comment that opens at [start] (`<!--`) ends, just past it; -1
/// while it is still open. `<!-->` and `<!--->` end at once, as HTML reads
/// them.
int _commentEnd(String source, int start) {
  final body = start + 4;
  if (source.startsWith('>', body)) return body + 1;
  if (source.startsWith('->', body)) return body + 2;
  final end = source.indexOf('-->', body);
  return end < 0 ? -1 : end + 3;
}

/// [html] up to its [visualizationSafeCut].
String visualizationPreviewHtml(String html) =>
    html.substring(0, visualizationSafeCut(html));

final RegExp _htmlFence = RegExp(
  r'^\s*```(?:html)?[ \t]*\r?\n([\s\S]*?)\r?\n```\s*$',
  caseSensitive: false,
);
final RegExp _scriptOrComment = RegExp(r'<script\b|<!--', caseSensitive: false);
final RegExp _scriptOpener = RegExp(
  r'''<script\b(?:[^>"']|"[^"]*"|'[^']*')*>''',
  caseSensitive: false,
);
final RegExp _scriptCloser = RegExp(r'</script\s*>', caseSensitive: false);
final RegExp _scriptFence = RegExp(
  r'^\s*```(?:javascript|js)?[ \t]*\r?\n([\s\S]*?)\r?\n```\s*$',
  caseSensitive: false,
);

/// [html] without the Markdown fences models sometimes wrap a visualization
/// or a script in it (`repairVisualizationHtml`). Open WebUI also mends one
/// stray or missing delimiter in a script with a JavaScript parser, which is
/// not done here: such a script fails in the frame and says so.
///
/// Script elements are read once, in order, past comments, and reading
/// stops at the first comment or opening tag that never ends, or script
/// that is never closed: trying each later tag again, as one pattern over
/// the whole HTML does, takes time that grows with the square of the HTML's
/// length.
String repairVisualizationHtml(String html) {
  final source = html.replaceFirstMapped(
    _htmlFence,
    (match) => match.group(1)!,
  );
  final repaired = StringBuffer();
  var cursor = 0;
  var scan = 0;
  while (true) {
    final start = _scriptOrComment.allMatches(source, scan).firstOrNull;
    if (start == null) break;
    if (start[0] == '<!--') {
      scan = _commentEnd(source, start.start);
      if (scan < 0) break;
      continue;
    }
    final opener = _scriptOpener.matchAsPrefix(source, start.start);
    if (opener == null) break;
    final closer = _scriptCloser.allMatches(source, opener.end).firstOrNull;
    if (closer == null) break;
    repaired
      ..write(source.substring(cursor, opener.end))
      ..write(
        source
            .substring(opener.end, closer.start)
            .replaceFirstMapped(_scriptFence, (fence) => fence.group(1)!),
      )
      ..write(closer[0]);
    cursor = scan = closer.end;
  }
  return (repaired..write(source.substring(cursor))).toString();
}
