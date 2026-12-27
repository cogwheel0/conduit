import 'package:conduit_services/conduit_services.dart' show layOutMermaid;
import 'package:flutter/painting.dart';
import 'package:mermaid_core/mermaid_core.dart' as mermaid;
import 'package:mermaid_flutter/mermaid_flutter.dart' show fontWeightFromCss;

/// [code] drawn as an SVG for `flutter_svg`, and how large. Throws what the
/// engine throws.
({String svg, Size size}) mermaidPicture(String code, {required bool dark}) {
  final scene = layOutMermaid(code, measurer: const _AsPainted(), dark: dark);
  return (
    svg: mermaid.renderSceneToSvg(
      mermaid.RenderScene(
        size: scene.size,
        background: scene.background,
        nodes: scene.nodes.map(_broken).toList(),
      ),
    ),
    size: Size(scene.size.width, scene.size.height),
  );
}

/// Measures a text in the font it is painted in. `flutter_svg` takes a list of
/// families for the name of one, which no font has, so it paints in the
/// system's. The engine's own measurer reads the list, and finds its narrower
/// Trebuchet MS on an iPhone.
final class _AsPainted implements mermaid.TextMeasurer {
  const _AsPainted();

  @override
  mermaid.Size measure(
    String text,
    mermaid.TextStyleSpec style, {
    double? maxWidth,
  }) {
    final painter = _laidOut(text, style, maxWidth);
    final size = mermaid.Size(
      painter.width.ceilToDouble(),
      painter.height.ceilToDouble(),
    );
    painter.dispose();
    return size;
  }
}

TextPainter _laidOut(
  String text,
  mermaid.TextStyleSpec style,
  double? maxWidth,
) => TextPainter(
  text: TextSpan(
    text: text,
    style: TextStyle(
      fontFamily: style.fontFamily,
      fontSize: style.fontSize,
      fontWeight: fontWeightFromCss(style.fontWeight),
      fontStyle: style.italic ? FontStyle.italic : FontStyle.normal,
      height: 1.2,
    ),
  ),
  textDirection: TextDirection.ltr,
  textScaler: TextScaler.noScaling,
)..layout(maxWidth: maxWidth ?? double.infinity);

/// [node] with a line break wherever its text was wrapped to be measured: the
/// SVG would have it on one line, out of its shape.
mermaid.SceneNode _broken(mermaid.SceneNode node) => switch (node) {
  mermaid.SceneGroup() => mermaid.SceneGroup(
    id: node.id,
    semanticLabel: node.semanticLabel,
    link: node.link,
    tooltip: node.tooltip,
    children: node.children.map(_broken).toList(),
  ),
  mermaid.SceneText() => mermaid.SceneText(
    text: _lines(node),
    bounds: node.bounds,
    style: node.style,
    color: node.color,
    align: node.align,
    rotation: node.rotation,
    underline: node.underline,
  ),
  mermaid.SceneShape() => node,
};

String _lines(mermaid.SceneText node) {
  final text = node.text;
  final painter = _laidOut(text, node.style, node.bounds.width);
  final lines = painter.computeLineMetrics().length;
  final written = '\n'.allMatches(text).length + 1;
  // Not one whose shape has no room for more lines.
  if (lines == written || painter.height > node.bounds.height + 1) {
    painter.dispose();
    return text;
  }
  final broken = <String>[];
  for (var at = 0; at < text.length;) {
    final line = painter.getLineBoundary(TextPosition(offset: at));
    final end = line.end > at ? line.end : at + 1;
    broken.add(text.substring(at, end).trim());
    at = end < text.length && text[end] == '\n' ? end + 1 : end;
  }
  painter.dispose();
  return broken.join('\n');
}
