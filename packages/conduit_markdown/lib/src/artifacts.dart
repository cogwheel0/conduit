/// An answer's artifacts: the pages Open WebUI's Artifacts panel shows for
/// it, made by the web client's own rule so an answer shows the same pages
/// in Conduit as on the web.
///
/// Ported from Open WebUI 0.13.4: `getContents` in
/// `src/lib/components/chat/Chat.svelte`, with `getCodeBlockContents` and
/// `removeAllDetails` in `src/lib/utils/index.ts`.
library;

import 'code_tags.dart' show codeAsWritten;
import 'markup_blocks.dart';
import 'plugin_drawings.dart';

/// What an artifact is.
enum ArtifactKind {
  /// A page made from the answer's HTML, CSS and JavaScript.
  html,

  /// An SVG picture, as the answer wrote it.
  svg,
}

/// One page of an answer.
final class Artifact {
  const Artifact(this.kind, this.content);

  final ArtifactKind kind;

  /// [ArtifactKind.html]: the whole document. [ArtifactKind.svg]: the SVG.
  final String content;

  @override
  bool operator ==(Object other) =>
      other is Artifact && other.kind == kind && other.content == content;

  @override
  int get hashCode => Object.hash(kind, content);

  @override
  String toString() => 'Artifact($kind, ${content.length} chars)';
}

final RegExp _fenced = RegExp(r'```[\s\S]*?```');
final RegExp _fenceLine = RegExp(r'```[\s\S]*?\n');
final RegExp _closingFence = RegExp(r'```$');
final _inlineHtml = _element('html');
final _inlineCss = _element('style');
final _inlineJs = _element('script');

List<MarkupBlock> _element(String tag) => [
  MarkupBlock(
    RegExp('<$tag>', caseSensitive: false),
    hasAttributes: false,
    closing: RegExp('</$tag>', caseSensitive: false),
  ),
];

/// The artifacts of an answer whose stored text is [content], in the order
/// the web's Artifacts panel lists them.
///
/// * A plugin's drawing is none of them: its source is left out before all else,
///   and with one that has no end, or none yet, all that follows.
/// * Reasoning and other `<details>` sections are left out first
///   (`removeAllDetails`), so code a model only thought about is never a
///   page.
/// * Fenced blocks, closed ones only: each `html` block starts a page, and
///   each `css` and `js`/`javascript` block after it joins the newest page
///   (or starts an empty one when no `html` came yet).
/// * With no fenced block at all, `<html>`, `<style>` and `<script>`
///   elements written in the text do the same.
/// * Only when that makes no page: each `svg` block, and each `xml` block
///   holding `<svg`, is a picture of its own.
///
/// A block still being written has no closing fence, so a streaming answer's
/// artifacts change only as a block completes.
List<Artifact> answerArtifacts(String content) {
  final text = _removeAllDetails(
    withoutPluginDrawings(content, cutOff: true),
  );
  if (text.trim().isEmpty) return const <Artifact>[];
  final (blocks, groups) = _codeBlockContents(text);
  if (groups.isNotEmpty) {
    return List<Artifact>.unmodifiable(
      groups.map((g) => Artifact(ArtifactKind.html, artifactPage(g))),
    );
  }
  return List<Artifact>.unmodifiable([
    for (final (lang, code) in blocks)
      if (lang == 'svg' || (lang == 'xml' && code.contains('<svg')))
        Artifact(ArtifactKind.svg, code),
  ]);
}

/// `removeAllDetails`: its second pass, outside code, matches what the
/// first pass already took out.
String _removeAllDetails(String content) =>
    withoutBlocks(content, detailsBlocks).trim();

/// One page's parts, in order.
final class _Group {
  _Group(this.html);

  String html;
  String css = '';
  String js = '';
}

/// `getCodeBlockContents`: the fenced blocks as `(lang, code)`, and the
/// pages, trimmed, without empty ones.
(List<(String, String)>, List<({String html, String css, String js})>)
_codeBlockContents(String text) {
  final blocks = <(String, String)>[];
  final groups = <_Group>[];
  _Group last() {
    if (groups.isEmpty) groups.add(_Group(''));
    return groups.last;
  }

  final fenced = _fenced.allMatches(text).map((m) => m[0]!).toList();
  if (fenced.isNotEmpty) {
    for (final block in fenced) {
      final lang = block
          .split('\n')
          .first
          .replaceFirst('```', '')
          .trim()
          .toLowerCase();
      final code = block
          .replaceFirst(_fenceLine, '')
          .replaceFirst(_closingFence, '');
      blocks.add((lang, codeAsWritten(code)));
    }
    for (final (lang, code) in blocks) {
      if (lang == 'html') {
        groups.add(_Group('$code\n'));
      } else if (lang == 'css') {
        last().css += '$code\n';
      } else if (lang == 'javascript' || lang == 'js') {
        last().js += '$code\n';
      }
    }
  } else {
    String inner(({int start, int end}) block, String tag) => text
        .substring(block.start, block.end)
        .replaceAll(RegExp('</?$tag>', caseSensitive: false), '');
    for (final block in blocksIn(text, _inlineHtml)) {
      groups.add(_Group('${inner(block, 'html')}\n'));
    }
    for (final block in blocksIn(text, _inlineCss)) {
      last().css += '${inner(block, 'style')}\n';
    }
    for (final block in blocksIn(text, _inlineJs)) {
      last().js += '${inner(block, 'script')}\n';
    }
  }
  return (
    blocks,
    [
      for (final g in groups)
        if (g.html.trim().isNotEmpty ||
            g.css.trim().isNotEmpty ||
            g.js.trim().isNotEmpty)
          (html: g.html.trim(), css: g.css.trim(), js: g.js.trim()),
    ],
  );
}

/// The document the web makes of one page's parts: the CSS in the head
/// over a white page, the HTML, then the JavaScript at the end of the body.
String artifactPage(({String html, String css, String js}) page) =>
    '''
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<style>
body {
background-color: white; /* Ensure the iframe has a white background */
}

${page.css}
</style>
</head>
<body>
${page.html}

<script>
${page.js}
</script>
</body>
</html>
''';
