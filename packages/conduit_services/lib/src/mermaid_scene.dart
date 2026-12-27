import 'package:mermaid_core/mermaid_core.dart' as mermaid;

/// [code] laid out in Mermaid's own light or dark theme, for every page that
/// draws a diagram. Throws what the engine throws.
mermaid.RenderScene layOutMermaid(
  String code, {
  required mermaid.TextMeasurer measurer,
  required bool dark,
}) {
  final scene = mermaid.Mermaid(
    measurer: measurer,
    theme: dark
        ? mermaid.MermaidTheme.darkTheme
        : mermaid.MermaidTheme.defaultTheme,
  ).render(code);
  if (mermaid.detectDiagramType(code) != mermaid.DiagramType.er) return scene;
  return mermaid.RenderScene(
    size: scene.size,
    background: scene.background,
    nodes: [
      for (final node in scene.nodes)
        node is mermaid.SceneGroup ? _table(node) : node,
    ],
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
  if (group.children case [
    mermaid.SceneShape(geometry: mermaid.RectGeometry(:final rect)),
    final mermaid.SceneText name,
    ...final rows,
  ]) {
    final (bottom, height) = switch (rows.firstOrNull) {
      mermaid.SceneShape(geometry: mermaid.RectGeometry(rect: final row)) => (
        row.top,
        name.bounds.height - _nameRoom,
      ),
      // No rows, or the words on a line, which stay where they are.
      _ => (rect.bottom, name.bounds.height),
    };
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
