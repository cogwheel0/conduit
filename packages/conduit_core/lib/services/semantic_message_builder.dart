import 'dart:convert';

import 'package:conduit_markdown/conduit_markdown.dart'
    show
        ConduitMarkdownPreprocessor,
        DetailsBlockSyntax,
        LongAlphanumericRunSyntax,
        conduitGitHubWebExtensionSet,
        matchWellFormedSemanticDetailsBlocks;
import 'package:html_unescape/html_unescape.dart';
import 'package:markdown/markdown.dart' as md;

import '../utils/structured_json.dart';

// Escape only the characters needed to neutralize HTML tags (`&`, `<`, `>`)
// and keep double-quoted `<details>` attributes intact (`"`). The default
// `HtmlEscape()` (HtmlEscapeMode.unknown) additionally escapes `/` -> `&#47;`
// and `'` -> `&#39;`. Those extra entities are unnecessary for tag safety and
// are never decoded inside markdown code spans/blocks, so they leak into
// rendered output (e.g. URLs showing `https:&#47;&#47;`). See issue #549.
const HtmlEscape _semanticHtmlEscape = HtmlEscape(HtmlEscapeMode.attribute);

// Answer TEXT must not escape quotes: `&quot;` escaped into a context the
// markdown decoder skips (immediately after a backquote, or inside a code
// span/fence via the streaming fragment path) surfaces literally on screen.
// Element mode (`&`, `<`, `>`) is sufficient to neutralize tags; attribute
// mode stays reserved for `<details>` attribute values via [_escape].
const HtmlEscape _semanticTextEscape = HtmlEscape(HtmlEscapeMode.element);

/// Semantic assistant-message blocks that can be serialized into the markdown
/// dialect consumed by Conduit's shared markdown renderer.
sealed class SemanticMessageBlock {
  const SemanticMessageBlock();
}

final class SemanticTextBlock extends SemanticMessageBlock {
  /// Model answer text. Every tag outside code is escaped, including
  /// well-formed semantic `<details>` blocks, so a model cannot spoof a
  /// reasoning or tool section (issue #549).
  const SemanticTextBlock(this.text) : preservesSemanticDetails = false;

  /// Open WebUI answer text.
  ///
  /// Open WebUI renders semantic `<details>` blocks (reasoning, tool_calls,
  /// code_interpreter) that appear in message text, and pipes rely on that to
  /// show their own tool calls (issue #677). Complete, well-formed blocks
  /// outside code pass through unchanged; every other tag is escaped. See
  /// [_escapeText].
  const SemanticTextBlock.openWebUI(this.text)
    : preservesSemanticDetails = true;

  final String text;

  /// Whether complete semantic `<details>` blocks outside code pass through.
  final bool preservesSemanticDetails;
}

final class SemanticDetailsBlock extends SemanticMessageBlock {
  const SemanticDetailsBlock._({
    required this.type,
    required this.summary,
    required this.done,
    this.bodyMarkdown = '',
    this.id,
    this.name,
    this.status,
    this.duration,
    this.arguments,
    this.result,
    this.files,
    this.embeds,
    this.runningLabel,
    this.completedLabel,
    this.toolId,
    this.nameIsTitle = false,
  });

  factory SemanticDetailsBlock.reasoning({
    required String text,
    required bool done,
    String? duration,
  }) {
    final normalized = text.trim();
    final display = normalized.isEmpty
        ? ''
        : LineSplitter.split(normalized)
              .map((line) => line.startsWith('>') ? line : '> $line')
              .join('\n');
    // Never invent a duration: a finished block whose timing is unknown is
    // labelled by the renderer instead of reading "less than a second".
    final resolvedDuration = done ? duration : null;
    return SemanticDetailsBlock._(
      type: 'reasoning',
      summary: resolvedDuration != null
          ? 'Thought for $resolvedDuration seconds'
          : 'Thinking…',
      done: done,
      duration: resolvedDuration,
      bodyMarkdown: display,
    );
  }

  factory SemanticDetailsBlock.toolCall({
    required String id,
    required String name,
    required Object? arguments,
    required bool done,
    Object? result,
    String? status,
    bool isError = false,
    Object? files,
    Object? embeds,
    String? runningLabel,
    String? completedLabel,
    String? toolId,
    bool nameIsTitle = false,
  }) {
    return SemanticDetailsBlock._(
      type: 'tool_calls',
      summary: status == 'pending'
          ? 'Tool Approval Needed'
          : done
          ? (isError ? 'Tool Failed' : 'Tool Executed')
          : status != null && status != 'completed'
          ? 'Preparing...'
          : 'Executing...',
      done: done,
      id: id,
      name: name,
      status: status,
      arguments: arguments,
      result: result,
      files: files,
      embeds: embeds,
      runningLabel: runningLabel,
      completedLabel: completedLabel,
      toolId: toolId,
      nameIsTitle: nameIsTitle,
    );
  }

  factory SemanticDetailsBlock.codeInterpreter({
    required String code,
    required String language,
    required bool done,
    String? duration,
    Object? output,
  }) {
    final bodyParts = <String>[
      if (code.isNotEmpty) _markdownCodeFence(code, language),
      if (output != null) _formatBodyValue(output),
    ].where((part) => part.trim().isNotEmpty).toList(growable: false);
    return SemanticDetailsBlock._(
      type: 'code_interpreter',
      summary: done ? 'Analyzed' : 'Analyzing...',
      done: done,
      duration: done ? duration ?? '0' : null,
      bodyMarkdown: bodyParts.join('\n\n'),
    );
  }

  final String type;
  final String summary;
  final bool done;
  final String bodyMarkdown;
  final String? id;
  final String? name;
  final String? status;
  final String? duration;
  final Object? arguments;
  final Object? result;
  final Object? files;
  final Object? embeds;

  /// A tool call's labels from Open WebUI's tool call labels, written as
  /// upstream's `running_label` and `display_label` attributes.
  final String? runningLabel;
  final String? completedLabel;

  /// A server tool's id (`builtin:execute_code`), written as upstream's
  /// `tool_id` attribute.
  final String? toolId;

  /// [name] is a title to show as written, written as a `name_is_title`
  /// attribute.
  final bool nameIsTitle;
}

String renderSemanticMessageBlocks(List<SemanticMessageBlock> blocks) {
  if (blocks.isEmpty) return '';

  final parts = <String>[];
  for (var index = 0; index < blocks.length; index++) {
    final block = blocks[index];
    switch (block) {
      case SemanticTextBlock(:final text, :final preservesSemanticDetails):
        // Whitespace-only blocks must survive: dropping them here loses the
        // blank line between a reasoning/tool section and the answer, and the
        // streaming append delta never re-emits the swallowed prefix.
        if (text.isNotEmpty) {
          final escaped = _escapeText(
            text,
            preserveSemanticDetails: preservesSemanticDetails,
          );
          final openFence = escaped.openFence;
          // A text block that leaves a fence open would swallow the next
          // reasoning/tool section into its code block. Close the fence here;
          // only this block's own code is affected.
          parts.add(
            openFence != null && _nextContentIsDetails(blocks, index + 1)
                ? _closeOpenFence(escaped.text, openFence)
                : escaped.text,
          );
        }
      case SemanticDetailsBlock():
        final rendered = _renderDetailsBlock(block);
        if (rendered.trim().isNotEmpty) {
          parts.add(rendered);
        }
    }
  }

  // Keep semantic HTML blocks on separate Markdown block boundaries. A single
  // newline can leave a following <details> attached to the preceding text
  // paragraph, causing clients to render the tag as literal text.
  return parts.join('\n\n');
}

/// Whether the next block with visible content after [from] renders a
/// details section: a details block, or Open WebUI text that carries one it
/// passes through. Whitespace-only text blocks in between are skipped.
bool _nextContentIsDetails(List<SemanticMessageBlock> blocks, int from) {
  for (var index = from; index < blocks.length; index++) {
    switch (blocks[index]) {
      case SemanticDetailsBlock():
        return true;
      case SemanticTextBlock(:final text, :final preservesSemanticDetails):
        if (text.trim().isEmpty) continue;
        return preservesSemanticDetails &&
            _semanticDetailsBlocksOutsideFences(
              text,
              text.split('\n'),
            ).isNotEmpty;
    }
  }
  return false;
}

String _closeOpenFence(String text, String fence) =>
    text.endsWith('\n') ? '$text$fence' : '$text\n$fence';

/// Escapes one plain-text streaming fragment without allowing it to create
/// Conduit-owned semantic HTML.
///
/// This deliberately does not preserve Markdown code spans or fences. Callers
/// may append fragments only while they have proved that the accumulated text
/// has no code delimiter; once one appears they must rebuild the authoritative
/// value with [renderSemanticMessageBlocks] so [_escapeText] can parse the
/// complete Markdown context.
String renderSemanticPlainTextFragment(String value) => _semanticTextEscape
    .convert(value)
    .split('\n')
    .map(_restoreMarkdownBlockquotePrefix)
    .join('\n');

String _renderDetailsBlock(SemanticDetailsBlock block) {
  final attributes = <String, String>{
    'type': block.type,
    'done': block.done ? 'true' : 'false',
    if (block.id != null) 'id': block.id!,
    if (block.name != null) 'name': block.name!,
    if (block.status != null) 'status': block.status!,
    if (block.duration != null) 'duration': block.duration!,
    if (block.arguments != null)
      'arguments': _jsonAttributeValue(block.arguments),
    if (block.result != null) 'result': _jsonAttributeValue(block.result),
    if (block.files != null) 'files': _jsonAttributeValue(block.files),
    if (block.embeds != null) 'embeds': _jsonAttributeValue(block.embeds),
    if (block.runningLabel != null) 'running_label': block.runningLabel!,
    if (block.completedLabel != null) 'display_label': block.completedLabel!,
    if (block.toolId != null) 'tool_id': block.toolId!,
    if (block.nameIsTitle) 'name_is_title': 'true',
  };
  final attrs = attributes.entries
      .where((entry) => entry.key == 'status' || entry.value.trim().isNotEmpty)
      .map((entry) => '${entry.key}="${_escape(entry.value)}"')
      .join(' ');
  final body = block.bodyMarkdown.trim().isEmpty
      ? ''
      : '\n${_escape(block.bodyMarkdown)}';
  return '<details $attrs>\n'
      '<summary>${_escape(block.summary)}</summary>'
      '$body\n'
      '</details>';
}

String _jsonAttributeValue(Object? value) =>
    encodeStructuredJson(value) ?? '{}';

String _formatBodyValue(Object value) {
  if (value is String) {
    return value;
  }
  try {
    return const JsonEncoder.withIndent('  ').convert(value);
  } catch (_) {
    return value.toString();
  }
}

String _markdownCodeFence(String code, String language) {
  final longestFence = RegExp(r'`+')
      .allMatches(code)
      .fold<int>(0, (max, match) {
        final length = match.group(0)?.length ?? 0;
        return length > max ? length : max;
      });
  final fence = '`' * (longestFence >= 3 ? longestFence + 1 : 3);
  return '$fence$language\n$code\n$fence';
}

String _escape(String value) => _semanticHtmlEscape.convert(value);

// Line-anchored fence patterns used by [_escapeText], mirroring the markdown
// block parser (CommonMark fenced code blocks). A backtick fence opens on a
// line of 3+ backticks (0-3 spaces indent) whose info string has no backtick; a
// tilde fence opens on 3+ tildes. A fence closes on a line of the same fence
// character repeated at least as many times as the opener, followed only by
// whitespace. Because open/close detection matches the parser exactly, the code
// regions [_escapeText] skips equal the parser's — a line-leading `<details>`/
// `<summary>` can never be smuggled through unescaped (via a mid-line marker,
// a longer/shorter closing fence, a backtick in the info string, etc.).
final _openingBacktickFence = RegExp(r'^ {0,3}(`{3,})[^`]*$');
final _openingTildeFence = RegExp(r'^ {0,3}(~{3,}).*$');
final _closingFence = RegExp(r'^ {0,3}(`{3,}|~{3,})[ \t]*$');
final _indentedCodeLine = RegExp(r'^(?:    | {0,3}\t)');

/// A fence further in than [_openingBacktickFence] looks: of a list item, a
/// quote, or indented. Whether it is one is for the parser to say
/// ([_parserConfirmedNestedCodeLines]).
final nestedFenceOpening = RegExp(
  r'^(?! {0,3}[`~])[ \t]*(?:(?:>|[-*+][ \t]|\d{1,9}[.)][ \t])[ \t]*)*'
  '(?:`{3}|~{3})',
  multiLine: true,
);
final _semanticDetailsBlockStart = RegExp(
  r'^\s{0,3}<details(?:\s+[^>]*)?>',
  caseSensitive: false,
);
final _escapedMarkdownBlockquotePrefix = RegExp(r'^ {0,3}(?:&gt;[ \t]*)+');

String _restoreMarkdownBlockquotePrefix(String line) => line.replaceFirstMapped(
  _escapedMarkdownBlockquotePrefix,
  (match) => match[0]!.replaceAll('&gt;', '>'),
);

// These alternatives mirror the Markdown package's line-local CodeSyntax,
// AutolinkSyntax, and EmailAutolinkSyntax. Preserving only syntaxes the parser
// will turn into code/link nodes prevents entity escaping from changing their
// rendered text while leaving arbitrary angle-bracket HTML neutralized.
final _safeInlineMarkdown = RegExp(
  r'(?<!`)(`+(?!`))(.*?[^`])\1(?!`)|'
  r'<(?:[a-zA-Z][a-zA-Z\-\+\.]+):(?://)?[^\s>]*>|'
  r'''<[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-zA-Z0-9]'''
  r'''(?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'''
  r'''(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*>''',
);

// CodeSyntax accepts newlines, but only after the block parser has kept those
// lines in one inline-capable block. Matching the raw document alone is unsafe:
// a candidate can cross a line-leading HTML block, leaving its opening backtick
// literal and its apparent code contents active as HTML. Mark candidates in a
// temporary copy and let the same GFM block/inline parser used by Conduit prove
// which occurrences are real code spans before preserving them.
final _multilineCodeSpanCandidate = RegExp(
  r'(?<!`)(`+(?!`))((?:.|\n)*?[^`])\1(?!`)',
);
const int _maxMultilineCodeSpanCandidates = 4096;

final class _SourceSpan {
  const _SourceSpan(this.start, this.end);

  final int start;
  final int end;
}

final class _RecordingCodeSyntax extends md.CodeSyntax {
  _RecordingCodeSyntax({required String markerStart, required String markerEnd})
    : _marker = RegExp(
        '${RegExp.escape(markerStart)}([0-9a-z]+)${RegExp.escape(markerEnd)}',
      );

  final RegExp _marker;
  final Set<int> matchedCandidates = <int>{};

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final marker = _marker.firstMatch(match.group(0)!);
    final encodedIndex = marker?.group(1);
    if (encodedIndex != null) {
      matchedCandidates.add(int.parse(encodedIndex, radix: 36));
    }
    return super.onMatch(parser, match);
  }
}

final class _RecordingIndentedCodeSyntax extends md.CodeBlockSyntax {
  _RecordingIndentedCodeSyntax({
    required String markerStart,
    required String markerEnd,
  }) : _marker = RegExp(
         '${RegExp.escape(markerStart)}([0-9a-z]+)${RegExp.escape(markerEnd)}',
       );

  final RegExp _marker;
  final Set<int> matchedLines = <int>{};

  @override
  List<md.Line> parseChildLines(md.BlockParser parser) {
    final childLines = super.parseChildLines(parser);
    for (final line in childLines) {
      for (final marker in _marker.allMatches(line.content)) {
        matchedLines.add(int.parse(marker.group(1)!, radix: 36));
      }
    }
    return childLines;
  }
}

/// The lines of answer text, prepared and parsed as they are drawn.
List<md.Node> _drawn(List<String> lines) => md.Document(
  extensionSet: conduitGitHubWebExtensionSet,
  blockSyntaxes: const <md.BlockSyntax>[DetailsBlockSyntax()],
  inlineSyntaxes: <md.InlineSyntax>[LongAlphanumericRunSyntax()],
  encodeHtml: false,
).parse(ConduitMarkdownPreprocessor.normalize(lines.join('\n')));

/// Whether [plain] is drawn with the sections [escaped] has, and no other.
bool _hasSameSections(List<String> plain, List<String> escaped) {
  int sections(List<md.Node>? nodes) => (nodes ?? const <md.Node>[])
      .whereType<md.Element>()
      .fold(0, (n, e) => n + (e.tag == 'details' ? 1 : sections(e.children)));
  try {
    return sections(_drawn(plain)) == sections(_drawn(escaped));
  } catch (_) {
    return false;
  }
}

/// The lines of [rendered], escaped text as it is drawn, that a nested fence
/// makes code. What is drawn is asked, prepared and parsed as it is then: tags
/// outside code are escaped in it, so that none can pass for code here and be
/// one there. A line in a semantic block is the block's.
Set<int> _parserConfirmedNestedCodeLines(List<String> rendered) {
  final text = rendered.join('\n');
  var start = '\uE000conduit-nested-code';
  while (text.contains(start)) {
    start += '\uE000';
  }
  var end = '\uE001';
  while (text.contains(end) || start.contains(end)) {
    end += '\uE001';
  }
  final marked = [
    for (final (index, line) in rendered.indexed)
      if (line.contains(RegExp('[&<>]')))
        '$line$start${index.toRadixString(36)}$end'
      else
        line,
  ];
  final marker = RegExp(
    '${RegExp.escape(start)}([0-9a-z]+)${RegExp.escape(end)}',
  );
  final code = <int>{};
  void look(md.Node node) {
    if (node is! md.Element || node.tag == 'details') return;
    if (node.tag == 'pre') {
      for (final found in marker.allMatches(node.textContent)) {
        code.add(int.parse(found[1]!, radix: 36));
      }
      return;
    }
    node.children?.forEach(look);
  }

  try {
    _drawn(marked).forEach(look);
  } catch (_) {
    // Escaping is always safe.
    return const <int>{};
  }
  return code;
}

Set<int> _parserConfirmedIndentedCodeLines(String value) {
  final lines = value.split('\n');
  final candidates = <int>[];
  for (var index = 0; index < lines.length; index++) {
    final rawLine = lines[index];
    final line = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    if (line.trim().isNotEmpty &&
        _indentedCodeLine.hasMatch(line) &&
        !_semanticDetailsBlockStart.hasMatch(line)) {
      candidates.add(index);
    }
  }
  if (candidates.isEmpty) return const <int>{};

  var markerStart = '\uE000conduit-indented-code';
  while (value.contains(markerStart)) {
    markerStart += '\uE000';
  }
  var markerEnd = '\uE001';
  while (value.contains(markerEnd) || markerStart.contains(markerEnd)) {
    markerEnd += '\uE001';
  }

  final markedLines = List<String>.from(lines);
  for (final index in candidates) {
    final rawLine = markedLines[index];
    final hasCarriageReturn = rawLine.endsWith('\r');
    final line = hasCarriageReturn
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    markedLines[index] =
        '$line$markerStart${index.toRadixString(36)}$markerEnd'
        '${hasCarriageReturn ? '\r' : ''}';
  }

  final recorder = _RecordingIndentedCodeSyntax(
    markerStart: markerStart,
    markerEnd: markerEnd,
  );
  try {
    md.Document(
      extensionSet: conduitGitHubWebExtensionSet,
      blockSyntaxes: <md.BlockSyntax>[recorder],
      inlineSyntaxes: <md.InlineSyntax>[LongAlphanumericRunSyntax()],
      encodeHtml: false,
    ).parse(markedLines.join('\n'));
  } catch (_) {
    // Parser disagreement must fail closed: ordinary escaping is always safe.
    return const <int>{};
  }
  return recorder.matchedLines;
}

List<_SourceSpan> _parserConfirmedMultilineCodeSpans(String value) {
  final candidates = _multilineCodeSpanCandidate
      .allMatches(value)
      .where((match) => match.group(0)!.contains('\n'))
      .toList(growable: false);
  if (candidates.isEmpty ||
      candidates.length > _maxMultilineCodeSpanCandidates) {
    return const <_SourceSpan>[];
  }

  // Private-use sentinels are inert Markdown text. Make the pair absent from
  // provider input so an answer cannot forge a candidate index.
  var markerStart = '\uE000conduit-code-span';
  while (value.contains(markerStart)) {
    markerStart += '\uE000';
  }
  var markerEnd = '\uE001';
  while (value.contains(markerEnd) || markerStart.contains(markerEnd)) {
    markerEnd += '\uE001';
  }

  final marked = StringBuffer();
  var sourceOffset = 0;
  for (var index = 0; index < candidates.length; index++) {
    final candidate = candidates[index];
    final openingLength = candidate.group(1)!.length;
    final insertionOffset = candidate.start + openingLength;
    marked
      ..write(value.substring(sourceOffset, insertionOffset))
      ..write(markerStart)
      ..write(index.toRadixString(36))
      ..write(markerEnd);
    sourceOffset = insertionOffset;
  }
  marked.write(value.substring(sourceOffset));

  final recorder = _RecordingCodeSyntax(
    markerStart: markerStart,
    markerEnd: markerEnd,
  );
  try {
    md.Document(
      extensionSet: conduitGitHubWebExtensionSet,
      inlineSyntaxes: <md.InlineSyntax>[LongAlphanumericRunSyntax(), recorder],
      encodeHtml: false,
    ).parse(marked.toString());
  } catch (_) {
    // Parser disagreement must fail closed: ordinary escaping is always safe.
    return const <_SourceSpan>[];
  }

  final confirmed = recorder.matchedCandidates.toList(growable: false)..sort();
  return <_SourceSpan>[
    for (final index in confirmed)
      if (index >= 0 && index < candidates.length)
        _SourceSpan(candidates[index].start, candidates[index].end),
  ];
}

String _transformInlineMarkdownSegment(
  String value,
  String Function(String) transform,
) => value.splitMapJoin(
  _safeInlineMarkdown,
  onMatch: (match) => match[0] ?? '',
  onNonMatch: transform,
);

({String text, int nextSpanIndex}) _transformInlineMarkdownLine(
  String line, {
  required int sourceStart,
  required List<_SourceSpan> protectedSpans,
  required int spanIndex,
  required String Function(String) transform,
}) {
  final sourceEnd = sourceStart + line.length;
  var nextSpanIndex = spanIndex;
  while (nextSpanIndex < protectedSpans.length &&
      protectedSpans[nextSpanIndex].end <= sourceStart) {
    nextSpanIndex += 1;
  }

  final result = StringBuffer();
  void writeEscaped(String value) {
    final escaped = _transformInlineMarkdownSegment(value, transform);
    result.write(
      result.isEmpty ? _restoreMarkdownBlockquotePrefix(escaped) : escaped,
    );
  }

  var lineOffset = 0;
  var candidateIndex = nextSpanIndex;
  while (candidateIndex < protectedSpans.length) {
    final span = protectedSpans[candidateIndex];
    if (span.start >= sourceEnd) break;
    final protectedStart = span.start <= sourceStart
        ? 0
        : span.start - sourceStart;
    final protectedEnd = span.end >= sourceEnd
        ? line.length
        : span.end - sourceStart;
    if (protectedStart > lineOffset) {
      writeEscaped(line.substring(lineOffset, protectedStart));
    }
    if (protectedEnd > lineOffset) {
      result.write(line.substring(protectedStart, protectedEnd));
      lineOffset = protectedEnd;
    }
    if (span.end <= sourceEnd) {
      candidateIndex += 1;
      nextSpanIndex = candidateIndex;
    } else {
      break;
    }
  }
  if (lineOffset < line.length) {
    writeEscaped(line.substring(lineOffset));
  }
  return (text: result.toString(), nextSpanIndex: nextSpanIndex);
}

/// Escapes HTML-significant characters in plain answer text while leaving the
/// contents of fenced/indented code blocks, inline code spans, and angle
/// autolinks untouched.
///
/// Answer text is re-parsed by the markdown pipeline, which does not decode
/// entity references inside code spans/fences; escaping there would leak literal
/// entities into rendered output (e.g. `List&lt;int&gt;`, `https:&#47;&#47;`).
/// Text outside code is still escaped so a model cannot emit a literal
/// `<details>`/`<summary>` that renders as a spoofed section.
///
/// With [preserveSemanticDetails] (Open WebUI answer text), a complete,
/// well-formed reasoning/tool_calls/code_interpreter block that starts outside
/// code passes through unchanged, as Open WebUI's own renderer shows it. The
/// shape rules live in [matchWellFormedSemanticDetailsBlocks]; anything
/// malformed or unterminated is escaped, and blocks inside code stay code.
///
/// The scan is line-based and mirrors the block parser's fenced-code handling,
/// including unclosed fences (which extend to end of input, e.g. mid-stream).
/// A fence in a list or a quote, or one that is indented further, counts only
/// where the parser says so ([_parserConfirmedNestedCodeLines]).
/// Indented code is preserved only when the Markdown block parser confirms the
/// exact source line as code. This includes code immediately after a completed
/// non-paragraph block (for example a fence or ATX heading), while an indented
/// line that continues a paragraph remains escaped. Multi-line inline code is
/// likewise preserved only when the parser confirms that its exact occurrence
/// stays inside one inline-capable block, so an apparent span cannot hide a
/// line-leading tag that actually interrupts its paragraph.
///
/// Unlike [_escape], this is only safe for top-level answer text; `<details>`
/// attributes/summaries/bodies are HTML-unescaped wholesale at parse time and
/// must keep full escaping.
({String text, String? openFence}) _escapeText(
  String value, {
  required bool preserveSemanticDetails,
}) => _transformAnswerText(
  value,
  _semanticTextEscape.convert,
  escapes: true,
  preserveSemanticDetails: preserveSemanticDetails,
);

final _renderedAnswerUnescape = HtmlUnescape();

/// Inverse of [_escapeText] for answer text Conduit rendered once and later
/// reads back (for example from the persisted chat). It walks the exact same
/// parser-confirmed code regions and passed-through semantic blocks, so
/// entities are decoded only where the escaper wrote them: stored code keeps
/// its literal `&lt;`, and a preserved block keeps the `&quot;` inside its
/// attributes. Pass the same [preserveSemanticDetails] the text was rendered
/// with.
String unescapeRenderedAnswerText(
  String value, {
  bool preserveSemanticDetails = false,
}) => value.contains('&')
    ? _transformAnswerText(
        value,
        _renderedAnswerUnescape.convert,
        escapes: false,
        preserveSemanticDetails: preserveSemanticDetails,
      ).text
    : value;

String _withoutCarriageReturn(String line) =>
    line.endsWith('\r') ? line.substring(0, line.length - 1) : line;

final _detailsTagHint = RegExp('<details', caseSensitive: false);

/// Complete semantic blocks (first line -> last line) that start outside
/// fenced code.
Map<int, int> _semanticDetailsBlocksOutsideFences(
  String value,
  List<String> rawLines,
) {
  if (!_detailsTagHint.hasMatch(value)) return const <int, int>{};
  final lines = rawLines.map(_withoutCarriageReturn).toList(growable: false);
  final first = _walkSemanticDetailsBlocks(
    lines,
    matchWellFormedSemanticDetailsBlocks(lines),
  );
  if (first.codeLines.isEmpty) return first.blocks;
  // Match again with fenced lines as plain text, so a `<details>` example in
  // a code fence cannot count as a wrapper around the blocks after it.
  return _walkSemanticDetailsBlocks(
    lines,
    matchWellFormedSemanticDetailsBlocks(lines, codeLines: first.codeLines),
  ).blocks;
}

/// Keeps the [candidates] that start outside fenced code, and reports the
/// lines that are fenced code. Fence lines inside a block do not toggle
/// fence state: the details parser consumes the whole block before any fence
/// rule runs.
({Map<int, int> blocks, Set<int> codeLines}) _walkSemanticDetailsBlocks(
  List<String> lines,
  Map<int, int> candidates,
) {
  final blocks = <int, int>{};
  final codeLines = <int>{};
  String? openFenceChar;
  var openFenceLength = 0;
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];
    if (openFenceChar != null) {
      codeLines.add(index);
      final close = _closingFence.firstMatch(line);
      if (close != null) {
        final run = close.group(1)!;
        if (run[0] == openFenceChar && run.length >= openFenceLength) {
          openFenceChar = null;
          openFenceLength = 0;
        }
      }
      continue;
    }
    final end = candidates[index];
    if (end != null) {
      blocks[index] = end;
      index = end;
      continue;
    }
    final open =
        _openingBacktickFence.firstMatch(line) ??
        _openingTildeFence.firstMatch(line);
    if (open != null) {
      codeLines.add(index);
      final run = open.group(1)!;
      openFenceChar = run[0];
      openFenceLength = run.length;
    }
  }
  return (blocks: blocks, codeLines: codeLines);
}

/// [value] with the lines of [blocks] blanked (same offsets), so parser
/// confirmation sees each block as a block boundary, as the details parser
/// does, and no code span or indented code can extend into or out of one.
String _blankSemanticBlockLines(List<String> rawLines, Map<int, int> blocks) {
  final lines = List<String>.from(rawLines);
  for (final entry in blocks.entries) {
    for (var index = entry.key; index <= entry.value; index++) {
      lines[index] = ' ' * lines[index].length;
    }
  }
  return lines.join('\n');
}

bool _overlapsProtectedSpan(
  List<_SourceSpan> spans,
  int fromIndex,
  int start,
  int end,
) {
  for (var index = fromIndex; index < spans.length; index++) {
    final span = spans[index];
    if (span.start >= end) return false;
    if (span.end > start) return true;
  }
  return false;
}

/// Applies [transform] to plain answer text outside fenced/indented code,
/// inline code spans, angle autolinks, and (with [preserveSemanticDetails])
/// passed-through semantic blocks. See [_escapeText] for the region rules;
/// both directions must share this walk so they cannot drift.
///
/// [openFence] is the fence that is still open at the end of [value], or null.
({String text, String? openFence}) _transformAnswerText(
  String value,
  String Function(String) transform, {
  required bool escapes,
  required bool preserveSemanticDetails,
}) {
  final lines = value.split('\n');
  final semanticBlocks = preserveSemanticDetails
      ? _semanticDetailsBlocksOutsideFences(value, lines)
      : const <int, int>{};
  final parserValue = semanticBlocks.isEmpty
      ? value
      : _blankSemanticBlockLines(lines, semanticBlocks);
  final multilineCodeSpans = _parserConfirmedMultilineCodeSpans(parserValue);
  final indentedCodeLines = _parserConfirmedIndentedCodeLines(parserValue);
  final result = <String>[];
  String? openFenceChar;
  var openFenceLength = 0;
  var inIndentedCode = false;
  var sourceStart = 0;
  var multilineSpanIndex = 0;

  for (var index = 0; index < lines.length; index++) {
    final rawLine = lines[index];
    // Normalize CRLF: split('\n') leaves a trailing '\r' the fence patterns
    // (and the downstream renderer) would otherwise mishandle.
    final line = _withoutCarriageReturn(rawLine);
    if (openFenceChar != null) {
      // Inside a fenced block: emit verbatim, closing on a matching fence line.
      result.add(line);
      final close = _closingFence.firstMatch(line);
      if (close != null) {
        final run = close.group(1)!;
        if (run[0] == openFenceChar && run.length >= openFenceLength) {
          openFenceChar = null;
          openFenceLength = 0;
        }
      }
      sourceStart += rawLine.length + 1;
      continue;
    }

    final semanticEnd = semanticBlocks[index];
    if (semanticEnd != null) {
      var blockEnd = sourceStart;
      for (var blockIndex = index; blockIndex <= semanticEnd; blockIndex++) {
        blockEnd += lines[blockIndex].length + 1;
      }
      if (!_overlapsProtectedSpan(
        multilineCodeSpans,
        multilineSpanIndex,
        sourceStart,
        blockEnd,
      )) {
        // A complete semantic block outside code: pass it through verbatim.
        for (var blockIndex = index; blockIndex <= semanticEnd; blockIndex++) {
          result.add(_withoutCarriageReturn(lines[blockIndex]));
        }
        inIndentedCode = false;
        sourceStart = blockEnd;
        index = semanticEnd;
        continue;
      }
    }

    final isBlank = line.trim().isEmpty;
    final isIndented = _indentedCodeLine.hasMatch(line);
    if (inIndentedCode) {
      if (isBlank || isIndented) {
        result.add(line);
        sourceStart += rawLine.length + 1;
        continue;
      }
      inIndentedCode = false;
    }

    if (isIndented &&
        !_semanticDetailsBlockStart.hasMatch(line) &&
        indentedCodeLines.contains(index)) {
      inIndentedCode = true;
      result.add(line);
      sourceStart += rawLine.length + 1;
      continue;
    }

    final open =
        _openingBacktickFence.firstMatch(line) ??
        _openingTildeFence.firstMatch(line);
    if (open != null) {
      final run = open.group(1)!;
      openFenceChar = run[0];
      openFenceLength = run.length;
      result.add(line);
      sourceStart += rawLine.length + 1;
      continue;
    }

    // Outside any code block: preserve only parser-recognized inline code and
    // angle autolinks. In particular, `<details>` and `<summary>` do not match
    // these alternatives and remain escaped.
    final escapedLine = _transformInlineMarkdownLine(
      line,
      sourceStart: sourceStart,
      protectedSpans: multilineCodeSpans,
      spanIndex: multilineSpanIndex,
      transform: transform,
    );
    result.add(escapedLine.text);
    multilineSpanIndex = escapedLine.nextSpanIndex;
    sourceStart += rawLine.length + 1;
  }

  if (nestedFenceOpening.hasMatch(value)) {
    // Both directions ask the same of the same text, so that they agree: of one
    // that has the semantic blocks' tags and no other.
    final given = lines.map(_withoutCarriageReturn).toList(growable: false);
    final plain = escapes ? given : result;
    final inBlocks = {
      for (final MapEntry(key: first, value: last) in semanticBlocks.entries)
        for (var index = first; index <= last; index++) index,
    };
    final asked = [
      for (final (index, line) in (escapes ? result : given).indexed)
        inBlocks.contains(index) ? line : line.replaceAll('<', '&lt;'),
    ];
    final nested = _parserConfirmedNestedCodeLines(asked);
    // A tag among them must make no section with nothing escaped.
    if (!nested.any((index) => _detailsTagHint.hasMatch(plain[index])) ||
        _hasSameSections([
          for (final (index, line) in asked.indexed)
            nested.contains(index) ? plain[index] : line,
        ], asked)) {
      for (final index in nested) {
        result[index] = given[index];
      }
    }
  }

  return (
    text: result.join('\n'),
    openFence: openFenceChar == null ? null : openFenceChar * openFenceLength,
  );
}
