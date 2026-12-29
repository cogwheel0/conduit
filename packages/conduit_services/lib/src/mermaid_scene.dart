import 'dart:math' as math;

import 'package:mermaid_core/mermaid_core.dart' as mermaid;

/// [code] laid out in Mermaid's own light or dark theme, for every page that
/// draws a diagram. Throws what the engine throws.
mermaid.RenderScene layOutMermaid(
  String code, {
  required mermaid.TextMeasurer measurer,
  required bool dark,
}) {
  mermaid.MermaidTheme themeFor({required bool dark}) =>
      dark ? mermaid.MermaidTheme.darkTheme : mermaid.MermaidTheme.defaultTheme;
  // What a diagram leaves to us suits the ground it asks for, not the page.
  final page = dark ? mermaid.Color.black : mermaid.Color.white;
  final ground = mermaid.resolveTheme(code, themeFor(dark: dark)).background;
  final theme = themeFor(dark: !_isLight(_over(ground, page)));
  // With what the diagram says of the theme itself, as the engine draws it.
  final own = mermaid.resolveTheme(code, theme);
  // Made for a dark ground, whoever chose it: these are the theme's alone, no
  // diagram sets them.
  final forDark = own.cScale0 == mermaid.MermaidTheme.darkTheme.cScale0;
  final type = mermaid.detectDiagramType(code);
  final scene = mermaid.Mermaid(measurer: measurer, theme: theme).render(
    switch (type) {
      mermaid.DiagramType.flowchart => _breakLabels(code),
      mermaid.DiagramType.gantt => _withReadableWords(code),
      _ => code,
    },
  );
  // A transparent ground is none: a theme made for the other page needs one.
  // One that can be seen through is as it looks on the page: not every host
  // draws it so.
  final background = switch (scene.background) {
    final own? when own.alpha > 0 => _over(own, page),
    _ when forDark != dark => forDark ? _darkGround : mermaid.Color.white,
    final none => none,
  };
  mermaid.RenderScene drawn(List<mermaid.SceneNode> nodes) =>
      mermaid.RenderScene(
        size: scene.size,
        background: background,
        nodes: nodes,
      );
  mermaid.RenderScene each(mermaid.SceneNode Function(mermaid.SceneNode) map) =>
      drawn(scene.nodes.map(map).toList());
  return switch (type) {
    // A column's title stands on the page, in a grey of the engine's for a light
    // one. A light theme the diagram names itself brings its own ground.
    mermaid.DiagramType.kanban
        when forDark || scene.background == theme.background =>
      each(
        (node) => node is mermaid.SceneText && node.color == _titleGrey
            ? node.copyWith(color: own.textColor)
            : node,
      ),
    mermaid.DiagramType.sankey => each((node) => _band(node, dark: forDark)),
    mermaid.DiagramType.er
        when forDark ||
            own.textColor != theme.textColor ||
            own.edgeLabelBackground != theme.edgeLabelBackground =>
      each((node) => _readableOnLine(node, own)),
    mermaid.DiagramType.classDiagram => drawn(
      _endsBesideLabels(
        scene.nodes,
        // They are black in the engine, on a dark ground too.
        color: forDark || own.textColor != theme.textColor
            ? own.textColor
            : null,
      ),
    ),
    mermaid.DiagramType.sequence => each(
      (node) => _numberOnBadge(
        node,
        own,
        _over(own.lineColor, _over(background ?? page, page)),
      ),
    ),
    // The engine has lines in black or grey, whatever the ground is, and the
    // dark theme has points as dark as what they stand on.
    mermaid.DiagramType.timeline ||
    mermaid.DiagramType.journey when forDark => each(
      (node) => _recoloured(node, mermaid.Color.black, own.lineColor),
    ),
    mermaid.DiagramType.c4 when forDark => each(
      (node) => _recoloured(node, _c4Grey, own.textColor),
    ),
    mermaid.DiagramType.quadrant
        when forDark && own.quadrantPointFill == theme.quadrantPointFill =>
      each(
        (node) => _recoloured(
          node,
          own.quadrantPointFill,
          own.quadrantPointTextFill,
          points: true,
        ),
      ),
    _ => drawn(scene.nodes),
  };
}

const _c4Grey = mermaid.Color(0xff444444);
const _titleGrey = mermaid.Color(0xff333333);

/// The ground Mermaid's dark theme is made for.
const _darkGround = mermaid.Color(0xff333333);

/// Whether black can be read better on [color] than white (WCAG's contrast).
bool _isLight(mermaid.Color color) {
  double part(int value) {
    final share = value / 255;
    return share <= 0.04045
        ? share / 12.92
        : math.pow((share + 0.055) / 1.055, 2.4).toDouble();
  }

  return part(color.red) * 0.2126 +
          part(color.green) * 0.7152 +
          part(color.blue) * 0.0722 >
      0.179;
}

/// [color] as it looks on the opaque [ground].
mermaid.Color _over(mermaid.Color color, mermaid.Color ground) {
  int part(int above, int below) =>
      (below + (above - below) * color.alpha / 255).round();
  return mermaid.Color.fromARGB(
    255,
    part(color.red, ground.red),
    part(color.green, ground.green),
    part(color.blue, ground.blue),
  );
}

/// [code], a Gantt chart, with its words as large as in the other diagrams:
/// Mermaid's own size for them is too small for a phone, where the whole chart
/// is fitted into the page. One the chart sets itself stays. It is added at the
/// end, so that what the engine says about a line still names the right one.
String _withReadableWords(String code) {
  const size = 13.6;
  final own = mermaid.resolveDiagramConfig(code, 'gantt');
  final sizes = [
    for (final name in ['fontSize', 'sectionFontSize'])
      if (!own.containsKey(name)) '"$name": $size',
  ];
  return sizes.isEmpty
      ? code
      : '$code\n%%{init: {"gantt": {${sizes.join(', ')}}}}%%';
}

/// A Sankey band as the shape it covers. The engine strokes its middle line as
/// wide as the band, in colours that go over from one end's to the other's: a
/// host draws those for what is filled only (`DiagramOpDto.gradient`). It has
/// them multiplied with the page, which on a dark one makes them black.
mermaid.SceneNode _band(mermaid.SceneNode node, {required bool dark}) {
  final blend = dark ? mermaid.SceneBlendMode.normal : null;
  if (node case mermaid.SceneShape(
    geometry: mermaid.PathGeometry(
      commands: [
        mermaid.MoveTo(p: final from),
        mermaid.CubicTo(:final c1, :final c2, p: final to),
      ],
    ),
    fill: null,
    stroke: mermaid.Stroke(:final color, :final width, :final gradient?),
  )) {
    final half = mermaid.Point(0, width / 2);
    return mermaid.SceneShape(
      geometry: mermaid.PathGeometry([
        mermaid.MoveTo(from - half),
        mermaid.CubicTo(c1 - half, c2 - half, to - half),
        mermaid.LineTo(to + half),
        mermaid.CubicTo(c2 + half, c1 + half, from + half),
        const mermaid.ClosePath(),
      ]),
      fill: mermaid.Fill(color, gradient: gradient),
      blendMode: blend ?? node.blendMode,
      paintRole: node.paintRole,
    );
  }
  return node is mermaid.SceneShape ? node.copyWith(blendMode: blend) : node;
}

/// A sequence's number in black or white, whichever can be read better on what is
/// [behind] it: its badge, or what shows through that. The engine writes it in
/// the [theme]'s background, which can be transparent, or as light as the badge.
mermaid.SceneNode _numberOnBadge(
  mermaid.SceneNode node,
  mermaid.MermaidTheme theme,
  mermaid.Color behind,
) {
  return switch (node) {
    mermaid.SceneGroup() => mermaid.SceneGroup(
      id: node.id,
      role: node.role,
      semanticLabel: node.semanticLabel,
      link: node.link,
      tooltip: node.tooltip,
      edge: node.edge,
      children: [
        for (final child in node.children) _numberOnBadge(child, theme, behind),
      ],
    ),
    // A badge that can't be seen, as what is behind it: not every host leaves
    // it out.
    mermaid.SceneShape(:final fill?) when fill.color.alpha == 0 =>
      node.copyWith(fill: mermaid.Fill(behind)),
    mermaid.SceneText()
        when node.color == theme.background &&
            int.tryParse(node.text) != null =>
      node.copyWith(
        color: _isLight(behind)
            ? mermaid.Color.black
            : mermaid.Color.white,
      ),
    _ => node,
  };
}

/// [node] with [to] for its lines, arrows and words in [from], or for its
/// [points] alone.
mermaid.SceneNode _recoloured(
  mermaid.SceneNode node,
  mermaid.Color from,
  mermaid.Color to, {
  bool points = false,
}) => switch (node) {
  mermaid.SceneGroup() => mermaid.SceneGroup(
    id: node.id,
    role: node.role,
    semanticLabel: node.semanticLabel,
    link: node.link,
    tooltip: node.tooltip,
    edge: node.edge,
    children: [
      for (final child in node.children)
        _recoloured(child, from, to, points: points),
    ],
  ),
  mermaid.SceneShape(:final geometry, :final fill, :final stroke)
      when (geometry is mermaid.CircleGeometry) == points =>
    node.copyWith(
      fill: fill?.color == from ? mermaid.Fill(to) : fill,
      stroke: stroke?.color == from
          ? mermaid.Stroke(
              color: to,
              width: stroke!.width,
              dash: stroke.dash,
            )
          : stroke,
    ),
  mermaid.SceneText() when !points && node.color == from => node.copyWith(
    color: to,
  ),
  _ => node,
};

/// The words on a line between entities as on any other diagram's line: the
/// engine has them in the border's colour on the light theme's own yellow.
mermaid.SceneNode _readableOnLine(
  mermaid.SceneNode node,
  mermaid.MermaidTheme theme,
) {
  if (node is! mermaid.SceneGroup ||
      node.role != mermaid.SceneGroupRole.edgeLabel) {
    return node;
  }
  final ground = theme.edgeLabelBackground;
  mermaid.SceneNode painted(mermaid.SceneNode node) => switch (node) {
    mermaid.SceneGroup() => mermaid.SceneGroup(
      id: node.id,
      role: node.role,
      semanticLabel: node.semanticLabel,
      children: node.children.map(painted).toList(),
    ),
    mermaid.SceneText() => node.copyWith(color: theme.textColor),
    mermaid.SceneShape(:final fill, :final stroke) => node.copyWith(
      fill: fill == null ? null : mermaid.Fill(ground),
      // Drawn by hand, the ground is made of strokes.
      stroke: stroke == null
          ? null
          : mermaid.Stroke(color: ground, width: stroke.width),
    ),
  };
  return painted(node);
}

/// The [nodes] of a class diagram with what stands at a line's ends (`1`, `*`)
/// beside the line's label. The engine sets the label in the middle of the line
/// and the ends at a fixed distance, so they meet on a short one.
List<mermaid.SceneNode> _endsBesideLabels(
  List<mermaid.SceneNode> nodes, {
  required mermaid.Color? color,
}) {
  final labels = [
    for (final node in nodes)
      if (node is mermaid.SceneGroup &&
          node.role == mermaid.SceneGroupRole.edgeLabel)
        ?mermaid.sceneBounds([node]),
  ];
  return [
    for (final node in nodes)
      node is mermaid.SceneText
          ? node.copyWith(
              bounds: labels.fold(node.bounds, _beside),
              color: node.color == mermaid.Color.black ? color : null,
            )
          : node,
  ];
}

/// [end], moved the shortest way out of [label] where they meet.
mermaid.Rect _beside(mermaid.Rect? end, mermaid.Rect label) {
  const room = 1.0;
  final up = end!.bottom - label.top, down = label.bottom - end.top;
  final left = end.right - label.left, right = label.right - end.left;
  final least = [up, down, left, right].reduce(math.min);
  if (least <= -room) return end;
  final by = least + room;
  return switch (least) {
    _ when least == up => end.translate(0, -by),
    _ when least == down => end.translate(0, by),
    _ when least == left => end.translate(-by, 0),
    _ => end.translate(by, 0),
  };
}

/// [code], a flowchart, with each `\n` in a label as the line break models mean
/// by it and mermaid.js draws. Labels are read line by line, so a quote or a
/// bracket left open reaches no other line.
String _breakLabels(String code) {
  if (!code.contains(r'\n')) return code;
  return [
    for (final line in code.split('\n'))
      _notDrawn.hasMatch(line) ? line : _breakLabelsOf(line),
  ].join('\n');
}

/// Comments and statements that say how a box looks or what a click does.
final RegExp _notDrawn = RegExp(
  r'^\s*(?:%%|(?:click|href|style|linkStyle|classDef|class)\s)',
);

/// [line] with each label broken: one in quotes, between bars or in a box's
/// brackets, which may hold quotes with brackets in them. Its places are read a
/// fixed number of times, however many brackets it leaves open: Flutter's page
/// lays out on the UI thread.
String _breakLabelsOf(String line) {
  final closes = <String, List<int>>{};
  final broken = StringBuffer();
  var from = 0;
  while (from < line.length) {
    final open = line[from];
    final close = switch (open) {
      '"' || '|' => line.indexOf(open, from + 1),
      '[' || '(' || '{' => (closes[open] ??= _closes(line, switch (open) {
        '[' => ']',
        '(' => ')',
        _ => '}',
      }))[from + 1],
      _ => -1,
    };
    if (close < 0) {
      broken.write(open);
      from++;
    } else {
      broken.write(_breakLabel(line.substring(from, close + 1)));
      from = close + 1;
    }
  }
  return broken.toString();
}

/// For each place in [line], where a label that starts there ends: the next
/// [close] outside quotes, or -1 for none. Read from the end, as each place is
/// then told by a later one.
List<int> _closes(String line, String close) {
  final ends = List.filled(line.length + 1, -1);
  var quote = -1;
  for (var at = line.length - 1; at >= 0; at--) {
    final char = line[at];
    if (char == close) {
      ends[at] = at;
    } else if (char == '"') {
      // Past the quoted text; a quote left open holds the rest of the line.
      if (quote >= 0) ends[at] = ends[quote + 1];
      quote = at;
    } else {
      ends[at] = ends[at + 1];
    }
  }
  return ends;
}

/// What keeps its backslash in a label: a formula, a Markdown string, and the
/// bracket of a slanted box (`[\north\]`); or a `\n` to break at.
final RegExp _kept = RegExp(r'\$\$.*?\$\$|`[^`]*`|^\[\\|\\n');

String _breakLabel(String label) => label.replaceAllMapped(
  _kept,
  (match) => match[0] == r'\n' ? '<br/>' : match[0]!,
);
