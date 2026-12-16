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
    final end = _markupEnd(source, cursor);
    if (end < 0) break;
    cursor = safe = end;
  }
  return safe;
}

/// Where the markup that opens at [start], a `<` that opens a tag
/// ([_opensTag]), ends, just past it: a comment, a CDATA section, a tag
/// with its quoted attributes, or a raw-text element (`script`, `style`,
/// `textarea`, `title`) through its closing tag; -1 while it is still open.
/// [onScript] is told where a script element's text starts and where its
/// closing tag does.
int _markupEnd(
  String source,
  int start, {
  void Function(int text, int close)? onScript,
}) {
  if (source.startsWith('<!--', start)) return _commentEnd(source, start);
  if (source.startsWith('<![CDATA[', start)) {
    final end = source.indexOf(']]>', start + 9);
    return end < 0 ? -1 : end + 3;
  }
  var end = start + 1;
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
  if (end == source.length) return -1;
  final tag = _rawTextTag.firstMatch(source.substring(start, end + 1));
  if (tag == null) return end + 1;
  final close = RegExp(
    '</${tag.group(1)}\\s*>',
    caseSensitive: false,
  ).allMatches(source, end + 1).firstOrNull;
  if (close == null) return -1;
  if (tag.group(1)!.toLowerCase() == 'script') {
    onScript?.call(end + 1, close.start);
  }
  return close.end;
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

final RegExp _commentClose = RegExp('--!?>');

/// Where the comment that opens at [start] (`<!--`) ends, just past it; -1
/// while it is still open. As HTML reads one, `<!-->` and `<!--->` end at
/// once, and `--!>` ends one as `-->` does.
int _commentEnd(String source, int start) {
  final body = start + 4;
  if (source.startsWith('>', body)) return body + 1;
  if (source.startsWith('->', body)) return body + 2;
  return _commentClose.allMatches(source, body).firstOrNull?.end ?? -1;
}

/// [html] up to its [visualizationSafeCut].
String visualizationPreviewHtml(String html) =>
    html.substring(0, visualizationSafeCut(html));

final RegExp _htmlFence = RegExp(
  r'^\s*```(?:html)?[ \t]*\r?\n([\s\S]*?)\r?\n```\s*$',
  caseSensitive: false,
);
final RegExp _scriptFence = RegExp(
  r'^\s*```(?:javascript|js)?[ \t]*\r?\n([\s\S]*?)\r?\n```\s*$',
  caseSensitive: false,
);

/// [html] without the Markdown fences models sometimes wrap a visualization
/// or a script in it (`repairVisualizationHtml`). Open WebUI also mends one
/// stray or missing delimiter in a script with a JavaScript parser, which is
/// not done here: such a script fails in the frame and says so.
///
/// Script elements are found in one forward read of the markup, as the
/// safe cut reads it ([visualizationSafeCut]): past comments, tags with
/// their quoted attributes, and the other raw-text elements. Reading stops
/// at the first of these that never ends: trying each later tag again, as
/// one pattern over the whole HTML does, takes time that grows with the
/// square of the HTML's length.
String repairVisualizationHtml(String html) {
  final source = html.replaceFirstMapped(
    _htmlFence,
    (match) => match.group(1)!,
  );
  final repaired = StringBuffer();
  var written = 0;
  var cursor = 0;
  while (true) {
    cursor = source.indexOf('<', cursor);
    if (cursor < 0 || cursor + 1 == source.length) break;
    if (!_opensTag(source.codeUnitAt(cursor + 1))) {
      cursor++;
      continue;
    }
    cursor = _markupEnd(
      source,
      cursor,
      onScript: (text, close) {
        repaired
          ..write(source.substring(written, text))
          ..write(
            source
                .substring(text, close)
                .replaceFirstMapped(_scriptFence, (fence) => fence.group(1)!),
          );
        written = close;
      },
    );
    if (cursor < 0) break;
  }
  return (repaired..write(source.substring(written))).toString();
}
