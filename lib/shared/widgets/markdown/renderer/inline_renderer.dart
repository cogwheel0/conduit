import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/utils/source_reference_helper.dart';
import 'package:conduit_markdown/conduit_markdown.dart';

import '../compiled_markdown_document.dart';
import '../citation_badge.dart';
import 'latex_preprocessor.dart';
import 'markdown_style.dart';
import 'pdf_inline_view.dart';

/// Callback invoked when a user taps a markdown link.
typedef LinkTapCallback = void Function(String url, String title);

/// Converts markdown AST inline nodes into a Flutter
/// [InlineSpan] tree suitable for use with [Text.rich].
///
/// Handles bold, italic, strikethrough, inline code,
/// links, images (as alt-text fallback), line breaks,
/// and LaTeX placeholder restoration.
class InlineRenderer {
  /// Creates an inline renderer.
  ///
  /// [style] provides all text styles and colors.
  /// [latexPreprocessor] handles LaTeX placeholder
  /// restoration. [onLinkTap] is called when the user
  /// taps a hyperlink.
  InlineRenderer(
    this.style,
    this.latexPreprocessor, [
    this.onLinkTap,
    this.sources,
    this.onSourceTap,
    this.latexStartupFuture,
    this.renderPdfPreviews = true,
  ]);

  /// The style configuration for rendering.
  final ConduitMarkdownStyle style;

  /// A link's colour; a table's header row has one of its own.
  late Color linkColor = style.linkColor;

  /// Preprocessor for restoring LaTeX placeholders.
  final LatexPreprocessor latexPreprocessor;

  /// Optional callback for link taps.
  final LinkTapCallback? onLinkTap;

  /// Optional source references for citation badges.
  final List<ChatSourceReference>? sources;

  late final List<int> _sourceNumbers = SourceReferenceHelper.citationNumbers(
    sources ?? const <ChatSourceReference>[],
  );

  /// Callback when a citation badge is tapped.
  final void Function(int sourceIndex)? onSourceTap;

  /// Shared LaTeX startup future for the current visible document.
  final Future<void>? latexStartupFuture;

  /// Whether PDF links should hydrate preview cards instead of plain links.
  final bool renderPdfPreviews;

  /// Gesture recognizers created during rendering.
  ///
  /// Callers should dispose these when the widget is
  /// removed from the tree.
  final List<GestureRecognizer> _recognizers = [];

  /// All gesture recognizers created by this renderer.
  List<GestureRecognizer> get recognizers => List.unmodifiable(_recognizers);

  /// Disposes all gesture recognizers created during
  /// rendering and clears the internal list.
  void disposeRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  /// Renders a list of inline [nodes] into an
  /// [InlineSpan].
  ///
  /// If [parentStyle] is provided it is used as the base
  /// style; otherwise [style.body] is used.
  InlineSpan render(
    List<CompiledMarkdownNode> nodes, {
    TextStyle? parentStyle,
  }) {
    final base = parentStyle ?? style.body;
    final spans = <InlineSpan>[];
    for (final node in nodes) {
      spans.addAll(_renderNode(node, base));
    }
    if (spans.length == 1) return spans.first;
    return TextSpan(children: spans);
  }

  List<InlineSpan> _renderNode(
    CompiledMarkdownNode node,
    TextStyle currentStyle,
  ) {
    if (node is CompiledMarkdownText) {
      return _renderText(node, currentStyle);
    }
    if (node is CompiledMarkdownElement) {
      return _renderElement(node, currentStyle);
    }
    return _plainText(node.textContent, currentStyle);
  }

  List<InlineSpan> _renderText(
    CompiledMarkdownText node,
    TextStyle currentStyle,
  ) {
    if (node.hasInlineSegments) {
      return _renderInlineSegments(node.inlineSegments, currentStyle);
    }
    if (!node.containsLatexPlaceholders) {
      return _renderTextWithCitations(
        node.text,
        currentStyle,
        containsCitations: node.containsCitations,
      );
    }

    final segments = latexPreprocessor.splitOnPlaceholders(node.text);
    final spans = <InlineSpan>[];

    for (final segment in segments) {
      if (!segment.isLatex) {
        if (segment.content.isNotEmpty) {
          spans.addAll(
            _renderTextWithCitations(
              segment.content,
              currentStyle,
              containsCitations: node.containsCitations,
            ),
          );
        }
        continue;
      }
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: LatexRenderer.buildLatexWidget(
            segment.content,
            textStyle: currentStyle,
            isBlock: segment.isBlock,
            startupFuture: latexStartupFuture,
          ),
        ),
      );
    }
    return spans;
  }

  List<InlineSpan> _renderInlineSegments(
    List<CompiledMarkdownInlineSegment> segments,
    TextStyle currentStyle,
  ) {
    final spans = <InlineSpan>[];
    for (final segment in segments) {
      if (segment is CompiledMarkdownTextSegment) {
        if (segment.text.isNotEmpty) {
          spans.addAll(_plainText(segment.text, currentStyle));
        }
        continue;
      }
      if (segment is CompiledMarkdownCitationSegment) {
        final indices = CitationParser.sourceIndices(
          segment.sourceIds,
          _sourceNumbers,
        );
        if (indices == null) {
          spans.addAll(_plainText(segment.rawText, currentStyle));
          continue;
        }
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: _buildCitationBadge(indices),
          ),
        );
        continue;
      }
      if (segment is CompiledMarkdownLatexSegment) {
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: LatexRenderer.buildLatexWidget(
              segment.tex,
              textStyle: currentStyle,
              isBlock: segment.isBlock,
              startupFuture: latexStartupFuture,
            ),
          ),
        );
      }
    }
    return spans;
  }

  List<InlineSpan> _renderTextWithCitations(
    String text,
    TextStyle currentStyle, {
    required bool containsCitations,
  }) {
    if (sources == null || sources!.isEmpty || !containsCitations) {
      return _plainText(text, currentStyle);
    }
    return _renderCitations(text, currentStyle) ??
        _plainText(text, currentStyle);
  }

  List<InlineSpan>? _renderCitations(String text, TextStyle currentStyle) {
    final segments = CitationParser.parse(text);
    if (segments == null || segments.isEmpty) {
      return null;
    }

    final spans = <InlineSpan>[];
    for (final segment in segments) {
      if (segment.isText && segment.text != null) {
        spans.addAll(_plainText(segment.text!, currentStyle));
      } else if (segment.isCitation && segment.citation != null) {
        final citation = segment.citation!;
        final indices = CitationParser.sourceIndices(
          citation.sourceIds,
          _sourceNumbers,
        );
        if (indices == null) {
          spans.addAll(_plainText(citation.raw, currentStyle));
          continue;
        }
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: _buildCitationBadge(indices),
          ),
        );
      }
    }

    return spans;
  }

  Widget _buildCitationBadge(List<int> indices) {
    final sourceList = sources!;
    if (indices.length == 1) {
      final index = indices.first;
      return CitationBadge(
        sourceIndex: index,
        sources: sourceList,
        onTap: onSourceTap != null ? () => onSourceTap!(index) : null,
      );
    }

    return CitationBadgeGroup(
      sourceIndices: indices,
      sources: sourceList,
      onSourceTap: onSourceTap,
    );
  }

  List<InlineSpan> _renderElement(
    CompiledMarkdownElement element,
    TextStyle currentStyle,
  ) {
    return switch (element.tag) {
      'strong' => _renderStyled(
        element,
        currentStyle.copyWith(fontWeight: style.weight(FontWeight.bold)),
      ),
      'em' => _renderStyled(
        element,
        currentStyle.copyWith(fontStyle: FontStyle.italic),
      ),
      'del' => _renderStyled(
        element,
        currentStyle.copyWith(decoration: TextDecoration.lineThrough),
      ),
      'code' => [_buildInlineCode(element.textContent)],
      'sup' when element.attributes['class'] == 'footnote-ref' =>
        _renderFootnoteNumber(element, currentStyle),
      // The way back to a footnote's number: a page here has no places to go to.
      'a' when element.attributes['class'] == 'footnote-backref' => _leaveOut(
        element,
      ),
      'a' => _renderLink(element, currentStyle),
      'img' => _renderImage(element, currentStyle),
      'mention' => _renderMention(element, currentStyle),
      'br' => [const TextSpan(text: '\n')],
      _ => _renderChildren(element, currentStyle),
    };
  }

  /// A footnote's number raised, in the running text: digits of their own, so
  /// it is selected and copied with it. Not a link, as it leads nowhere here.
  List<InlineSpan> _renderFootnoteNumber(
    CompiledMarkdownElement element,
    TextStyle currentStyle,
  ) => _plainText(
    element.textContent.replaceAllMapped(
      RegExp('[0-9]'),
      (digit) => '⁰¹²³⁴⁵⁶⁷⁸⁹'[int.parse(digit[0]!)],
    ),
    currentStyle.copyWith(color: linkColor),
  );

  List<InlineSpan> _leaveOut(CompiledMarkdownElement element) => const [];

  List<InlineSpan> _renderMention(
    CompiledMarkdownElement element,
    TextStyle currentStyle,
  ) {
    return _plainText(
      element.textContent,
      currentStyle.copyWith(
        color: linkColor,
        fontWeight: style.weight(FontWeight.w600),
      ),
    );
  }

  List<InlineSpan> _renderStyled(
    CompiledMarkdownElement element,
    TextStyle styledText,
  ) {
    final children = element.children;
    if (children.isEmpty) {
      return _plainText(element.textContent, styledText);
    }
    final spans = <InlineSpan>[];
    for (final child in children) {
      spans.addAll(_renderNode(child, styledText));
    }
    return spans;
  }

  WidgetSpan _buildInlineCode(String code) {
    // Sit the code on the sentence's baseline, like a run of text, rather
    // than centring the chip in the line box.
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: InlineCodeChip(code: code, style: style),
    );
  }

  List<InlineSpan> _renderLink(
    CompiledMarkdownElement element,
    TextStyle currentStyle,
  ) {
    final href = element.attributes['href'] ?? '';
    final title = element.attributes['title'] ?? '';

    if (renderPdfPreviews && PdfInlineView.isPdfLink(href)) {
      return [
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: PdfInlineView(
            url: href,
            label: latexPreprocessor.inWords(element.textContent),
          ),
        ),
      ];
    }

    final linkStyle = currentStyle.copyWith(
      color: linkColor,
      decoration: TextDecoration.underline,
      decorationColor: linkColor,
    );

    TapGestureRecognizer? recognizer;
    if (onLinkTap != null) {
      recognizer = TapGestureRecognizer()
        ..onTap = () => onLinkTap!(href, title);
      _recognizers.add(recognizer);
    }

    final children = element.children;
    if (children.isEmpty) {
      return _withRecognizer(
        _plainText(element.textContent, linkStyle),
        recognizer,
      );
    }

    final spans = <InlineSpan>[];
    for (final child in children) {
      spans.addAll(_withRecognizer(_renderNode(child, linkStyle), recognizer));
    }
    return spans;
  }

  List<InlineSpan> _withRecognizer(
    List<InlineSpan> spans,
    GestureRecognizer? recognizer,
  ) {
    if (recognizer == null) return spans;

    return spans
        .map((span) => _attachRecognizer(span, recognizer))
        .toList(growable: false);
  }

  InlineSpan _attachRecognizer(InlineSpan span, GestureRecognizer recognizer) {
    if (span is TextSpan) {
      final copy = TextSpan(
        text: span.text,
        children: span.children
            ?.map((child) => _attachRecognizer(child, recognizer))
            .toList(growable: false),
        style: span.style,
        recognizer: span.recognizer ?? recognizer,
        mouseCursor: span.mouseCursor,
        onEnter: span.onEnter,
        onExit: span.onExit,
        semanticsLabel: span.semanticsLabel,
        locale: span.locale,
        spellOut: span.spellOut,
      );
      return copy;
    }
    return span;
  }

  List<InlineSpan> _renderImage(
    CompiledMarkdownElement element,
    TextStyle currentStyle,
  ) {
    final alt = element.attributes['alt'] ?? '';
    if (alt.isEmpty) return [];
    return _plainText(alt, currentStyle);
  }

  List<InlineSpan> _renderChildren(
    CompiledMarkdownElement element,
    TextStyle currentStyle,
  ) {
    final children = element.children;
    if (children.isEmpty) {
      final text = element.textContent;
      if (text.isNotEmpty) {
        return _renderText(
          CompiledMarkdownText(
            text,
            containsLatexPlaceholders: latexPreprocessor.containsPlaceholder(
              text,
            ),
            containsCitations: CitationParser.hasCitations(text),
          ),
          currentStyle,
        );
      }
      return [];
    }
    final spans = <InlineSpan>[];
    for (final child in children) {
      spans.addAll(_renderNode(child, currentStyle));
    }
    return spans;
  }

  List<InlineSpan> _plainText(String text, TextStyle currentStyle) {
    if (text.isEmpty) {
      return const <InlineSpan>[];
    }

    // The joiners keep a range like "4–6" on one line.
    return [TextSpan(text: joinNumberRanges(text), style: currentStyle)];
  }
}

/// Inline code chip with tap-to-copy behavior.
///
/// Monospace text in the label colour on a quiet rounded chip. The chip's
/// padding is part of its place in the line and the fill never reaches past
/// it, so a chip that starts or ends a line keeps the text margins like a
/// code block does, and the gap between the fill and the next word is a
/// single space.
@visibleForTesting
class InlineCodeChip extends StatelessWidget {
  const InlineCodeChip({super.key, required this.code, required this.style});

  /// Fill on each side of the code, inside the chip's place in the line.
  static const double horizontalPadding = 4;

  final String code;
  final ConduitMarkdownStyle style;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => _copyToClipboard(context),
      child: CustomPaint(
        painter: _InlineCodeChipPainter(
          color: style.codeSpanBackgroundColor,
          radius: style.codeSpanRadius,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: horizontalPadding),
          child: Text(
            code,
            style: style.codeSpan.copyWith(color: style.codeSpanTextColor),
            textDirection: TextDirection.ltr,
          ),
        ),
      ),
    );
  }

  void _copyToClipboard(BuildContext context) {
    Clipboard.setData(ClipboardData(text: code));
    if (!context.mounted) return;
    AdaptiveSnackBar.show(
      context,
      message: AppLocalizations.of(context)!.copiedToClipboard,
      type: AdaptiveSnackBarType.success,
      duration: const Duration(seconds: 2),
    );
  }
}

/// Paints the inline-code chip's rounded fill across its layout box, and 1pt
/// above and below the text.
class _InlineCodeChipPainter extends CustomPainter {
  const _InlineCodeChipPainter({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTRB(0, -1, size.width, size.height + 1);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(radius)),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_InlineCodeChipPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.radius != radius;
}
