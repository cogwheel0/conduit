import 'package:conduit_markdown/conduit_markdown.dart'
    show MathTokenizer, tokenizeMathOutsideDetailsTags, unescapeStoredText;
import 'package:markdown/markdown.dart' as md;

/// Extracts math from a prepared answer before markdown parsing. Tool
/// attributes remain intact. Renderers can reconstruct the same segments
/// from the two maps after a background compile.
class LatexPreprocessor {
  /// Creates a preprocessor instance for a single parse
  /// operation.
  LatexPreprocessor()
    : _blockExpressions = <String, String>{},
      _inlineExpressions = <String, String>{},
      _tokenizer = MathTokenizer();

  LatexPreprocessor.fromExpressions(
    Map<String, String> blockExpressions,
    Map<String, String> inlineExpressions,
  ) : _blockExpressions = Map<String, String>.from(blockExpressions),
      _inlineExpressions = Map<String, String>.from(inlineExpressions),
      _tokenizer = MathTokenizer(
        firstIndex: blockExpressions.length + inlineExpressions.length,
      );

  /// Block-level LaTeX expressions (placeholder key to TeX).
  final Map<String, String> _blockExpressions;

  /// Inline LaTeX expressions (placeholder key to TeX).
  final Map<String, String> _inlineExpressions;

  /// Conduit's shared delimiter rule (`conduit_markdown`); it numbers the
  /// placeholders and keeps them unique across [extract] calls.
  final MathTokenizer _tokenizer;

  RegExp? _pattern;

  /// Whether any LaTeX was found during [extract].
  bool get hasLatex =>
      _blockExpressions.isNotEmpty || _inlineExpressions.isNotEmpty;

  Map<String, String> get blockExpressions =>
      Map<String, String>.unmodifiable(_blockExpressions);

  Map<String, String> get inlineExpressions =>
      Map<String, String>.unmodifiable(_inlineExpressions);

  /// Replaces LaTeX expressions with placeholder tokens.
  ///
  /// Must be called before passing content to the markdown
  /// parser. All block variants (`\[...\]` and `$$...$$`) are
  /// extracted first, surrounded by blank lines so the parser
  /// treats them as their own paragraphs. Then inline variants
  /// (`\(...\)` and `$...$`) are extracted. The delimiter rule
  /// itself is [MathTokenizer]'s.
  ///
  /// Use [splitOnPlaceholders] during rendering to recover
  /// the original LaTeX content. A stored answer's text is HTML-escaped, and
  /// nothing after this decodes the TeX, so that is done here, once.
  String extract(String content) {
    final known = _tokenizer.spans.length;
    final result = _tokenizer.restoreAddresses(
      tokenizeMathOutsideDetailsTags(_tokenizer, content),
    );
    if (_tokenizer.spans.length != known) _pattern = null;
    for (final entry in _tokenizer.spans.entries.skip(known)) {
      final expressions = entry.value.isDisplay
          ? _blockExpressions
          : _inlineExpressions;
      expressions[entry.key] = unescapeStoredText(
        _tokenizer.restore(entry.value.tex),
      );
    }
    return result;
  }

  /// [nodes], parsed from what [extract] gave, with what it took out of their
  /// code back in as it was written: a formula in code is code. A line break is a
  /// space in a code span, as markdown has it.
  ///
  /// The same goes for a section's title and body: the title is no markdown, and
  /// the body is drawn and copied on its own, without the maps of this text. And
  /// for all that is no text of its own, such as what a picture shows. The parser
  /// has unescaped all this without its formulas, so they are here; what a
  /// section has is unescaped later.
  ///
  /// The words of a link come from the parser in pieces, cut at each `_`, those
  /// of a placeholder too. They are joined again.
  List<md.Node> withCode(List<md.Node> nodes, {bool inBlock = false}) {
    if (!hasLatex) return nodes;
    for (var index = nodes.length - 1; index > 0; index--) {
      final (before, after) = (nodes[index - 1], nodes[index]);
      if (before is! md.Text || after is! md.Text) continue;
      nodes[index - 1] = md.Text(before.text + after.text);
      nodes.removeAt(index);
    }
    for (final node in nodes) {
      if (node is! md.Element) continue;
      final restore = node.tag == 'details' ? _tokenizer.restore : _unescaped;
      node.attributes.updateAll((_, value) => restore(value));
      if (node.tag == 'summary') {
        final title = _unescaped(node.textContent);
        node.children!
          ..clear()
          ..add(md.Text(title));
      } else if (node.tag != 'code') {
        withCode(node.children ?? const [], inBlock: node.tag == 'pre');
      } else if (containsPlaceholder(node.textContent)) {
        final code = _tokenizer.restore(node.textContent);
        node.children!
          ..clear()
          ..add(md.Text(inBlock ? code : code.replaceAll('\n', ' ')));
      }
    }
    return nodes;
  }

  /// [text], unescaped already, with its formulas as the model wrote them.
  String _unescaped(String text) => _tokenizer.replaceTokens(
    text,
    (_, span, {required place}) =>
        unescapeStoredText(_tokenizer.restore(span.source)) +
        (place?.replaced ?? ''),
  );

  /// Returns `true` if [text] contains any placeholder token.
  ///
  /// A quick check to decide whether [splitOnPlaceholders]
  /// needs to be called.
  bool containsPlaceholder(String text) => MathTokenizer.containsToken(text);

  /// [text] with the TeX of its formulas, for where none can be drawn.
  String inWords(String text) =>
      [for (final segment in splitOnPlaceholders(text)) segment.content].join();

  /// Splits [text] on LaTeX placeholders into segments.
  ///
  /// Each segment is either plain text or a LaTeX expression
  /// (with an [LatexSegment.isBlock] flag). Use this during
  /// inline rendering to insert `WidgetSpan`-wrapped LaTeX
  /// widgets.
  List<LatexSegment> splitOnPlaceholders(String text) {
    final segments = <LatexSegment>[];

    if (!hasLatex) return [LatexSegment.text(text)];
    final pattern = _pattern ??= RegExp(
      _blockExpressions.keys
          .followedBy(_inlineExpressions.keys)
          .map(RegExp.escape)
          .join('|'),
    );

    var lastEnd = 0;
    for (final match in pattern.allMatches(text)) {
      if (match.start > lastEnd) {
        segments.add(LatexSegment.text(text.substring(lastEnd, match.start)));
      }
      final key = match.group(0)!;
      final block = _blockExpressions[key];
      segments.add(
        LatexSegment.latex(
          block ?? _inlineExpressions[key]!,
          isBlock: block != null,
          placeholderLength: key.length,
        ),
      );
      lastEnd = match.end;
    }

    if (lastEnd < text.length) {
      segments.add(LatexSegment.text(text.substring(lastEnd)));
    }

    return segments;
  }
}

/// A segment of text that is either plain text or a LaTeX
/// expression.
///
/// Produced by [LatexPreprocessor.splitOnPlaceholders] to
/// allow the inline renderer to interleave text spans and
/// LaTeX widget spans.
class LatexSegment {
  /// The text or TeX content of this segment.
  final String content;

  /// Whether this segment is a LaTeX expression.
  final bool isLatex;

  /// Whether this LaTeX expression is block-level.
  ///
  /// Always `false` for plain text segments.
  final bool isBlock;

  /// The length of the placeholder token consumed from the source text for
  /// this segment.
  ///
  /// For plain-text segments this is the length of [content]. For LaTeX
  /// segments [content] holds the recovered TeX, which is unrelated to the
  /// placeholder token's length, so this records the token length instead.
  /// Streaming-fade offset accounting must advance by the placeholder token
  /// length to stay in the document-wide `textContent` coordinate space.
  final int placeholderLength;

  /// Creates a plain-text segment.
  const LatexSegment.text(this.content)
    : isLatex = false,
      isBlock = false,
      placeholderLength = content.length;

  /// Creates a LaTeX expression segment.
  const LatexSegment.latex(
    this.content, {
    required this.isBlock,
    required this.placeholderLength,
  }) : isLatex = true;
}
