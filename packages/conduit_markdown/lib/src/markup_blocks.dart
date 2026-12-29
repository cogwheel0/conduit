import 'next_in_text.dart';
import 'semantic_details.dart' show semanticDetailsAt;

/// A kind of block in a text: an [opening], then, unless it takes none, its
/// attributes up to the first `>`, then [heading] when it needs one, then
/// anything up to the first [closing]. Without a [closing] the tag alone is
/// the block.
///
/// As one pattern, `<details[^>]*>[\s\S]*?</details>`, this runs to the end of
/// the text at every opening that nothing closes.
final class MarkupBlock {
  const MarkupBlock(
    this.opening, {
    this.hasAttributes = true,
    this.holding,
    this.heading,
    this.closing,
    this.isOne,
  });

  final Pattern opening;
  final bool hasAttributes;

  /// What must come after the opening, before any `>`; it holds none itself.
  final Pattern? holding;
  final Pattern? heading;
  final Pattern? closing;

  /// The last word on whether a tag opens a block, asked where all else fits. It
  /// is given the tag up to its first `>`, or to another opening before that: so
  /// it never gets a part of the text twice, however many tags have no end.
  final bool Function(String tag)? isOne;
}

/// Where the blocks of [kinds] are in [text], in order and never overlapping,
/// as the alternatives of one pattern match: the earliest opening that makes a
/// block, and of two at one place the first in [kinds].
Iterable<({int start, int end})> blocksIn(
  String text,
  List<MarkupBlock> kinds,
) sync* {
  final tagEnd = NextInText(text, '>');
  final searches = [for (final kind in kinds) _BlockSearch(text, kind, tagEnd)];
  var from = 0;
  while (true) {
    var start = text.length;
    for (final search in searches) {
      final next = search.opening.from(from);
      if (next < start) start = next;
    }
    if (start == text.length) return;
    int? end;
    for (final search in searches) {
      if (search.opening.from(from) != start) continue;
      end = search.endOf(start);
      if (end != null) break;
    }
    if (end != null) yield (start: start, end: end);
    from = end ?? start + 1;
  }
}

/// [text] with [replacement] for each of the blocks of [kinds].
String withoutBlocks(
  String text,
  List<MarkupBlock> kinds, {
  String replacement = '',
}) {
  StringBuffer? kept;
  var copied = 0;
  for (final block in blocksIn(text, kinds)) {
    (kept ??= StringBuffer())
      ..write(text.substring(copied, block.start))
      ..write(replacement);
    copied = block.end;
  }
  if (kept == null) return text;
  return (kept..write(text.substring(copied))).toString();
}

final class _BlockSearch {
  _BlockSearch(this.text, this.kind, this.tagEnd)
    : opening = NextInText(text, kind.opening),
      another = NextInText(text, kind.opening),
      holding = kind.holding == null ? null : NextInText(text, kind.holding!),
      closing = kind.closing == null ? null : NextInText(text, kind.closing!);

  final String text;
  final MarkupBlock kind;
  final NextInText tagEnd;
  final NextInText opening;
  final NextInText another;
  final NextInText? holding;
  final NextInText? closing;

  /// Where the block that opens at [start] ends, if it is one.
  int? endOf(int start) {
    var at = kind.opening.matchAsPrefix(text, start)!.end;
    final inside = at;
    if (holding?.from(at) case final held?
        when held == text.length || held > tagEnd.from(at)) {
      return null;
    }
    if (kind.hasAttributes) {
      final end = tagEnd.from(at);
      if (end == text.length) return null;
      at = end + 1;
    }
    if (kind.heading case final heading?) {
      final match = heading.matchAsPrefix(text, at);
      if (match == null) return null;
      at = match.end;
    }
    final closing = this.closing;
    final close = closing?.from(at);
    if (close == text.length) return null;
    if (kind.isOne case final isOne?) {
      final next = another.from(inside);
      final end = tagEnd.from(inside);
      if (!isOne(text.substring(start, next <= end ? next : end + 1))) {
        return null;
      }
    }
    return close == null ? at : kind.closing!.matchAsPrefix(text, close)!.end;
  }
}

/// Every `<details>` section, up to the first closing tag.
final List<MarkupBlock> detailsBlocks = [
  MarkupBlock(
    RegExp('<details', caseSensitive: false),
    closing: RegExp('</details>', caseSensitive: false),
  ),
];

/// Open WebUI's sections of tools, those of a provider's own among them.
final List<MarkupBlock> toolCallBlocks = [
  MarkupBlock(
    RegExp('<details', caseSensitive: false),
    // Its own type, or words in the value of another attribute.
    holding: RegExp('tool_calls|openai_builtin_tool', caseSensitive: false),
    closing: RegExp('</details>', caseSensitive: false),
    isOne: (tag) => switch (semanticDetailsAt(tag, 0)?.type) {
      'tool_calls' || 'openai_builtin_tool' => true,
      _ => false,
    },
  ),
];

/// The sections around a streaming answer's own words.
///
/// Consumes only the wrapper's own trailing newline: the broader `\s*` used
/// by comparable-body stripping (see semantic_details.dart) would eat
/// whitespace belonging to the answer, such as the indentation of a leading
/// indented code block. That is why this deliberately does NOT share
/// stripRenderedSemanticDetails.
final List<MarkupBlock> wrapperDetailsBlocks = [
  MarkupBlock(
    RegExp(r'<details\b'),
    hasAttributes: false,
    holding: RegExp(
      r'''\btype\s*=\s*["'](?:reasoning|tool_calls|code_interpreter|openai_builtin_tool)["']''',
    ),
    closing: RegExp(r'</details>\n?'),
  ),
];

/// Every `<details` with all that follows, up to the first closing tag.
const List<MarkupBlock> anyDetailsBlocks = [
  MarkupBlock('<details', hasAttributes: false, closing: '</details>'),
];

final _detailsTag = MarkupBlock(
  RegExp(r'<details(?=[\s>])', caseSensitive: false),
);

/// The opening tags `<details>` and `<details …>` of [text], each up to its
/// first `>`.
Iterable<({int start, int end})> openingDetailsTags(String text) =>
    text.contains('<') ? blocksIn(text, [_detailsTag]) : const [];
