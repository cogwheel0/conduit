import 'package:mermaid_core/mermaid_core.dart' as mermaid;

/// [code] laid out in Mermaid's own light or dark theme, for every page that
/// draws a diagram. Throws what the engine throws.
mermaid.RenderScene layOutMermaid(
  String code, {
  required mermaid.TextMeasurer measurer,
  required bool dark,
}) {
  final type = mermaid.detectDiagramType(code);
  final scene = mermaid.Mermaid(
    measurer: type == mermaid.DiagramType.kanban
        ? _CardMeasurer(measurer)
        : measurer,
    theme: dark
        ? mermaid.MermaidTheme.darkTheme
        : mermaid.MermaidTheme.defaultTheme,
  ).render(code);
  if (type != mermaid.DiagramType.er) return scene;
  return mermaid.RenderScene(
    size: scene.size,
    background: scene.background,
    nodes: [
      for (final node in scene.nodes)
        node is mermaid.SceneGroup ? _table(node) : node,
    ],
  );
}

/// The engine measures a Kanban card's words in the card's whole width, and
/// gives them that less its margins.
final class _CardMeasurer implements mermaid.TextMeasurer {
  const _CardMeasurer(this._measurer);

  static const double _card = 185, _margins = 20;

  final mermaid.TextMeasurer _measurer;

  @override
  mermaid.Size measure(
    String text,
    mermaid.TextStyleSpec style, {
    double? maxWidth,
  }) => _measurer.measure(
    text,
    style,
    maxWidth: maxWidth == _card ? _card - _margins : maxWidth,
  );
}

/// How far in from its column's line the engine writes a cell's text, which is
/// all the room it leaves for both sides, and the room it gives a name's row.
const double _cellRoom = 10;
const double _nameRoom = 6;

/// An entity as mermaid.js writes it. The engine sets its name too low, into
/// its first row, or at the top where it has none, and a cell's text against the
/// next column. Its release 0.5.0 has this right.
mermaid.SceneGroup _table(mermaid.SceneGroup group) {
  if (group.children
      case [final box, final mermaid.SceneText name, ...final rows]
      when box is! mermaid.SceneText) {
    // By their bounds: drawn by hand, a shape is a group of strokes.
    final rect = mermaid.sceneBounds([box])!;
    final row = rows.isEmpty ? null : mermaid.sceneBounds([rows.first]);
    // No rows, or the words on a line, which stay where they are.
    final bottom = row?.top ?? rect.bottom;
    final height = name.bounds.height - (row == null ? 0 : _nameRoom);
    return mermaid.SceneGroup(
      id: group.id,
      semanticLabel: group.semanticLabel,
      link: group.link,
      tooltip: group.tooltip,
      children: [
        group.children.first,
        _moved(
          name,
          mermaid.Rect.fromLTWH(
            name.bounds.left,
            (rect.top + bottom - height) / 2,
            name.bounds.width,
            height,
          ),
        ),
        for (final node in rows)
          node is mermaid.SceneText
              ? _moved(node, node.bounds.translate(-_cellRoom / 2, 0))
              : node,
      ],
    );
  }
  return group;
}

mermaid.SceneText _moved(mermaid.SceneText text, mermaid.Rect bounds) =>
    mermaid.SceneText(
      text: text.text,
      bounds: bounds,
      style: text.style,
      color: text.color,
      align: text.align,
      rotation: text.rotation,
      underline: text.underline,
    );
