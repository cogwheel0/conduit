import 'dart:convert';

import 'package:html_unescape/html_unescape.dart';
import 'package:markdown/markdown.dart' as md;

import 'code_interpreter_runs.dart';
import 'details_block_syntax.dart';
import 'linear_inline_syntaxes.dart' show conduitGitHubWebExtensionSet;
import 'markdown_preprocessor.dart';
import 'math_spans.dart';
import 'message_blocks.dart';
import 'next_in_text.dart';
import 'semantic_details.dart';
import 'streaming_markdown_completion.dart';
import 'tool_results.dart';

final _detailsOpenPattern = RegExp(r'<details\b', caseSensitive: false);
final _toolCallsType = RegExp('type="tool_calls"', caseSensitive: false);
final _detailsTagHint = RegExp('<details', caseSensitive: false);

final _attributeUnescape = HtmlUnescape();

/// Drops a trailing Open WebUI tool-call block whose `</details>` has not
/// arrived yet, so a half-streamed call never shows as raw text.
///
/// This is the mobile renderer's streaming rule, unchanged: it looks only at
/// the last `tool_calls` opener anywhere in [input] and does not know about
/// code.
String stripTrailingIncompleteToolCallDetails(String input) {
  if (input.isEmpty || !_detailsOpenPattern.hasMatch(input)) {
    return input;
  }

  final lastOpen = _lastToolCallOpener(input);
  if (lastOpen == null) {
    return input;
  }

  final trailing = input.substring(lastOpen).toLowerCase();
  if (trailing.contains('</details>')) {
    return input;
  }

  return input.substring(0, lastOpen).trimRight();
}

/// Where the last `<details …>` tag of [input] that names the tool-call type
/// starts. A tag runs to its first `>`, over any `<details` inside it.
int? _lastToolCallOpener(String input) {
  final opening = NextInText(input, _detailsOpenPattern);
  final tagEnd = NextInText(input, '>');
  final type = NextInText(input, _toolCallsType);
  int? last;
  var start = opening.from(0);
  while (start < input.length) {
    final end = tagEnd.from(start);
    if (end == input.length) break;
    if (type.from(start) < end) {
      last = start;
      start = opening.from(end);
    } else {
      start = opening.from(start + 1);
    }
  }
  return last;
}

/// Prepares assistant content for display the way the mobile renderer does
/// before it parses markdown: [ConduitMarkdownPreprocessor.normalize], plus,
/// while [streaming], [stripTrailingIncompleteToolCallDetails] and
/// [completeStreamingMarkdown].
String prepareAssistantMarkdown(String content, {required bool streaming}) {
  final normalized = ConduitMarkdownPreprocessor.normalize(content);
  if (!streaming) return normalized;
  final stripped = stripTrailingIncompleteToolCallDetails(normalized);
  // A stripped tool call means the prose before it was already finished; do
  // not rewrite it, which also keeps incremental checkpoints in parity.
  if (stripped != normalized) return stripped;
  return completeStreamingMarkdown(stripped);
}

/// Splits an assistant message into ordered [MessageBlock]s: answer text,
/// reasoning, tool calls, code-interpreter runs and other `<details>`
/// sections.
///
/// [content] is the message content as stored and as the mobile renderer
/// receives it (Open WebUI-style markdown with semantic `<details>` blocks).
/// The result shows the same thing the mobile renderer shows for the same
/// input, because it is the same parse:
///
/// 1. [prepareAssistantMarkdown] (normalize; while [streaming], drop a
///    trailing unfinished tool call);
/// 2. [MathTokenizer] outside `<details>` opening tags, since display-math
///    tokens add blank lines that can move a tag onto its own line;
/// 3. `package:markdown` with [DetailsBlockSyntax] and the GitHub-web
///    extension set, recording which top-level lines each `<details>` block
///    consumed. Blocks inside code, or escaped as `&lt;details&gt;` (model
///    text cannot spoof a section, issue #549), never reach the syntax.
///
/// Then the math tokens are turned back into their source, so text and
/// bodies hold the original markdown.
///
/// Field values follow the mobile renderer's, including its entity decoding
/// of attributes and bodies. Tool calls directly next to each other merge
/// into one [ToolCallsMessageBlock]; `groupSectionsOf` and
/// `sectionsFormGroup` say which sections show as one group.
///
/// While [streaming], a top-level semantic `<details>` block that has not
/// closed yet is dropped with everything after it, nested sections included;
/// the mobile renderer shows such a block as raw text, or, when a nested
/// section inside it has closed, as a section with the rest of the outer
/// block leaking out as answer text. A truncated opening tag is dropped in
/// both modes by the normalizer. When not streaming, blocks come out exactly
/// as on mobile, an unterminated one as text.
///
/// Text between sections merges into one [TextMessageBlock].
///
/// Limits: `<details>` nested in a list item or blockquote stays in its text
/// block (the mobile renderer draws it there; a plain renderer shows the
/// escaped tag), and a nested `<details>` inside a section body stays in that
/// body's markdown.
List<MessageBlock> segmentAssistantMessage(
  String content, {
  bool streaming = false,
}) {
  final prepared = prepareAssistantMarkdown(content, streaming: streaming);
  if (prepared.trim().isEmpty) return const <MessageBlock>[];
  if (!_detailsTagHint.hasMatch(prepared)) {
    return <MessageBlock>[TextMessageBlock(_tidyText(prepared))];
  }

  final (:tokenizer, :lines, :records) = _parseSections(prepared);
  final builder = _BlockListBuilder(tokenizer);
  var cursor = 0;
  for (final record in records) {
    builder.addText(_joinLines(lines, cursor, record.start));
    cursor = record.end;
    final node = record.node;
    if (streaming &&
        DetailsBlockSyntax.unclosedDepth(
              lines.sublist(record.start, record.end).map((l) => l.content),
            ) >
            0) {
      // Still open at the end of the stream. A nested section that has
      // closed makes the syntax return a section anyway, with the outer
      // block's later text leaking out as answer text; hold the whole
      // section back instead, as an unclosed one is.
      builder.addText(
        dropUnterminatedSemanticDetails(
          _joinLines(lines, record.start, record.end),
        ),
      );
      continue;
    }
    if (node is md.Element && node.tag == 'details') {
      builder.addDetails(node, groupable: true);
      continue;
    }
    if (node is md.Element && node.tag == 'div') {
      // `</details>` followed by more text on its line: the syntax returns
      // the section plus the trailing text, entity-decoded and re-parsed.
      // The mobile renderer parses this shape as a block around the section,
      // so never groups the section with its neighbours.
      final details = node.children!.first as md.Element;
      builder.addDetails(details, groupable: false);
      final raw = _joinLines(lines, record.start, record.end);
      final closing = raw.toLowerCase().lastIndexOf('</details>');
      builder.addText(
        _attributeUnescape
            .convert(raw.substring(closing + '</details>'.length))
            .trimLeft(),
      );
      continue;
    }
    // No `</details>` before the end of the message: the syntax consumed
    // every remaining line and returned them as one raw paragraph.
    final raw = _joinLines(lines, record.start, record.end);
    builder.addText(streaming ? dropUnterminatedSemanticDetails(raw) : raw);
  }
  builder.addText(_joinLines(lines, cursor, lines.length));
  return builder.build();
}

/// Steps 2 and 3 of [segmentAssistantMessage] over [prepared] content: the
/// math tokenizer, its lines, and which top-level lines each `<details>`
/// block consumed.
({MathTokenizer tokenizer, List<md.Line> lines, List<_DetailsRecord> records})
_parseSections(String prepared) {
  final tokenizer = MathTokenizer();
  final tokenized = tokenizeMathOutsideDetailsTags(tokenizer, prepared);
  final lines = LineSplitter.split(tokenized)
      .map(md.Line.new)
      .toList(growable: false);
  final recorder = _RecordingDetailsSyntax(lines);
  final document = md.Document(
    extensionSet: conduitGitHubWebExtensionSet,
    blockSyntaxes: <md.BlockSyntax>[recorder],
    encodeHtml: false,
  );
  md.BlockParser(lines, document).parseLines();
  return (tokenizer: tokenizer, lines: lines, records: recorder.records);
}

/// How many sections the app draws in [content], an answer as it is stored:
/// those in list items and quotes, too.
int drawnSectionCount(String content) {
  final tokenized = tokenizeMathOutsideDetailsTags(
    MathTokenizer(),
    prepareAssistantMarkdown(content, streaming: false),
  );
  final nodes = md.BlockParser(
    LineSplitter.split(tokenized).map(md.Line.new).toList(growable: false),
    md.Document(
      extensionSet: conduitGitHubWebExtensionSet,
      blockSyntaxes: const <md.BlockSyntax>[DetailsBlockSyntax()],
      encodeHtml: false,
    ),
  ).parseLines();
  int count(Iterable<md.Node> nodes) => nodes.whereType<md.Element>().fold(
    0,
    (sum, node) =>
        sum +
        (node.tag == 'details' ? 1 : 0) +
        count(node.children ?? const []),
  );
  return count(nodes);
}

/// [content] as stored, cut into its top-level `<details>` sections and the
/// text around them, in order; joined, the pieces are [content] exactly.
///
/// The sections are those the segmenter's block syntax finds in the stored
/// text itself, never in [prepareAssistantMarkdown]'s output, whose
/// normalizing changes the text. So a tag in code, in running text or never
/// closed stays text, words after a closing tag on its line are text, and a
/// section the renderer only finds after normalizing (one opened mid-line)
/// stays in the text piece it is in, as written. For an edit that replaces
/// an answer's words and keeps its sections as they are stored.
List<({bool section, String source})> assistantContentPieces(String content) {
  final whole = <({bool section, String source})>[
    if (content.isNotEmpty) (section: false, source: content),
  ];
  if (!_detailsTagHint.hasMatch(content)) return whole;
  final raw = content.split('\n');
  final starts = <int>[];
  var at = 0;
  for (final line in raw) {
    starts.add(at);
    at += line.length + 1;
  }
  final lines = raw.map(md.Line.new).toList(growable: false);
  final recorder = _RecordingDetailsSyntax(lines);
  final document = md.Document(
    extensionSet: conduitGitHubWebExtensionSet,
    blockSyntaxes: <md.BlockSyntax>[recorder],
    encodeHtml: false,
  );
  md.BlockParser(lines, document).parseLines();

  final pieces = <({bool section, String source})>[];
  var cursor = 0;
  void text(int end) {
    if (end > cursor) {
      pieces.add((section: false, source: content.substring(cursor, end)));
      cursor = end;
    }
  }

  for (final record in recorder.records) {
    final node = record.node;
    if (node is! md.Element || (node.tag != 'details' && node.tag != 'div')) {
      continue;
    }
    final start = starts[record.start];
    final last = record.end - 1;
    var end = starts[last] + raw[last].length;
    if (node.tag == 'div') {
      // Words after `</details>` on its line are the answer's text.
      final closing = content
          .substring(start, end)
          .toLowerCase()
          .lastIndexOf('</details>');
      end = start + closing + '</details>'.length;
    }
    text(start);
    pieces.add((section: true, source: content.substring(start, end)));
    cursor = end;
  }
  text(content.length);
  return pieces;
}

String _joinLines(List<md.Line> lines, int start, int end) =>
    [for (var index = start; index < end; index++) lines[index].content]
        .join('\n');

/// Text block markdown: leading blank lines and trailing whitespace go;
/// leading indentation on the first line stays (it can make indented code).
String _tidyText(String text) {
  var start = 0;
  while (true) {
    final newline = text.indexOf('\n', start);
    if (newline == -1 || text.substring(start, newline).trim().isNotEmpty) {
      break;
    }
    start = newline + 1;
  }
  return text.substring(start).trimRight();
}

final class _DetailsRecord {
  const _DetailsRecord(this.start, this.end, this.node);

  /// First top-level line the block consumed, and one past the last.
  final int start;
  final int end;
  final md.Node node;
}

/// [DetailsBlockSyntax], noting the top-level lines each block consumed.
/// Child parsers (blockquotes, list items, trailing text) have their own
/// line lists and are not recorded.
final class _RecordingDetailsSyntax extends DetailsBlockSyntax {
  _RecordingDetailsSyntax(List<md.Line> lines)
    : _lines = lines,
      _index = Map<md.Line, int>.identity()
        ..addEntries([
          for (var index = 0; index < lines.length; index++)
            MapEntry(lines[index], index),
        ]);

  final List<md.Line> _lines;
  final Map<md.Line, int> _index;
  final List<_DetailsRecord> records = <_DetailsRecord>[];

  @override
  md.Node parse(md.BlockParser parser) {
    final topLevel = identical(parser.lines, _lines);
    final start = topLevel ? _index[parser.current]! : -1;
    final node = super.parse(parser);
    if (topLevel) {
      final end = parser.isDone ? _lines.length : _index[parser.current]!;
      records.add(_DetailsRecord(start, end, node));
    }
    return node;
  }
}

final class _BlockListBuilder {
  _BlockListBuilder(this._tokenizer);

  final MathTokenizer _tokenizer;
  final List<MessageBlock> _blocks = <MessageBlock>[];
  List<MessageToolCall>? _openGroup;
  bool _openGroupStandalone = false;

  void addText(String tokenized) {
    final text = _tidyText(_tokenizer.restore(tokenized));
    if (text.trim().isEmpty) return;
    _closeGroup();
    final last = _blocks.isEmpty ? null : _blocks.last;
    if (last is TextMessageBlock) {
      _blocks[_blocks.length - 1] = TextMessageBlock(
        '${last.markdown}\n\n$text',
      );
      return;
    }
    _blocks.add(TextMessageBlock(text));
  }

  void addDetails(md.Element element, {required bool groupable}) {
    final attributes = element.attributes;
    final type = attributes['type']?.trim() ?? '';
    final done = attributes['done'];
    final status = attributes['status'];
    final terminalTool =
        type == 'tool_calls' &&
        (status == 'failed' || status == 'incomplete' || status == 'rejected');
    final isDone = done == 'true' || terminalTool;
    final isPending =
        !isDone && (done != null || (type == 'tool_calls' && status != null));
    final body = _restore(_decode(attributes['body_markdown']));
    final children = element.children ?? const <md.Node>[];
    final summary =
        children.isNotEmpty &&
            children.first is md.Element &&
            (children.first as md.Element).tag == 'summary'
        ? _restore(children.first.textContent.trim())
        : '';

    if (type == 'tool_calls') {
      final call = _toolCall(attributes, isDone: isDone, isPending: isPending);
      final run = attributes['tool_id'] == 'builtin:execute_code'
          ? _executeCodeBlock(call, standalone: !groupable)
          : null;
      if (run != null) {
        _closeGroup();
        _blocks.add(run);
        return;
      }
      final group = _openGroup;
      if (groupable && group != null && !_openGroupStandalone) {
        group.add(call);
        return;
      }
      _closeGroup();
      _openGroup = <MessageToolCall>[call];
      _openGroupStandalone = !groupable;
      return;
    }

    _closeGroup();
    switch (type) {
      case 'reasoning':
        final rawDuration = attributes['duration']?.trim() ?? '';
        _blocks.add(
          ReasoningMessageBlock(
            summary: summary,
            durationSeconds: rawDuration.isEmpty
                ? null
                : int.tryParse(rawDuration) ?? 0,
            done: isDone,
            pending: isPending,
            body: body,
            standalone: !groupable,
          ),
        );
      case 'code_interpreter':
        final parts = _splitCodeInterpreterBody(body);
        _blocks.add(
          CodeInterpreterMessageBlock(
            code: parts.code,
            language: parts.language,
            output: parts.output,
            done: isDone,
            pending: isPending,
            run: codeInterpreterRunOf(parts.output),
            standalone: !groupable,
          ),
        );
      default:
        _blocks.add(
          DetailsMessageBlock(
            type: type,
            summary: summary,
            body: body,
            done: isDone,
            pending: isPending,
          ),
        );
    }
  }

  MessageToolCall _toolCall(
    Map<String, String> attributes, {
    required bool isDone,
    required bool isPending,
  }) {
    final result = _restore(_decode(attributes['result']));
    final files = attributes['files'];
    final embeds = attributes['embeds'];
    final status = attributes['status'];
    return MessageToolCall(
      id: attributes['id'] ?? '',
      name: _decode(attributes['name']).trim(),
      arguments: _restore(_decode(attributes['arguments'])),
      result: result,
      done: isDone,
      pending: isPending,
      status: status,
      isError: status == 'failed' || _isToolResultError(result, attributes),
      files: files == null || files.isEmpty ? null : _decode(files),
      embeds: embeds == null || embeds.isEmpty ? null : _decode(embeds),
      runningLabel: _decode(attributes['running_label']).trim(),
      completedLabel: _decode(attributes['display_label']).trim(),
      nameIsTitle: attributes['name_is_title'] == 'true',
      toolId: _decode(attributes['tool_id']).trim(),
    );
  }

  String _restore(String value) => _tokenizer.restore(value);

  /// Open WebUI's own `execute_code` tool, as the code-interpreter run it
  /// is: its code from the arguments and its run from the result. Null,
  /// leaving the tool row, when the arguments hold no code or the result is
  /// not a run; and, without a result, unless it is running: a call that
  /// waits on the user, was refused, failed or was cut off keeps the row,
  /// which says so as the web's `ToolCallDisplay.svelte` does.
  CodeInterpreterMessageBlock? _executeCodeBlock(
    MessageToolCall call, {
    required bool standalone,
  }) {
    final arguments = parseToolResultJson(call.arguments);
    final code = arguments is Map ? arguments['code'] : null;
    if (code is! String) return null;
    final CodeInterpreterRun? run;
    if (call.result.isEmpty) {
      if (!const {null, '', 'in_progress', 'completed'}.contains(call.status)) {
        return null;
      }
      run = null;
    } else {
      run = executeCodeRunOf(call);
      if (run == null) return null;
    }
    return CodeInterpreterMessageBlock(
      code: code,
      language: 'python',
      output: '',
      done: call.done,
      pending: call.pending,
      run: run,
      standalone: standalone,
    );
  }

  void _closeGroup() {
    final group = _openGroup;
    if (group == null) return;
    _blocks.add(ToolCallsMessageBlock(group, standalone: _openGroupStandalone));
    _openGroup = null;
    _openGroupStandalone = false;
  }

  List<MessageBlock> build() {
    _closeGroup();
    return List<MessageBlock>.unmodifiable(_blocks);
  }
}

String _decode(String? input) =>
    input == null || input.isEmpty ? '' : _attributeUnescape.convert(input);

// The fence rules Conduit's semantic builder uses (CommonMark): a backtick
// fence's info string has no backtick; a fence closes on a run of the same
// character at least as long, followed only by whitespace.
final _openingBacktickFence = RegExp(r'^ {0,3}(`{3,})([^`]*)$');
final _openingTildeFence = RegExp(r'^ {0,3}(~{3,})(.*)$');

/// Code, language and output from a code-interpreter body: Conduit and Open
/// WebUI write the code as the body's leading fence and any output after it.
({String code, String language, String output}) _splitCodeInterpreterBody(
  String body,
) {
  final trimmed = body.trim();
  final lines = trimmed.split('\n');
  final open =
      _openingBacktickFence.firstMatch(lines.first) ??
      _openingTildeFence.firstMatch(lines.first);
  if (open == null) return (code: '', language: '', output: trimmed);
  final fence = open[1]!;
  final info = open[2]!.trim();
  final language = info.isEmpty ? '' : info.split(RegExp(r'\s')).first;
  final closing = RegExp(
    '^ {0,3}${RegExp.escape(fence[0])}{${fence.length},}[ \\t]*\$',
  );
  for (var index = 1; index < lines.length; index++) {
    if (closing.hasMatch(lines[index])) {
      return (
        code: lines.sublist(1, index).join('\n'),
        language: language,
        output: lines.sublist(index + 1).join('\n').trim(),
      );
    }
  }
  return (code: lines.sublist(1).join('\n'), language: language, output: '');
}

bool _isToolResultError(String resultText, Map<String, String> attributes) {
  final parsed = parseToolResultJson(resultText);
  return isToolErrorValue(
    toolResultPartsText(
          parsed,
          structuredOpenWebUi: attributes.containsKey('status'),
        ) ??
        parsed,
  );
}
