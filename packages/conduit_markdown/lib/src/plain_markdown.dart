import 'package:html_unescape/html_unescape.dart';
import 'package:markdown/markdown.dart' as md;

import 'citation_parser.dart';
import 'markdown_code_regions.dart';
import 'math_spans.dart';
import 'message_blocks.dart';
import 'reference_definitions.dart';

final _mathUnescape = HtmlUnescape();

// CitationParser's pattern: one or more adjacent [N], [N,M] or [N#suffix].
final _citationPattern = RegExp(
  r'(\[(?:\d+(?:#[^,\]\s]+)?(?:,\s*\d+(?:#[^,\]\s]+)?)*)\])+',
);
final _citationGroup = RegExp(r'\[([^\]]+)\]');
final _citationId = RegExp(r'^(\d+)(?:#.+)?$');
// An inline link's or image's `(destination "title")` after its `]`: a
// destination without spaces whose parentheses balance (one level deep), an
// optional one-line title, then `)`.
final _linkDestination = RegExp(
  r'''\]\([ \t]*(?:[^\s()\\]|\\.|\((?:[^\s()\\]|\\.)*\))*'''
  r'''(?:[ \t]+(?:"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|'''
  r'''\((?:[^()\\\n]|\\.)*\)))?[ \t]*\)''',
);
// A one-line link reference definition, as the preprocessor strips them.
final _referenceDefinition = RegExp(
  r'''^ {0,3}\[[^\]\n]+\]:[ \t]*\S+'''
  r'''(?:[ \t]+(?:"[^"\n]*"|'[^'\n]*'|\([^()\n]*\)))?[ \t]*$''',
  multiLine: true,
);
final _newlineRun = RegExp(r'[ \t]*\n[ \t]*');
// A CommonMark link reference definition can only open at the start of a
// block (after optional indentation, blockquote markers, or list markers)
// and close its label with `]:`, never mid-sentence like `citations [5][6]:`
// or on an alert opener like `> [!NOTE]`.
final _possibleReferenceDefinition = RegExp(
  r'^(?:[ \t]*>| {0,3}(?:[*+-]|\d{1,9}[.)])[ \t]+)*[ \t]*\[(?:[^\]\[\\]|\\[\s\S])*\]:',
  multiLine: true,
);

/// Rewrites one text block's markdown for a renderer that understands only
/// plain CommonMark + GFM + `$` math, such as GPUI Kit's TextView, so it shows
/// what the mobile renderer shows. Code spans, fenced and indented code, and
/// angle autolinks are never touched (see [findVerbatimMarkdownRanges]).
///
/// Outside them:
///
/// * **Math.** Spans the shared rule ([MathTokenizer]) claims become `$tex$`
///   inline and a `$$` fenced block for display (`\(…\)` and `\[…\]` are
///   converted). The TeX is entity-decoded once, because stored answer text
///   is HTML-escaped (`$a &lt; b$`) and a math renderer does not decode it.
///   A span that would swallow code stays prose.
/// * **Dollars.** Every other `$` is escaped as `\$` (one already escaped by
///   an odd run of backslashes is left alone): a plain renderer treats any
///   `$…$` as math, while the shared rule keeps prices as prose.
/// * **Raw HTML.** Every `<` becomes `&lt;` (one already escaped by an odd
///   run of backslashes is left alone), so tags show as text, as they do
///   on mobile, instead of being interpreted. `&` is left alone: stored text
///   is already escaped once and both renderers decode entities once, so
///   escaping it again would show `&lt;` (issue #728).
/// * **Citations.** With [hasSources], `[1]`, `[1,2]` and adjacent `[1][2]`
///   become links such as `[1,2](conduit-cite:1,2)`, following
///   [CitationParser]: not footnotes (`[^1]`, `^[1]`), not a link's own text
///   (`[1](…)`), not inside a link's or image's destination or title, not in
///   a reference definition (`[1]: …`), not a label a definition left in the
///   text names (`[1]` or `[text][1]` link to it). [sourceNumbers] gives
///   the number each source is cited by, in the order the host lists them:
///   the link then names each source by its place in that list (`[4]` is
///   `[4](conduit-cite:1)` when the first source is numbered 4, as Open
///   WebUI numbers sources across a chat), and a marker naming a number no
///   source has stays text, as the mobile renderer draws a chip only when
///   every number it names has a source.
///
/// * **Line breaks.** A line break inside a paragraph becomes a hard one (two
///   spaces before it): a plain renderer makes a space of it, while Open WebUI
///   and the mobile renderer start a new line.
///
/// The result is meant only for display; keep the original for copying.
String normalizeTextForPlainMarkdown(
  String markdown, {
  required bool hasSources,
  List<int>? sourceNumbers,
}) {
  if (markdown.isEmpty) return markdown;
  final text = markdown.contains('\r')
      ? markdown.replaceAll('\r\n', '\n')
      : markdown;
  final codeLines = <int>{};
  final ranges = findVerbatimMarkdownRanges(text, onCodeLine: codeLines.add);
  final mask = VerbatimMask(text, ranges);
  final tokenizer = MathTokenizer();
  final tokenized = tokenizeMathOutsideDetailsTags(tokenizer, mask.masked);

  var prose = _escapeProse(tokenized);
  if (hasSources) prose = _linkCitations(prose, sourceNumbers);
  final masked = prose;
  prose = _breakLines(masked, (start, end) {
    final range = mask.rangeAt(masked, start, end);
    return range != null && codeLines.contains(ranges[range].start);
  });

  final withMath = tokenizer.replaceTokens(prose, (
    _,
    span, {
    required wrapped,
  }) {
    final source = tokenizer.restore(span.source);
    if (mask.hasToken(source)) {
      // Math that would swallow code: code wins, the delimiters stay prose.
      return _escapeProse(source);
    }
    final tex = _mathUnescape.convert(tokenizer.restore(span.tex));
    if (!span.isDisplay) return _inlineMath(tex);
    final block = _displayMath(tex);
    return wrapped ? '\n\n$block\n\n' : block;
  });
  return mask.restore(withMath);
}

/// [blocks] with every markdown field run through
/// [normalizeTextForPlainMarkdown]: text blocks (with [hasSources] and
/// [sourceNumbers]), reasoning bodies, code-interpreter output and other
/// sections' bodies. Tool-call arguments and results are data, not markdown,
/// and code is code; both are left as they are.
List<MessageBlock> normalizeBlocksForPlainMarkdown(
  List<MessageBlock> blocks, {
  required bool hasSources,
  List<int>? sourceNumbers,
}) {
  String plain(String markdown, {bool sources = false}) =>
      normalizeTextForPlainMarkdown(
        markdown,
        hasSources: sources,
        sourceNumbers: sources ? sourceNumbers : null,
      );
  return List<MessageBlock>.unmodifiable([
    for (final block in blocks)
      switch (block) {
        TextMessageBlock(:final markdown) => TextMessageBlock(
          plain(markdown, sources: hasSources),
        ),
        ReasoningMessageBlock() => ReasoningMessageBlock(
          summary: block.summary,
          durationSeconds: block.durationSeconds,
          done: block.done,
          pending: block.pending,
          body: plain(block.body),
          standalone: block.standalone,
        ),
        // A run read from the server's output is plain text already.
        CodeInterpreterMessageBlock(run: _?) => block,
        CodeInterpreterMessageBlock() => CodeInterpreterMessageBlock(
          code: block.code,
          language: block.language,
          output: plain(block.output),
          done: block.done,
          pending: block.pending,
          standalone: block.standalone,
        ),
        DetailsMessageBlock() => DetailsMessageBlock(
          type: block.type,
          summary: block.summary,
          body: plain(block.body),
          done: block.done,
          pending: block.pending,
        ),
        AlertMessageBlock(:final type, :final markdown) => AlertMessageBlock(
          type: type,
          markdown: plain(markdown, sources: hasSources),
        ),
        ToolCallsMessageBlock() => block,
      },
  ]);
}

// What a line inside quotes and list items starts with.
final _containers = RegExp(
  r'(?:[ \t]*(?:>|(?:[*+-]|\d{1,9}[.)])(?=[ \t])))*[ \t]*',
);
final _fence = RegExp(r'(`{3,}(?=[^`]*$)|~{3,})');

/// Ends each line of masked [prose] that another line of text follows with a
/// hard break. In a heading, a table or a definition those spaces mean
/// nothing. [isCode] knows the lines of code blocks outside quotes and lists;
/// those inside are found here.
String _breakLines(String prose, bool Function(int start, int end) isCode) {
  var end = prose.indexOf('\n');
  if (end < 0) return prose;
  final out = StringBuffer();
  final fences = prose.contains('```') || prose.contains('~~~');
  var copied = 0;
  String? fence;
  var quoted = false;
  var afterBlank = false;
  var indentedCode = false;
  var start = 0;
  var first = _firstInk(prose, 0, end);
  while (end < prose.length) {
    var next = prose.indexOf('\n', end + 1);
    if (next < 0) next = prose.length;
    final nextFirst = _firstInk(prose, end + 1, next);
    if (first == end) {
      afterBlank = true;
    } else {
      var code = false;
      final unit = prose.codeUnitAt(first);
      final deep =
          (afterBlank || indentedCode) && first - start >= 2 && fence == null;
      // Only a line that may open or go on in a block is read closely.
      if (fence != null || deep || fences && _mayOpenBlock(unit)) {
        final line = prose.substring(start, end);
        final lead = _containers.matchAsPrefix(line)![0]!;
        final inQuote = lead.contains('>');
        if (quoted && !inQuote) fence = null;
        final run = _fence.matchAsPrefix(line, lead.length)?[1];
        // Four columns past a list item's text: code by its indentation.
        indentedCode = deep && lead.trim().isEmpty && _width(lead) >= 6;
        code = fence != null || run != null || indentedCode;
        if (fence == null) {
          fence = run;
          quoted = inQuote;
        } else if (run != null &&
            run.startsWith(fence) &&
            line.substring(lead.length + run.length).trim().isEmpty) {
          fence = null;
        }
      } else {
        indentedCode = false;
      }
      afterBlank = false;
      if (!code &&
          (nextFirst < next || next == prose.length) &&
          !_escapedAt(prose, end) && // A hard break as written.
          !isCode(start, end)) {
        // Only ever added to: a renderer drawing the answer as it is written
        // takes any other change for another text.
        final spaced = end > 0 && prose.codeUnitAt(end - 1) == 0x20;
        if (!spaced || end < 2 || prose.codeUnitAt(end - 2) != 0x20) {
          // Nothing follows yet: it may be a break, or the paragraph's end.
          if (nextFirst == next) {
            out.write(prose.substring(copied, end));
            return out.toString();
          }
          out
            ..write(prose.substring(copied, end))
            ..write(spaced ? ' ' : '  ');
          copied = end;
        }
      }
    }
    start = end + 1;
    end = next;
    first = nextFirst;
  }
  if (copied == 0) return prose;
  out.write(prose.substring(copied));
  return out.toString();
}

bool _isBlank(int unit) => unit == 0x20 || unit == 0x09;

int _firstInk(String text, int start, int end) {
  var at = start;
  while (at < end && _isBlank(text.codeUnitAt(at))) {
    at++;
  }
  return at;
}

/// Whether a line's first character may begin a quote, a list item or a fence.
bool _mayOpenBlock(int unit) => switch (unit) {
  0x3E || 0x2A || 0x2B || 0x2D || 0x60 || 0x7E => true,
  _ => unit >= 0x30 && unit <= 0x39,
};

int _width(String indent) {
  var width = 0;
  for (final unit in indent.codeUnits) {
    width += unit == 0x09 ? 4 - width % 4 : 1;
  }
  return width;
}

/// Escapes unclaimed `$` and unescaped `<` in masked, math-tokenized prose.
String _escapeProse(String prose) {
  if (!prose.contains(r'$') && !prose.contains('<') && !prose.contains(r'\')) {
    return prose;
  }
  StringBuffer? out;
  var copyFrom = 0;
  var backslashes = 0;
  for (var index = 0; index < prose.length; index++) {
    final unit = prose.codeUnitAt(index);
    if (backslashes.isOdd &&
        prose.startsWith(MathTokenizer.inlineTokenPrefix, index)) {
      // `\\(x\)` leaves a lone backslash before the math; in front of a
      // `$` it would escape the delimiter.
      (out ??= StringBuffer())
        ..write(prose.substring(copyFrom, index))
        ..write(r'\');
      copyFrom = index;
    }
    if (unit == 0x24 && backslashes.isEven) {
      (out ??= StringBuffer())
        ..write(prose.substring(copyFrom, index))
        ..write(r'\$');
      copyFrom = index + 1;
    } else if (unit == 0x3C && backslashes.isEven) {
      // `\<` already shows as text; an entity after the backslash would
      // show as `&lt;`.
      (out ??= StringBuffer())
        ..write(prose.substring(copyFrom, index))
        ..write('&lt;');
      copyFrom = index + 1;
    }
    backslashes = unit == 0x5C ? backslashes + 1 : 0;
  }
  if (out == null) return prose;
  if (copyFrom < prose.length) out.write(prose.substring(copyFrom));
  return out.toString();
}

String _linkCitations(String prose, List<int>? sourceNumbers) {
  if (!prose.contains('[')) return prose;
  // A link's destination and title and a reference definition are never
  // shown as text, so the mobile renderer finds no citations in them.
  final hidden = <SourceRange>[
    if (prose.contains(']('))
      for (final match in _linkDestination.allMatches(prose))
        SourceRange(match.start + 1, match.end),
    if (prose.contains(']:'))
      for (final match in definitionsToHide(
        prose,
        _referenceDefinition.allMatches(prose),
      ))
        SourceRange(match.start, match.end),
  ];
  final defined = _definedLabels(prose);
  final out = StringBuffer();
  var cursor = 0;
  for (final match in _citationPattern.allMatches(prose)) {
    final raw = match[0]!;
    var start = match.start;
    if (hidden.any((range) => start >= range.start && start < range.end)) {
      continue;
    }
    final after = match.end < prose.length ? prose[match.end] : '';
    if (start > 0 && prose[start - 1] == '^') continue;
    if (after == ':' &&
        _startsLine(prose, start) &&
        !continuesParagraph(
          prose,
          start == 0 ? 0 : prose.lastIndexOf('\n', start - 1) + 1,
        )) {
      continue; // A definition.
    }
    final groups = _citationGroup
        .allMatches(raw)
        .map((group) => group[0]!)
        .toList();
    // A defined label is a link's (`[1]`, `[text][1]`, `[1][2]`), so markdown
    // shows link text there, not the brackets the mobile renderer cites.
    if (defined.isNotEmpty &&
        groups.any(
          (group) => defined.contains(
            group.substring(1, group.length - 1).trim().toLowerCase(),
          ),
        )) {
      continue;
    }
    // The last group of `[1][2](https://…)` is a link's text.
    final tail = after == '(' ? groups.removeLast() : '';
    final ids = <int>[
      for (final group in groups)
        for (final part in group.substring(1, group.length - 1).split(','))
          ?int.tryParse(_citationId.firstMatch(part.trim())?.group(1) ?? ''),
    ].where((id) => id > 0).toList(growable: false);
    if (ids.isEmpty) continue;
    Iterable<int> places = ids;
    if (sourceNumbers != null) {
      final indices = CitationParser.sourceIndices(ids, sourceNumbers);
      if (indices == null) continue;
      places = indices.map((index) => index + 1);
    }
    // `\[1]` reads `[1]` once markdown drops the escape, and the mobile
    // renderer finds citations in that text; drop the escape here too.
    if (_escapedAt(prose, start)) start -= 1;
    if (start < cursor) continue;
    out
      ..write(prose.substring(cursor, start))
      ..write('[${ids.join(',')}](conduit-cite:${places.join(',')})$tail');
    cursor = match.end;
  }
  if (cursor == 0) return prose;
  out.write(prose.substring(cursor));
  return out.toString();
}

/// The labels of the link reference definitions still in [prose], as
/// markdown keys them. The preprocessor strips one-line definitions; one
/// whose destination or title runs onto the next line stays, and markdown
/// links the labels that name it.
Set<String> _definedLabels(String prose) {
  if (!prose.contains(']:') || !_possibleReferenceDefinition.hasMatch(prose)) {
    return const <String>{};
  }
  final document = md.Document()..parseLines(prose.split('\n'));
  return document.linkReferences.keys.toSet();
}

/// Whether the character at [index] is escaped by an odd run of
/// backslashes.
bool _escapedAt(String text, int index) {
  var count = 0;
  for (var cursor = index - 1; cursor >= 0 && text[cursor] == r'\'; cursor--) {
    count++;
  }
  return count.isOdd;
}

bool _startsLine(String text, int index) {
  var cursor = index - 1;
  var spaces = 0;
  while (cursor >= 0 && text[cursor] == ' ') {
    cursor--;
    spaces++;
  }
  return spaces <= 3 && (cursor < 0 || text[cursor] == '\n');
}

String _longestRun(String text, String char) {
  var longest = 0;
  var current = 0;
  for (var index = 0; index < text.length; index++) {
    if (text[index] == char) {
      current++;
      if (current > longest) longest = current;
    } else {
      current = 0;
    }
  }
  return char * longest;
}

/// `$tex$`, with a longer delimiter run when the TeX holds dollars and a
/// space of padding when it starts or ends with one (as with code spans).
String _inlineMath(String tex) {
  final flat = tex.replaceAll(_newlineRun, ' ');
  final fence = '${_longestRun(flat, r'$')}\$';
  final pad = flat.startsWith(r'$') || flat.endsWith(r'$') ? ' ' : '';
  return '$fence$pad$flat$pad$fence';
}

/// A `$$` math block, its fence longer than any `$` run inside.
String _displayMath(String tex) {
  final inner = _longestRun(tex, r'$');
  final fence = inner.length >= 2 ? '$inner\$' : r'$$';
  return '$fence\n$tex\n$fence';
}
