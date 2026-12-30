import 'package:html_unescape/html_unescape.dart';
import 'package:markdown/markdown.dart' as md;

import 'markup_blocks.dart';

final _detailsHtmlUnescape = HtmlUnescape();

/// Parses Open WebUI-style `<details>` blocks as first-class markdown nodes.
///
/// This mirrors the upstream frontend's custom marked extension closely:
/// complete `<details>` blocks are lifted into a dedicated block node so the
/// renderer can treat tool calls and reasoning sections semantically instead of
/// as opaque HTML.
class DetailsBlockSyntax extends md.BlockSyntax {
  const DetailsBlockSyntax();

  static final RegExp _blockStartPattern = RegExp(
    r'^[^\S\t]{0,3}<details(?:\s+[^>]*)?>',
    caseSensitive: false,
  );
  static final RegExp _closingTagPattern = RegExp(
    r'</details>',
    caseSensitive: false,
  );
  static final RegExp _attributePattern = RegExp(r'(\w+)="(.*?)"');
  static final RegExp _summaryPattern = RegExp(
    r'^\s*<summary>(.*?)</summary>\s*',
    caseSensitive: false,
    dotAll: true,
  );

  @override
  RegExp get pattern => _blockStartPattern;

  /// How many `<details>` opened in [lines] are still open after the last
  /// one, counted per line as [parse] counts them. [parse] takes a block
  /// whose count never returns to zero up to its *last* `</details>`, so a
  /// positive result means an outer block is still unterminated even when
  /// [parse] returned a section for it.
  static int unclosedDepth(Iterable<String> lines) {
    var depth = 0;
    for (final line in lines) {
      depth +=
          openingDetailsTags(line).length -
          _closingTagPattern.allMatches(line).length;
    }
    return depth;
  }

  @override
  bool canParse(md.BlockParser parser) =>
      pattern.hasMatch(parser.current.content);

  @override
  md.Node parse(md.BlockParser parser) {
    final lines = <String>[];
    var depth = 0;
    var sawOpeningTag = false;

    while (!parser.isDone) {
      final line = parser.current.content;
      final openingCount = openingDetailsTags(line).length;
      final closingCount = _closingTagPattern.allMatches(line).length;

      if (!sawOpeningTag && openingCount == 0) {
        break;
      }

      sawOpeningTag = sawOpeningTag || openingCount > 0;
      lines.add(line);
      depth += openingCount - closingCount;
      parser.advance();

      if (sawOpeningTag && depth <= 0) {
        break;
      }
    }

    final rawBlock = lines.join('\n');
    final openingMatch = openingDetailsTags(rawBlock).firstOrNull;
    final closingIndex = rawBlock.toLowerCase().lastIndexOf('</details>');

    // The only end can stand in a value of the opening tag.
    if (openingMatch == null || closingIndex < openingMatch.end) {
      return md.Element('p', [md.Text(rawBlock)]);
    }

    final openingTag = rawBlock.substring(openingMatch.start, openingMatch.end);
    final attributes = <String, String>{};
    for (final match in _attributePattern.allMatches(openingTag)) {
      attributes[match.group(1)!] = match.group(2) ?? '';
    }

    var innerContent = rawBlock.substring(openingMatch.end, closingIndex);
    String? summaryText;
    final summaryMatch = _summaryPattern.firstMatch(innerContent);
    if (summaryMatch != null) {
      summaryText = _decode(summaryMatch.group(1) ?? '').trim();
      innerContent = innerContent.substring(summaryMatch.end);
    }

    var decodedContent = _decode(innerContent).trim();
    final detailType = _detailType(attributes);
    if (detailType == 'tool_calls' &&
        (attributes['result'] == null ||
            attributes['result']!.trim().isEmpty) &&
        decodedContent.isNotEmpty) {
      // OpenWebUI serializes tool results in the <details> body. Normalize that
      // into the result attribute so the tool call renderer can treat it the
      // same way as older attribute-based payloads.
      attributes['result'] = decodedContent;
      decodedContent = '';
    }
    if (detailType == 'reasoning') {
      decodedContent = _normalizeReasoningLineBreaks(decodedContent);
    } else if (detailType == 'code_interpreter') {
      decodedContent = _normalizeCodeInterpreterLineBreaks(decodedContent);
    }
    attributes['body_markdown'] = decodedContent;

    final detailsElement = md.Element('details', [
      if (summaryText != null && summaryText.isNotEmpty)
        md.Element('summary', [md.Text(summaryText)]),
    ]);
    detailsElement.attributes.addAll(attributes);

    final trailingContent = _decode(
      rawBlock.substring(closingIndex + '</details>'.length),
    ).trimLeft();
    if (trailingContent.trim().isEmpty) {
      return detailsElement;
    }

    final trailingNodes = md.BlockParser(
      trailingContent.split('\n').map(md.Line.new).toList(growable: false),
      parser.document,
    ).parseLines();
    if (trailingNodes.isEmpty) {
      return detailsElement;
    }

    return md.Element('div', [detailsElement, ...trailingNodes]);
  }

  static String _decode(String input) => _detailsHtmlUnescape.convert(input);

  static String? _detailType(Map<String, String> attributes) =>
      attributes['type']?.trim();

  static String _normalizeReasoningLineBreaks(String input) {
    if (input.isEmpty) {
      return input;
    }

    final lines = input.split('\n');
    if (lines.any(_looksLikeStructuredMarkdown)) {
      return input;
    }

    return lines.where((line) => line.trim().isNotEmpty).join('\n\n');
  }

  static String _normalizeCodeInterpreterLineBreaks(String input) {
    if (input.isEmpty) {
      return input;
    }

    final lines = input.split('\n');
    if (lines.any(_looksLikeStructuredMarkdown)) {
      return input;
    }

    final paragraphs = <String>[];
    var currentParagraph = <String>[];

    void flushParagraph() {
      if (currentParagraph.isEmpty) {
        return;
      }
      paragraphs.add(currentParagraph.join('  \n'));
      currentParagraph = <String>[];
    }

    for (final line in lines) {
      if (line.trim().isEmpty) {
        flushParagraph();
        continue;
      }
      currentParagraph.add(line);
    }
    flushParagraph();

    return paragraphs.join('\n\n');
  }

  static bool _looksLikeStructuredMarkdown(String rawLine) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      return false;
    }

    return rawLine.startsWith('    ') ||
        rawLine.startsWith('\t') ||
        line.startsWith('```') ||
        line.startsWith('>') ||
        line.startsWith('- ') ||
        line.startsWith('* ') ||
        RegExp(r'^\d+\.\s').hasMatch(line) ||
        line.startsWith('#') ||
        line.startsWith('|') ||
        line.startsWith('<');
  }
}
