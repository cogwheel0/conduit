import 'package:markdown/markdown.dart' as md;

import 'code_tags.dart' show codeAsWritten;
import 'fences.dart';
import 'linear_inline_syntaxes.dart';

/// A half-open range of source offsets.
final class SourceRange {
  const SourceRange(this.start, this.end, {this.isBlockCode = false});

  final int start;
  final int end;

  /// Whether it is a line of fenced or indented code.
  final bool isBlockCode;

  @override
  String toString() => 'SourceRange($start, $end)';
}

// Line-anchored fence patterns, mirroring the markdown block parser
// (CommonMark fenced code blocks) exactly as Conduit's semantic message builder
// does when it escapes answer text. A backtick fence opens on 3+ backticks
// (0-3 spaces indent) whose info string has no backtick; a tilde fence opens
// on 3+ tildes. A fence closes on a run of the same character at least as long
// as the opener, followed only by whitespace.
final _openingBacktickFence = RegExp(r'^ {0,3}(`{3,})[^`]*$');
final _openingTildeFence = RegExp(r'^ {0,3}(~{3,}).*$');
final _closingFence = RegExp(r'^ {0,3}(`{3,}|~{3,})[ \t]*$');
final _indentedCodeLine = RegExp(r'^(?:    | {0,3}\t)');
final _detailsBlockStart = RegExp(
  r'^[^\S\t]{0,3}<details(?:\s+[^>]*)?>',
  caseSensitive: false,
);

// The Markdown package's line-local CodeSyntax, AutolinkSyntax and
// EmailAutolinkSyntax.
final _verbatimInline = RegExp(
  r'(?<!`)(`+(?!`))(.*?[^`])\1(?!`)|'
  r'<(?:[a-zA-Z][a-zA-Z\-\+\.]+):(?://)?[^\s>]*>|'
  r'''<[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-zA-Z0-9]'''
  r'''(?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'''
  r'''(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*>''',
);

final _backtickRun = RegExp(r'(?<!`)`+');
final _multilineCodeSpanCandidate = RegExp(
  r'(?<!`)(`+(?!`))((?:.|\n)*?[^`])\1(?!`)',
);
const int _maxMultilineCodeSpanCandidates = 4096;

/// The parts of [markdown] a markdown renderer shows verbatim: fenced and
/// indented code blocks, code spans, and angle autolinks. Sorted, merged
/// ranges.
///
/// The rules are the ones Conduit's semantic message builder uses to escape
/// answer text outside code (issue #549): a line-based fence walk that
/// matches the block parser (unclosed fences run to the end), indented code
/// and multi-line code spans only where `package:markdown` confirms them, and
/// single-line code spans and autolinks by pattern. Fences count in list
/// items and quotes, too ([fencedLines]).
///
/// Without [parse], `package:markdown` does not run, which is far cheaper:
/// indented code and multi-line code spans are then left out.
List<SourceRange> findVerbatimMarkdownRanges(
  String markdown, {
  bool parse = true,
}) {
  final lines = markdown.split('\n');
  final fenced = fencedLines(lines);
  final multilineSpans = parse
      ? _parserConfirmedMultilineCodeSpans(markdown, lines, fenced)
      : const <SourceRange>[];
  final indentedLines = parse
      ? _parserConfirmedIndentedCodeLines(markdown, lines, fenced)
      : const <int>{};
  final ranges = <SourceRange>[...multilineSpans];

  var inIndentedCode = false;
  var lineStart = 0;
  var spanIndex = 0;
  for (var index = 0; index < lines.length; index++) {
    final rawLine = lines[index];
    final line = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    final lineEnd = lineStart + rawLine.length;
    final start = lineStart;
    lineStart = lineEnd + 1;

    if (fenced[index]) {
      inIndentedCode = false;
      ranges.add(SourceRange(start, lineEnd, isBlockCode: true));
      continue;
    }

    final isBlank = line.trim().isEmpty;
    final isIndented = _indentedCodeLine.hasMatch(line);
    if (inIndentedCode) {
      if (isBlank || isIndented) {
        ranges.add(SourceRange(start, lineEnd, isBlockCode: true));
        continue;
      }
      inIndentedCode = false;
    }
    if (isIndented &&
        !_detailsBlockStart.hasMatch(line) &&
        indentedLines.contains(index)) {
      inIndentedCode = true;
      ranges.add(SourceRange(start, lineEnd, isBlockCode: true));
      continue;
    }

    // Prose line: code spans and autolinks outside the confirmed multi-line
    // spans that touch it.
    while (spanIndex < multilineSpans.length &&
        multilineSpans[spanIndex].end <= start) {
      spanIndex++;
    }
    var segmentStart = start;
    for (var i = spanIndex; i < multilineSpans.length; i++) {
      final span = multilineSpans[i];
      if (span.start >= lineEnd) break;
      if (span.start > segmentStart) {
        _addInline(markdown, segmentStart, span.start, ranges);
      }
      segmentStart = span.end > segmentStart ? span.end : segmentStart;
    }
    if (segmentStart < lineEnd) {
      _addInline(markdown, segmentStart, lineEnd, ranges);
    }
  }
  return _merge(ranges);
}

/// Those of [offsets] in [markdown], each at a character that begins some
/// markup, that `package:markdown` shows as code: in a code span, or in a
/// fenced or indented block, also one inside a list item or a quote.
///
/// Each is marked where it stands and looked for in what the parser made of the
/// text, so no rule about code is written again here. The markup itself is not
/// parsed. One that [beginsBlock] ends the paragraph before its line, whose
/// backticks then pair with none after it. With [blocksOnly] no code span is
/// looked for, which is far cheaper.
Set<int> offsetsInCode(
  String markdown,
  List<int> offsets, {
  bool Function(int offset)? beginsBlock,
  bool blocksOnly = false,
}) {
  // With neither a backtick, a tilde nor an indented line there is no code.
  if (offsets.isEmpty || !_mayHoldCode.hasMatch(markdown)) return const <int>{};
  final markers = _markers(markdown, 'in-code');
  final marked = StringBuffer();
  var from = 0;
  for (final (index, offset) in offsets.indexed) {
    if (beginsBlock != null && beginsBlock(offset)) {
      final line = offset == 0 ? 0 : markdown.lastIndexOf('\n', offset - 1) + 1;
      marked
        ..write(markdown.substring(from, line))
        ..write('\n');
      from = line;
    }
    marked
      ..write(markdown.substring(from, offset))
      ..write(markers.start)
      ..write(index.toRadixString(36))
      ..write(markers.end);
    from = offset + 1;
  }
  marked.write(markdown.substring(from));
  final marker = RegExp(
    '${RegExp.escape(markers.start)}([0-9a-z]+)${RegExp.escape(markers.end)}',
  );
  final found = <int>{};
  void visit(md.Node node, {required bool inCode}) {
    if (node is md.Element) {
      final code = inCode || node.tag == 'code' || node.tag == 'pre';
      for (final child in node.children ?? const <md.Node>[]) {
        visit(child, inCode: code);
      }
    } else if (inCode) {
      for (final match in marker.allMatches(node.textContent)) {
        found.add(offsets[int.parse(match[1]!, radix: 36)]);
      }
    }
  }

  final List<md.Node> nodes;
  try {
    final document = md.Document(
      extensionSet: conduitGitHubWebExtensionSet,
      inlineSyntaxes: <md.InlineSyntax>[LongAlphanumericRunSyntax()],
      encodeHtml: false,
    );
    nodes = blocksOnly
        ? md.BlockParser(
            marked.toString().split('\n').map(md.Line.new).toList(),
            document,
          ).parseLines()
        : document.parse(marked.toString());
  } catch (_) {
    // The parser fails on some broken links.
    final ranges = findVerbatimMarkdownRanges(markdown, parse: false);
    return {
      for (final offset in offsets)
        if (ranges.any((it) => it.start <= offset && offset < it.end)) offset,
    };
  }
  for (final node in nodes) {
    visit(node, inCode: false);
  }
  return found;
}

final _mayHoldCode = RegExp(r'[`~]|^[ >*+\-\d.)]*(?:    |\t)', multiLine: true);

/// Which of [lines] belong to a fenced block, its fences included, that stands in
/// no list item or quote.
List<bool> fencedCodeLines(List<String> lines) {
  final fenced = List<bool>.filled(lines.length, false);
  for (final block in fencedCodeBlocks(lines)) {
    fenced.fillRange(block.first, block.last + 1, true);
  }
  return fenced;
}

/// The fenced blocks of [lines] that stand in no list item or quote: the lines
/// of their fences. One that is not [closed] goes to the end.
List<({int first, int last, bool closed})> fencedCodeBlocks(
  List<String> lines,
) {
  final blocks = <({int first, int last, bool closed})>[];
  String? openFenceChar;
  var openFenceLength = 0;
  var first = 0;
  for (var index = 0; index < lines.length; index++) {
    final rawLine = lines[index];
    final line = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    if (openFenceChar != null) {
      final close = _closingFence.firstMatch(line);
      if (close != null) {
        final run = close.group(1)!;
        if (run[0] == openFenceChar && run.length >= openFenceLength) {
          blocks.add((first: first, last: index, closed: true));
          openFenceChar = null;
        }
      }
      continue;
    }
    final open =
        _openingBacktickFence.firstMatch(line) ??
        _openingTildeFence.firstMatch(line);
    if (open != null) {
      final run = open.group(1)!;
      openFenceChar = run[0];
      openFenceLength = run.length;
      first = index;
    }
  }
  if (openFenceChar != null) {
    blocks.add((first: first, last: lines.length - 1, closed: false));
  }
  return blocks;
}

void _addInline(String markdown, int start, int end, List<SourceRange> ranges) {
  final segment = markdown.substring(start, end);
  if (!segment.contains('`') && !segment.contains('<')) return;
  var from = 0;
  while (from < segment.length) {
    final match = _verbatimInline.allMatches(segment, from).firstOrNull;
    if (match == null) return;
    if (segment.startsWith('`', match.start) &&
        _escapedAt(segment, match.start)) {
      // `\`` is a literal backtick; as in the parser, a code span can still
      // open after it.
      from = match.start + 1;
      continue;
    }
    ranges.add(SourceRange(start + match.start, start + match.end));
    from = match.end;
  }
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

List<SourceRange> _merge(List<SourceRange> ranges) {
  if (ranges.isEmpty) return const <SourceRange>[];
  ranges.sort((a, b) => a.start.compareTo(b.start));
  final merged = <SourceRange>[ranges.first];
  for (final range in ranges.skip(1)) {
    final last = merged.last;
    if (range.start <= last.end) {
      if (range.end > last.end) {
        merged[merged.length - 1] = SourceRange(last.start, range.end);
      }
    } else {
      merged.add(range);
    }
  }
  return merged;
}

/// Masks [ranges] of [text] with inert tokens and restores them.
final class VerbatimMask {
  VerbatimMask._(this.masked, this._marker, this._originals);

  /// [text] with each range replaced by a token made of private-use
  /// characters, an `x` and digits: no whitespace, `$`, `\`, `<`, `[` or `]`.
  /// What [restore] gives back of a code block is as the model wrote it.
  factory VerbatimMask(String text, List<SourceRange> ranges) {
    if (ranges.isEmpty) {
      return VerbatimMask._(text, '', const <String>[]);
    }
    var marker = '';
    while (text.contains(marker)) {
      marker += '';
    }
    final originals = <String>[];
    final masked = StringBuffer();
    var cursor = 0;
    for (final range in ranges) {
      masked
        ..write(text.substring(cursor, range.start))
        ..write('${marker}x${originals.length}');
      final original = text.substring(range.start, range.end);
      originals.add(range.isBlockCode ? codeAsWritten(original) : original);
      cursor = range.end;
    }
    masked.write(text.substring(cursor));
    return VerbatimMask._(masked.toString(), marker, originals);
  }

  final String masked;
  final String _marker;
  final List<String> _originals;

  late final RegExp _token = RegExp('${RegExp.escape(_marker)}x(\\d+)');

  /// Whether [text] holds any token of this mask.
  bool hasToken(String text) =>
      _originals.isNotEmpty && text.contains('${_marker}x');

  /// [text] with every token turned back into the source it hid.
  String restore(String text) {
    if (!hasToken(text)) return text;
    return text.replaceAllMapped(_token, (match) {
      final index = int.parse(match[1]!);
      return index < _originals.length ? _originals[index] : match[0]!;
    });
  }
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
    // A candidate's marker sits right after its opening backticks. A marker
    // further in belongs to a candidate that opens inside this span.
    final marker = _marker.matchAsPrefix(
      match.group(0)!,
      match.group(1)!.length,
    );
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

({String start, String end}) _markers(String value, String name) {
  // Private-use sentinels are inert Markdown text. Make the pair absent from
  // the input so content cannot forge a candidate index.
  var start = 'conduit-$name';
  while (value.contains(start)) {
    start += '';
  }
  var end = '';
  while (value.contains(end) || start.contains(end)) {
    end += '';
  }
  return (start: start, end: end);
}

/// Indented-code lines the block parser confirms (an indented line that
/// continues a paragraph is not code).
Set<int> _parserConfirmedIndentedCodeLines(
  String value,
  List<String> lines,
  List<bool> fenced,
) {
  final candidates = <int>[];
  for (var index = 0; index < lines.length; index++) {
    if (fenced[index]) continue;
    final rawLine = lines[index];
    final line = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    if (line.trim().isNotEmpty &&
        _indentedCodeLine.hasMatch(line) &&
        !_detailsBlockStart.hasMatch(line)) {
      candidates.add(index);
    }
  }
  if (candidates.isEmpty) return const <int>{};

  final markers = _markers(value, 'indented-code');
  final markedLines = List<String>.from(lines);
  for (final index in candidates) {
    final rawLine = markedLines[index];
    final hasCarriageReturn = rawLine.endsWith('\r');
    final line = hasCarriageReturn
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    markedLines[index] =
        '$line${markers.start}${index.toRadixString(36)}${markers.end}'
        '${hasCarriageReturn ? '\r' : ''}';
  }

  final recorder = _RecordingIndentedCodeSyntax(
    markerStart: markers.start,
    markerEnd: markers.end,
  );
  try {
    md.Document(
      extensionSet: conduitGitHubWebExtensionSet,
      blockSyntaxes: <md.BlockSyntax>[recorder],
      inlineSyntaxes: <md.InlineSyntax>[LongAlphanumericRunSyntax()],
      encodeHtml: false,
    ).parse(markedLines.join('\n'));
  } catch (_) {
    // Fail closed: treating code as prose only over-escapes.
    return const <int>{};
  }
  return recorder.matchedLines;
}

/// Whether the backtick run at [start] opens a fenced code block: the fence
/// walk already treats such a line as code, and it is never a code span, so
/// the (whole-document) parser confirmation can skip it.
bool _opensFence(String value, int start) {
  final lineStart = value.lastIndexOf('\n', start == 0 ? 0 : start - 1) + 1;
  final lineEnd = value.indexOf('\n', start);
  final line = value.substring(
    lineStart,
    lineEnd == -1 ? value.length : lineEnd,
  );
  final indent = start - lineStart;
  return indent <= 3 &&
      line.substring(0, indent).trim().isEmpty &&
      _openingBacktickFence.hasMatch(
        line.endsWith('\r') ? line.substring(0, line.length - 1) : line,
      );
}

final _blockRefLine = RegExp(
  r'^(?:[ \t]*>| {0,3}(?:[*+-]|\d{1,9}[.)])[ \t]+)*[ \t]*\[',
);

/// Whether any non-fenced line can open a multi-line code span. When every
/// backtick run outside fenced blocks pairs cleanly on its own line (and no
/// `<`, inline link/image destination, or link reference definition in the
/// paragraph can hide a backtick), no multi-line code span can exist.
bool _mayHaveMultilineCodeSpan(List<String> lines, List<bool> fenced) {
  var paragraphHasLink = false;
  for (var index = 0; index < lines.length; index++) {
    if (fenced[index]) {
      paragraphHasLink = false;
      continue;
    }
    final line = lines[index];
    if (line.trim().isEmpty) {
      paragraphHasLink = false;
      continue;
    }
    if (line.contains('](') ||
        (line.contains(']:') && _blockRefLine.hasMatch(line))) {
      paragraphHasLink = true;
    }
    if (!line.contains('`')) continue;
    if (paragraphHasLink || line.contains('<')) return true;
    var openRun = 0;
    var pos = 0;
    while (pos < line.length) {
      if (line.codeUnitAt(pos) != 0x60) {
        pos++;
        continue;
      }
      var end = pos + 1;
      while (end < line.length && line.codeUnitAt(end) == 0x60) {
        end++;
      }
      final run = end - pos;
      if (openRun == 0) {
        if (_escapedAt(line, pos)) {
          if (run > 1) return true;
        } else {
          openRun = run;
        }
      } else if (run == openRun) {
        openRun = 0;
      }
      pos = end;
    }
    if (openRun != 0) return true;
  }
  return false;
}

/// Code spans that cross a line break, where the parser confirms the exact
/// occurrence stays inside one inline-capable block.
List<SourceRange> _parserConfirmedMultilineCodeSpans(
  String value,
  List<String> lines,
  List<bool> fenced,
) {
  if (!_mayHaveMultilineCodeSpan(lines, fenced)) {
    return const <SourceRange>[];
  }
  // Collect character intervals of fenced blocks so backticks inside them
  // never become code-span candidates.
  final fencedRanges = <SourceRange>[];
  var lineStart = 0;
  for (var index = 0; index < lines.length; index++) {
    final lineEnd = lineStart + lines[index].length;
    if (fenced[index]) {
      if (fencedRanges.isNotEmpty && fencedRanges.last.end + 1 == lineStart) {
        fencedRanges[fencedRanges.length - 1] = SourceRange(
          fencedRanges.last.start,
          lineEnd,
        );
      } else {
        fencedRanges.add(SourceRange(lineStart, lineEnd));
      }
    }
    lineStart = lineEnd + 1;
  }
  var fencedIdx = 0;
  bool inFenced(int offset) {
    while (fencedIdx < fencedRanges.length &&
        fencedRanges[fencedIdx].end <= offset) {
      fencedIdx++;
    }
    return fencedIdx < fencedRanges.length &&
        offset >= fencedRanges[fencedIdx].start &&
        offset < fencedRanges[fencedIdx].end;
  }

  // Every backtick run is tried as an opener, including one an earlier
  // candidate closes on: if the parser rejects that candidate (it crosses a
  // paragraph break, say), the run can still open a span of its own.
  final candidates = <Match>[];
  for (final run in _backtickRun.allMatches(value)) {
    if (inFenced(run.start)) continue;
    final match = _multilineCodeSpanCandidate.matchAsPrefix(value, run.start);
    if (match == null ||
        !match.group(0)!.contains('\n') ||
        _opensFence(value, match.start)) {
      continue;
    }
    candidates.add(match);
    if (candidates.length > _maxMultilineCodeSpanCandidates) {
      return const <SourceRange>[];
    }
  }
  if (candidates.isEmpty) return const <SourceRange>[];

  final markers = _markers(value, 'code-span');
  final marked = StringBuffer();
  var sourceOffset = 0;
  for (var index = 0; index < candidates.length; index++) {
    final candidate = candidates[index];
    final insertionOffset = candidate.start + candidate.group(1)!.length;
    marked
      ..write(value.substring(sourceOffset, insertionOffset))
      ..write(markers.start)
      ..write(index.toRadixString(36))
      ..write(markers.end);
    sourceOffset = insertionOffset;
  }
  marked.write(value.substring(sourceOffset));

  final recorder = _RecordingCodeSyntax(
    markerStart: markers.start,
    markerEnd: markers.end,
  );
  try {
    md.Document(
      extensionSet: conduitGitHubWebExtensionSet,
      inlineSyntaxes: <md.InlineSyntax>[LongAlphanumericRunSyntax(), recorder],
      encodeHtml: false,
    ).parse(marked.toString());
  } catch (_) {
    return const <SourceRange>[];
  }

  final confirmed = recorder.matchedCandidates.toList(growable: false)..sort();
  return <SourceRange>[
    for (final index in confirmed)
      if (index >= 0 && index < candidates.length)
        SourceRange(candidates[index].start, candidates[index].end),
  ];
}
