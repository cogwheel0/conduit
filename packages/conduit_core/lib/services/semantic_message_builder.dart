import 'dart:convert';

import 'package:conduit_markdown/conduit_markdown.dart'
    show
        FencedLine,
        FencedText,
        LongAlphanumericRunSyntax,
        conduitGitHubWebExtensionSet,
        drawnSectionCount,
        isMarkedCode,
        markedCode,
        matchWellFormedSemanticDetailsBlocks,
        spreadSemanticOpeners,
        readFences,
        verbatimInline;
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
        // Each line gets a mark, one that quotes something too: readers take one
        // off.
        : LineSplitter.split(normalized).map((line) => '> $line').join('\n');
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
            _readFences(
              _withWholeOpeners(text)
                  .split('\n')
                  .map(_withoutCarriageReturn)
                  .toList(),
              withBlocks: true,
            ).sections.isNotEmpty;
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

/// A line separator is the end of a line to the patterns that read a tag, and
/// so of its value.
String _escape(String value) => _semanticHtmlEscape
    .convert(value)
    .replaceAll('\u2028', '&#8232;')
    .replaceAll('\u2029', '&#8233;');

final _indentedCodeLine = RegExp(r'^(?:    | {0,3}\t)');

final _semanticTagStart = RegExp(
  r'^\s*(?:<|&(?:amp;)*(?:lt|#0060);)/?details(?![\w-])',
  caseSensitive: false,
);
final _semanticDetailsBlockStart = RegExp(
  r'^ {0,3}(?:<|&(?:amp;)*(?:lt|#0060);)details(?![\w-])',
  caseSensitive: false,
);

/// Whether [line] holds a section's tag as written that may come to open one
/// though it is code by its indent: what the parser gives an item or a quote of
/// the code beside it hangs on many things, so no such line is left as it is.
///
/// The tag leads the line, behind the marks of quotes and items or not. Or it is
/// one of a tool, or goes on in the next line: behind words, the preparation
/// gives that a line of its own.
bool _mayOpenSection(String line) =>
    _detailsTag.hasMatch(line) &&
    (_leadingSectionTag.hasMatch(line) ||
        _toolCalls.hasMatch(line) ||
        _endsInTag.hasMatch(line));

final _leadingSectionTag = RegExp(
  r'^(?:\s|>|[-*+]\s|\d{1,9}[.)]\s)*</?details(?![\w-])',
  caseSensitive: false,
);
final _toolCalls = RegExp('tool_calls', caseSensitive: false);
final _endsInTag = RegExp(r'details\s*$', caseSensitive: false);

/// The marks a line begins with: of quotes, whose `&gt;` was escaped, and of list
/// items.
final escapedContainerMarks = RegExp(
  r'^[ \t]*(?:(?:&gt;|[-*+](?=[ \t])|\d{1,9}[.)](?=[ \t]))[ \t]*)+',
);

String _restoreMarkdownBlockquotePrefix(String line) => line.replaceFirstMapped(
  escapedContainerMarks,
  (match) => match[0]!.replaceAll('&gt;', '>'),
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
      // What is drawn has its tags escaped: none begins a block of HTML there.
    ).parse(markedLines.join('\n').replaceAll('<', 'x'));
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

/// [value] with [transform] for all but what the parser takes as it is written
/// ([verbatimInline]): there an entity would change what is shown.
String _transformInlineMarkdownSegment(
  String value,
  String Function(String) transform,
) => value.splitMapJoin(
  verbatimInline,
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
/// malformed or unterminated is escaped, and blocks inside code stay code. Raw
/// output in an attribute of such a block does not spoil it ([_withWholeOpeners]).
///
/// What is fenced code [readFences] says, which mends the fences of the text that
/// is drawn, including unclosed ones (which extend to the end of their container
/// or of the input, e.g. mid-stream).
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
}) {
  final whole = preserveSemanticDetails ? _withWholeOpeners(value) : value;
  ({String text, String? openFence, int sections, bool tagLeft}) escape({
    required bool keepsTags,
  }) => _transformAnswerText(
    whole,
    _semanticTextEscape.convert,
    escapes: true,
    preserveSemanticDetails: preserveSemanticDetails,
    keepsTags: keepsTags,
  );
  var escaped = escape(keepsTags: true);
  // What is code to one reader may be none to the parser that draws it. Where
  // that would make a section of a tag in there, none is kept as written.
  if (escaped.tagLeft && drawnSectionCount(escaped.text) > escaped.sections) {
    escaped = escape(keepsTags: false);
  }
  return (text: escaped.text, openFence: escaped.openFence);
}

/// [value] with the opening tags of its sections on one line each
/// ([spreadSemanticOpeners]), where that makes a section that passes through:
/// any other, as in code, also in that of a section, stays as it was written.
String _withWholeOpeners(String value) {
  var openers = spreadSemanticOpeners(value);
  // Without the ones left as they are, the text around the others reads
  // differently: they are looked at again, but not without end.
  for (var round = 0; round < 3 && openers.isNotEmpty; round++) {
    final text = StringBuffer();
    final openerLines = <int>[];
    var from = 0;
    var line = 0;
    for (final (:start, :end, :tag) in openers) {
      final before = value.substring(from, start);
      text
        ..write(before)
        ..write(tag);
      line += '\n'.allMatches(before).length;
      openerLines.add(line);
      from = end;
    }
    text.write(value.substring(from));
    final whole = text.toString();
    final lines = whole.split('\n').map(_withoutCarriageReturn).toList();
    final passed = _linesOfSections(lines);
    final kept = [
      for (final (index, opener) in openers.indexed)
        if (passed.contains(openerLines[index])) opener,
    ];
    if (kept.length == openers.length) return whole;
    openers = kept;
  }
  return value;
}

/// The lines of [lines] that belong to a section passing through, but for the code
/// in it, as the one who draws it reads that: what is said there is an example.
Set<int> _linesOfSections(List<String> lines) {
  final sections = _readFences(lines, withBlocks: true).sections;
  final passed = <int>{};
  for (var first = 0; first < lines.length; first++) {
    final last = sections[first];
    if (last == null) continue;
    passed.addAll([first, last]);
    final section = lines.sublist(first, last + 1).join('\n');
    final drawn = readFences(section).lines;
    // An example that isn't whole has tags that end the wrong code.
    final asWords = readFences(section, sections: const <int, int>{}).lines;
    for (var index = 0; index < drawn.length; index++) {
      if (!_isCode(drawn[index]) || !_isCode(asWords[index])) {
        passed.add(first + index);
      }
    }
    first = last;
  }
  return passed;
}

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

/// A section's tag, however often it is escaped: undoing the escapes finds the
/// same lines.
final _sectionTag = RegExp(
  r'(?:<|&(?:amp;)*(?:lt|#0060);)/?details(?![\w-])',
  caseSensitive: false,
);
final _detailsTag = RegExp(r'</?details(?![\w-])', caseSensitive: false);
final _quoteMarks = RegExp(r'[ \t>]*');

final _detailsTagHint = RegExp('<details', caseSensitive: false);

bool _isCode(FencedLine line) =>
    line == FencedLine.code || line == FencedLine.nested;

/// The fences of [lines], and the complete semantic blocks that start outside
/// fenced code.
FencedText _readFences(List<String> lines, {required bool withBlocks}) {
  final text = lines.join('\n');
  if (!withBlocks || !_detailsTagHint.hasMatch(text)) {
    return readFences(text, sections: const <int, int>{});
  }
  final first = readFences(
    text,
    sections: matchWellFormedSemanticDetailsBlocks(lines),
  );
  final codeLines = {
    for (final (index, line) in first.lines.indexed)
      if (_isCode(line)) index,
  };
  if (codeLines.isEmpty) return first;
  // Match again with fenced lines as plain text, so a `<details>` example in
  // a code fence cannot count as a wrapper around the blocks after it.
  return readFences(
    text,
    sections: matchWellFormedSemanticDetailsBlocks(lines, codeLines: codeLines),
  );
}

/// [rawLines] with their fenced code and semantic blocks blanked (same offsets),
/// so parser confirmation sees each as a block boundary, and no code span or
/// indented code can extend into or out of one.
String _blankFencesAndBlocks(List<String> rawLines, FencedText fences) {
  final lines = [
    for (final (index, line) in rawLines.indexed)
      fences.lines[index] == FencedLine.none ? line : ' ' * line.length,
  ];
  for (final entry in fences.sections.entries) {
    for (var index = entry.key; index <= entry.value; index++) {
      lines[index] = ' ' * lines[index].length;
    }
  }
  return lines.join('\n');
}

/// Applies [transform] to plain answer text outside fenced/indented code,
/// inline code spans, angle autolinks, and (with [preserveSemanticDetails])
/// passed-through semantic blocks. See [_escapeText] for the region rules;
/// both directions must share this walk so they cannot drift.
///
/// Code stays as it is but for a line with a section's tag that could open one:
/// always in nested code, in code by its indent where the tag may come to lead a
/// line, and in all code unless [keepsTags]. Such a line is escaped whole and
/// marked ([markedCode]); only marked ones are undone. Unless [keepsTags], a line
/// with a tag in a code span is escaped whole, too: then none is left.
///
/// [openFence] is the fence that is still open at the end of [value], or null,
/// and [sections] how many blocks passed through. [tagLeft] says whether a
/// section's tag is left as written anywhere else.
({String text, String? openFence, int sections, bool tagLeft})
_transformAnswerText(
  String value,
  String Function(String) transform, {
  required bool escapes,
  required bool preserveSemanticDetails,
  bool keepsTags = true,
}) {
  String code(String line, {required bool keepsTag}) {
    if (!escapes) return isMarkedCode(line) ? transform(line) : line;
    if (!isMarkedCode(line) && (keepsTag || !_detailsTag.hasMatch(line))) {
      return line;
    }
    // The marks of the quotes it stands in are no code.
    final start = _quoteMarks.matchAsPrefix(line)!.end;
    return line.substring(0, start) +
        markedCode(transform(line.substring(start)));
  }

  final rawLines = value.split('\n');
  // Normalize CRLF: split('\n') leaves a trailing '\r' the downstream renderer
  // would otherwise mishandle.
  final lines = rawLines.map(_withoutCarriageReturn).toList(growable: false);
  final fences = _readFences(lines, withBlocks: preserveSemanticDetails);
  final parserValue = _blankFencesAndBlocks(rawLines, fences);
  final multilineCodeSpans = _parserConfirmedMultilineCodeSpans(parserValue);
  final indentedCodeLines = _parserConfirmedIndentedCodeLines(parserValue);
  final result = <String>[];
  var inIndentedCode = false;
  var tagLeft = false;
  var sourceStart = 0;
  var multilineSpanIndex = 0;

  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];
    final start = sourceStart;
    sourceStart += rawLines[index].length + 1;

    final semanticEnd = fences.sections[index];
    if (semanticEnd != null) {
      // A complete semantic block outside code: pass it through verbatim.
      result.addAll(lines.getRange(index, semanticEnd + 1));
      for (index++; index <= semanticEnd; index++) {
        sourceStart += rawLines[index].length + 1;
      }
      index = semanticEnd;
      inIndentedCode = false;
      continue;
    }

    final fenced = fences.lines[index];
    if (_isCode(fenced)) {
      final keepsTag = fenced == FencedLine.code && keepsTags;
      tagLeft |= keepsTag && _detailsTag.hasMatch(line);
      inIndentedCode = false;
      result.add(code(line, keepsTag: keepsTag));
      continue;
    }

    final isBlank = line.trim().isEmpty;
    final isIndented =
        _indentedCodeLine.hasMatch(line) &&
        // The parser is asked without the fences, and the lists they are in.
        (fences.indented.contains(index) || !_sectionTag.hasMatch(line));
    inIndentedCode = inIndentedCode
        ? isBlank || isIndented
        : isIndented && indentedCodeLines.contains(index);
    if (inIndentedCode) {
      final text = code(line, keepsTag: keepsTags && !_mayOpenSection(line));
      tagLeft |= _detailsTag.hasMatch(text);
      result.add(text);
      continue;
    }

    // Outside any code block: preserve only parser-recognized inline code and
    // angle autolinks. In particular, `<details>` and `<summary>` do not match
    // these alternatives and remain escaped.
    final escapedLine = _transformInlineMarkdownLine(
      line,
      sourceStart: start,
      // A tag that leads its line can end the paragraph of a code span.
      protectedSpans: _semanticTagStart.hasMatch(line)
          ? const <_SourceSpan>[]
          : multilineCodeSpans,
      spanIndex: multilineSpanIndex,
      transform: transform,
    );
    final keepsTag = keepsTags || !escapes || !_detailsTag.hasMatch(line);
    final text = keepsTag ? escapedLine.text : transform(line);
    tagLeft |= _detailsTag.hasMatch(text);
    result.add(text);
    multilineSpanIndex = escapedLine.nextSpanIndex;
  }

  return (
    text: result.join('\n'),
    openFence: fences.open,
    sections: fences.sections.length,
    tagLeft: tagLeft,
  );
}
