@TestOn('vm')
library;

import 'dart:async';
import 'dart:math';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/diagrams_service.dart';
import 'package:conduit_services/src/mermaid_scene.dart';
import 'package:fake_async/fake_async.dart';
import 'package:mermaid_core/mermaid_core.dart' as mermaid;
import 'package:test/test.dart';

Matcher _refused(String code, [String? reason]) => isA<RpcError>()
    .having((e) => e.code, 'code', code)
    .having((e) => e.args['reason'], 'reason', reason);

const _scene = DiagramSceneDto(width: 1, height: 1);

/// How far apart two colours are, as WCAG counts it.
double _contrast(int one, int other) {
  double light(int argb) {
    double part(int shift) {
      final c = (argb >> shift & 0xff) / 255;
      return c <= 0.03928
          ? c / 12.92
          : pow((c + 0.055) / 1.055, 2.4).toDouble();
    }

    return 0.2126 * part(16) + 0.7152 * part(8) + 0.0722 * part(0);
  }

  final [low, high] = [light(one), light(other)]..sort();
  return (high + 0.05) / (low + 0.05);
}

/// `diagrams.render`: a model's Mermaid source laid out by the engine
/// Flutter's page draws with, bounded in size, things drawn and time.
void main() {
  test('a flowchart is laid out as boxes, text and lines, in the theme '
      'asked for', () async {
    final diagrams = DiagramsService();
    final light = await diagrams.render(
      const DiagramQuery(code: 'graph TD\n  Dock --> Ferry'),
    );
    expect(light.width, greaterThan(0));
    expect(light.height, greaterThan(0));
    expect(
      light.ops
          .where((op) => op.kind == DiagramOpKind.text)
          .map((op) => op.text),
      containsAll(<String>['Dock', 'Ferry']),
    );
    final lines = light.ops.where((op) => op.kind == DiagramOpKind.path);
    expect(lines, isNotEmpty);
    expect(lines.first.path, startsWith('M '));
    expect(lines.first.path, isNot(contains(RegExp(r'[^MLCQZ0-9. -]'))));

    final dark = await diagrams.render(
      const DiagramQuery(code: 'graph TD\n  Dock --> Ferry', dark: true),
    );
    Set<int?> fills(DiagramSceneDto scene) => {
      for (final op in scene.ops)
        if (op.kind == DiagramOpKind.rect) op.fill,
    };
    expect(fills(dark), isNot(fills(light)));
  });

  test('the words of a table stay in their place, with room around them', () {
    final scene = DiagramsService.layOut('''
erDiagram
  HARBOURMASTER ||--o{ FERRY_TIMETABLE : keeps
  FERRY_TIMETABLE {
    string hour
    int berth
  }''', dark: false);
    DiagramOpDto text(String word) => scene.ops.singleWhere(
      (op) => op.kind == DiagramOpKind.text && op.text == word,
    );
    final boxes = scene.ops.where((op) => op.kind == DiagramOpKind.rect);
    double middle(DiagramOpDto op) => op.y! + op.height! / 2;
    // One without rows: in the middle.
    final alone = text('HARBOURMASTER');
    final box = boxes.singleWhere(
      (op) => op.height! > 60 && op.y! < alone.y! && middle(op) < 100,
    );
    expect(middle(alone), closeTo(middle(box), 0.01));

    // Rows under a name of their own.
    final type = text('string'), column = text('hour');
    final row = boxes.singleWhere(
      (op) => op.height! < 60 && (middle(op) - middle(type)).abs() < 0.01,
    );
    final name = text('FERRY_TIMETABLE');
    expect(name.y! + name.height!, lessThan(row.y!));
    final left = type.x! - row.x!;
    expect(left, greaterThan(3));
    // The next column begins as far after the word as the word is in from its
    // own line.
    final line = column.x! - left;
    expect(line - (type.x! + type.width!), closeTo(left, 0.01));
  });

  test('drawn by hand, a table has its words in the same places', () {
    List<DiagramOpDto> texts(String look) => [
      ...DiagramsService.layOut('''
%%{init: {"look": "$look"}}%%
erDiagram
  HARBOURMASTER ||--o{ FERRY_TIMETABLE : keeps
  FERRY_TIMETABLE {
    string hour
  }''', dark: false).ops.where((op) => op.kind == DiagramOpKind.text),
    ];
    final plain = texts('classic'), byHand = texts('handDrawn');
    expect(byHand.map((op) => op.text), plain.map((op) => op.text));
    for (final (n, op) in byHand.indexed) {
      // Its lines waver by a point or two.
      expect(op.x, closeTo(plain[n].x!, 2), reason: op.text);
      expect(op.y, closeTo(plain[n].y!, 2), reason: op.text);
    }
  });

  test('a card is as high as its words need between its margins', () {
    // Wider than the room in the card, and not than the card.
    const words = 'Paint the lamp room now';
    final scene = DiagramsService.layOut(
      'kanban\n  todo[To do]\n    a[$words]',
      dark: false,
    );
    final title = scene.ops.singleWhere(
      (op) => op.text?.replaceAll('\n', ' ') == words,
    );
    const measurer = mermaid.ApproximateTextMeasurer();
    final needs = measurer.measure(
      words,
      mermaid.TextStyleSpec(fontFamily: '', fontSize: title.fontSize!),
      maxWidth: title.width,
    );
    expect(needs.height, greaterThan(title.fontSize! * 2));
    expect(title.height, needs.height);
  });

  test('a column\'s title can be read on the page as its cards can', () {
    int? colour(String word, {required bool dark, String look = ''}) =>
        DiagramsService.layOut(
          '${look}kanban\n  todo[To do]\n    a[Mend the net]',
          dark: dark,
        ).ops.singleWhere((op) => op.text == word).fill;
    for (final dark in [false, true]) {
      expect(colour('To do', dark: dark), colour('Mend the net', dark: dark));
    }
    // Its own light ground keeps its dark title.
    const forest = '%%{init: {"theme": "forest"}}%%\n';
    expect(
      colour('To do', dark: true, look: forest),
      colour('To do', dark: false, look: forest),
    );
  });

  test('a label on the middle line of a left-to-right diagram is on its '
      'arrow', () {
    DiagramOpDto text(DiagramSceneDto scene, String said) =>
        scene.ops.singleWhere((op) => op.text == said);
    double middle(DiagramOpDto op) => op.y! + op.height! / 2;
    for (final code in [
      'flowchart LR\n  Dock -->|calm sea| Ferry',
      'flowchart RL\n  Dock -->|calm sea| Ferry',
      'flowchart LR\n  Dock -->|calm sea| Fog\n  Fog --> Ferry\n  Fog --> Isle',
    ]) {
      final scene = DiagramsService.layOut(code, dark: false);
      final label = text(scene, 'calm sea');
      expect(middle(label), closeTo(middle(text(scene, 'Dock')), 1));
      final ends = [text(scene, 'Dock').x!, text(scene, 'Ferry').x!];
      expect(label.x, inExclusiveRange(ends.reduce(min), ends.reduce(max)));
    }
  });

  test(r'a \n in a label of a flowchart is a line break', () {
    List<String?> said(String line) => [
      for (final op in DiagramsService.layOut(
        'flowchart TD\n  $line',
        dark: false,
      ).ops)
        if (op.kind == DiagramOpKind.text) op.text,
    ];
    for (final label in [
      r'A[one\ntwo] --> B',
      r'A["one\ntwo"] --> B',
      r'A(["one\ntwo"]) --> B',
      r'A{one\ntwo} --> B',
      r'A((one\ntwo)) --> B',
      r'A -->|one\ntwo| B',
      r'A@{ shape: rect, label: "one\ntwo" } --> B',
    ]) {
      expect(said(label), contains('one\ntwo'), reason: label);
    }
    expect(said(r'A["one ] \n two"] --> B'), contains('one ] \n two'));

    // Not where the backslash belongs to the shape or to what is written.
    expect(said(r'A[\north\] --> B'), contains('north'));
    expect(said(r'A -- one\ntwo --> B'), contains(r'one\ntwo'));
    expect(said('A[one] --> B\n  %% [C\\new]'), contains('one'));

    // Nor in a formula: one sign each, as with a command of another letter.
    int drawn(String formula) => DiagramsService.layOut(
      'flowchart TD\n  A["\$\$$formula\$\$"]',
      dark: false,
    ).ops.length;
    expect(drawn(r'\nabla'), drawn(r'\alpha'));
    expect(drawn(r'\nu'), drawn(r'\alpha'));
    expect(
      said(r'A["one\ntwo $$\nabla$$"]'),
      isNot(contains(contains('abla'))),
    );

    // Another kind of diagram is as it was.
    final sequence = DiagramsService.layOut(
      'sequenceDiagram\n  A->>B: one\\ntwo',
      dark: false,
    );
    expect(sequence.ops.map((op) => op.text), contains(r'one\ntwo'));
  });

  // Flutter's page lays out on the UI thread. Read to the end of the line from
  // each open bracket, one of these lines takes minutes.
  test('a long line of open brackets is refused in no time', () {
    for (final open in ['[', '(', '{', '["', '("[']) {
      final line = 'C${open * (200000 ~/ open.length)}';
      expect(
        () => DiagramsService.layOut(
          'flowchart TD\n  A[one\\ntwo]\n  $line',
          dark: false,
        ),
        throwsA(anything),
        reason: open,
      );
    }
  });

  test(r'a \n is a line break in each label of a long line', () {
    final boxes = [for (var i = 0; i < 40; i++) 'A$i[one\\ntwo]'];
    final scene = DiagramsService.layOut(
      'flowchart TD\n  ${boxes.join(' & ')}',
      dark: false,
    );
    expect(scene.ops.where((op) => op.text == 'one\ntwo'), hasLength(40));
  });

  test('the numbers of a sequence can be read in the dark, in a theme it names '
      'itself too', () {
    const dark = '"theme": "dark"';
    for (final (own, page, ground) in [
      ('', true, 0),
      ('%%{init: {$dark}}%%\n', true, 0),
      ('---\nconfig:\n  theme: dark\n---\n', true, 0),
      // Made for the dark: on a light page it brings a dark ground.
      ('%%{init: {$dark}}%%\n', false, 0xff333333),
      // Its lines are dark, and the badges with them.
      ('%%{init: {"themeVariables": {"lineColor": "#223"}}}%%\n', true, 0),
      // Light badges, on a ground that isn't transparent.
      (
        '%%{init: {"themeVariables": {"lineColor": "#ffee99"}}}%%\n',
        false,
        0xffffffff,
      ),
      // In between: black can be read better on this green than white.
      (
        '%%{init: {"themeVariables": {"lineColor": "#00bb00"}}}%%\n',
        false,
        0xffffffff,
      ),
      // The badge can't be seen: the number stands on the ground.
      for (final page in [false, true])
        (
          '%%{init: {"themeVariables": {"lineColor": "transparent"}}}%%\n',
          page,
          page ? 0 : 0xffffffff,
        ),
      // A ground it asks for stays.
      (
        '%%{init: {"themeVariables": {"background": "#000000"}}}%%\n',
        true,
        0xff000000,
      ),
    ]) {
      final scene = DiagramsService.layOut(
        '${own}sequenceDiagram\n  autonumber\n  Dock->>Ferry: Cast off',
        dark: page,
      );
      final number = scene.ops.singleWhere((op) => op.text == '1');
      final badge = scene.ops.singleWhere(
        (op) => op.kind == DiagramOpKind.ellipse,
      );
      expect(number.fill! >>> 24, 0xff, reason: own);
      expect(badge.fill! >>> 24, 0xff, reason: own);
      expect(_contrast(number.fill!, badge.fill!), greaterThan(4), reason: own);
      expect(scene.background ?? 0, ground, reason: own);
    }
  });

  test('a label in a box of two lines comes in two lines', () {
    final scene = DiagramsService.layOut(
      'mindmap\n  root\n    Deckhand with a rather long name',
      dark: false,
    );
    final said = scene.ops.map((op) => op.text).whereType<String>();
    expect(said, contains('Deckhand with a rather long\nname'));
  });

  test('a band of a Sankey diagram goes over from one colour to the other', () {
    final scene = DiagramsService.layOut(
      'sankey-beta\n\nCoal,Homes,40\nGas,Homes,25\n',
      dark: false,
    );
    final ends = scene.ops.where((op) => op.kind == DiagramOpKind.rect);
    final bands = scene.ops.where((op) => op.kind == DiagramOpKind.path);
    expect(bands, hasLength(2));
    for (final band in bands) {
      // What a host fills, as it draws no such line.
      expect(band.gradient!.colors.toSet(), hasLength(2));
      expect(band.stroke, isNull);
      expect(band.path, endsWith('Z'));
    }
    // As wide together as the end they share: from the first point to the last.
    double width(DiagramOpDto band) {
      final words = band.path!.split(' ');
      return double.parse(words[words.length - 2]) - double.parse(words[2]);
    }

    expect(
      bands.map(width).reduce((a, b) => a + b),
      closeTo(ends.map((op) => op.height!).reduce(max), 0.1),
    );
  });

  test('the words of a Gantt chart are as large as it says, else readable, and '
      'its dates stay apart', () {
    List<DiagramOpDto> words(String settings) => [
      ...DiagramsService.layOut(
        '''
${settings}gantt
  dateFormat YYYY-MM-DD
  section Survey
  Divers :a, 2027-03-01, 4d
  section Work
  New piles :after a, 12d''',
        dark: false,
      ).ops.where((op) => op.kind == DiagramOpKind.text),
    ];
    double sizeOf(List<DiagramOpDto> all, String word) =>
        all.singleWhere((op) => op.text == word).fontSize!;

    final plain = words('');
    expect(sizeOf(plain, 'Divers'), 13.6);
    expect(sizeOf(plain, 'Survey'), 13.6);
    final dates = plain.where((op) => op.text!.startsWith('2027-')).toList();
    expect(dates.length, greaterThan(3));
    for (var i = 1; i < dates.length; i++) {
      final before = dates[i - 1];
      expect(dates[i].x, greaterThan(before.x! + before.width!));
    }

    for (final own in [
      '%%{init: {"gantt": {"fontSize": 20}}}%%\n',
      '---\nconfig:\n  gantt:\n    fontSize: 20\n---\n',
    ]) {
      final set = words(own);
      expect(sizeOf(set, 'Divers'), 20, reason: own);
      expect(sizeOf(set, 'Survey'), 13.6, reason: own);
    }
  });

  test('a mistake in a Gantt chart is told at its line', () {
    expect(
      () => DiagramsService.layOut(
        'gantt\n  dateFormat YYYY-MM-DD\n  Divers, someday',
        dark: false,
      ),
      throwsA(
        isA<mermaid.MermaidParseException>().having((e) => e.line, 'line', 3),
      ),
    );
  });

  test('the bands of a Sankey diagram are painted over a dark page', () {
    // Multiplied with it, as the engine means them for a light one, they are
    // black.
    for (final colour in ['gradient', 'source']) {
      final scene = layOutMermaid(
        '%%{init: {"sankey": {"linkColor": "$colour"}}}%%\n'
        'sankey-beta\n\nCoal,Homes,40\nGas,Homes,25\n',
        measurer: const mermaid.ApproximateTextMeasurer(),
        dark: true,
      );
      final shapes = scene.nodes.whereType<mermaid.SceneShape>();
      expect(shapes, hasLength(greaterThan(4)), reason: colour);
      expect(
        shapes.map((shape) => shape.blendMode),
        everyElement(mermaid.SceneBlendMode.normal),
        reason: colour,
      );
    }
  });

  test('the words on a line between entities can be read on their ground', () {
    for (final look in ['classic', 'handDrawn']) {
      final ops = DiagramsService.layOut('''
%%{init: {"look": "$look"}}%%
erDiagram
  FERRY ||--o{ CROSSING : makes''', dark: true).ops;
      final said = ops.indexWhere((op) => op.text == 'makes');
      final ground = ops[said - 1].fill ?? ops[said - 1].stroke!;
      expect(ground >>> 24, 0xff, reason: look);
      expect(_contrast(ground, ops[said].fill!), greaterThan(4), reason: look);
    }
  });

  test('a transparent ground is none, and an unknown theme is the default one',
      () {
    for (final page in [false, true]) {
      for (final own in [
        for (final none in [
          'transparent',
          '#00000000',
          'rgba(10, 20, 30, 0)',
          'none',
          'notacolour',
        ])
          for (final theme in ['', '"theme": "default", ', '"theme": "dark", '])
            '$theme"themeVariables": {"background": "$none"}',
        '"theme": "darkly"',
      ]) {
        final scene = DiagramsService.layOut(
          '%%{init: {$own}}%%\nsequenceDiagram\n  Dock->>Ferry: Cast off',
          dark: page,
        );
        final paper = page ? 0xff000000 : 0xffffffff;
        final ground = (scene.background ?? 0) >>> 24 == 0
            ? paper
            : scene.background!;
        expect(
          _contrast(
            scene.ops.singleWhere((op) => op.text == 'Cast off').fill!,
            ground,
          ),
          greaterThan(4),
          reason: '$own on $page',
        );
        // One of its own only where the theme it names isn't made for the page.
        if (!own.contains('theme"')) {
          expect(_contrast(ground, paper), 1, reason: '$own on $page');
        }
        if (own.contains('darkly')) {
          expect(_contrast(ground, 0xffffffff), 1, reason: '$own on $page');
        }
      }
    }
  });

  test('a named dark theme has its ground whatever colour its text is', () {
    for (final text in ['#000000', '#ffffff']) {
      final scene = DiagramsService.layOut(
        '%%{init: {"theme": "dark", "themeVariables": {"textColor": "$text"}}}%%\n'
        'sequenceDiagram\n  Dock->>Ferry: Cast off',
        dark: false,
      );
      expect(scene.background, 0xff333333, reason: text);
    }
  });

  test('a ground one can see through is judged by how it looks on the page', () {
    for (final (ground, page, seen) in [
      ('rgba(0, 0, 0, 0.1)', false, 0xffe5e5e5),
      ('rgba(255, 255, 255, 0.1)', true, 0xff1a1a1a),
      ('rgba(0, 0, 0, 0.9)', false, 0xff191919),
    ]) {
      final scene = DiagramsService.layOut(
        '%%{init: {"themeVariables": {"background": "$ground"}}}%%\n'
        'sequenceDiagram\n  Dock->>Ferry: Cast off',
        dark: page,
      );
      expect(scene.background, seen, reason: ground);
      final words = scene.ops.singleWhere((op) => op.text == 'Cast off').fill!;
      expect(_contrast(words, seen), greaterThan(4), reason: ground);
    }
  });

  test('the words of a diagram can be read on the ground it brings', () {
    for (final (own, page) in [
      ('"themeVariables": {"background": "#000000"}', false),
      ('"themeVariables": {"background": "#ffffff"}', true),
      ('"theme": "dark"', false),
      ('"theme": "forest"', true),
    ]) {
      for (final (code, words) in [
        ('sequenceDiagram\n  Dock->>Ferry: Cast off', ['Cast off']),
        ('classDiagram\n  Harbour "1" --> "9" Vessel', ['1', '9']),
        ('kanban\n  todo[To do]\n    net[Mend the net]', ['To do']),
      ]) {
        final scene = DiagramsService.layOut(
          '%%{init: {$own}}%%\n$code',
          dark: page,
        );
        expect(scene.background! >>> 24, 0xff, reason: own);
        for (final word in words) {
          expect(
            _contrast(
              scene.ops.singleWhere((op) => op.text == word).fill!,
              scene.background!,
            ),
            greaterThan(4),
            reason: '$own, $word',
          );
        }
      }
    }
  });

  test('lines and points can be seen in the dark, and stay as they were in the '
      'light', () {
    for (final (code, seen) in <(String, bool Function(DiagramOpDto))>[
      // The axis, its arrow and the lines down to what happened.
      (
        'timeline\n  1890 : Oil\n  1935 : Gas',
        (op) =>
            op.kind == DiagramOpKind.path &&
            (op.dash != null || op.strokeWidth == 4),
      ),
      (
        'journey\n  section Morning\n    Coffee: 5: Avery',
        (op) => op.kind == DiagramOpKind.path && op.fill != null,
      ),
      (
        'quadrantChart\n  Island: [0.3, 0.4]',
        (op) => op.kind == DiagramOpKind.ellipse,
      ),
      (
        'C4Context\n  Person(k, "Keeper")\n  System(l, "Lamp")\n'
            '  Rel(k, l, "lights")',
        (op) =>
            op.text == 'lights' ||
            op.kind == DiagramOpKind.path && op.stroke != null,
      ),
    ]) {
      for (final (dark, card) in [(true, 0xff141414), (false, 0xfff3f3f3)]) {
        final ops = DiagramsService.layOut(code, dark: dark).ops.where(seen);
        expect(ops, isNotEmpty, reason: code);
        for (final op in ops) {
          expect(
            _contrast((op.fill ?? op.stroke)!, card),
            greaterThan(dark ? 4 : 1.5),
            reason: '$code, dark: $dark',
          );
        }
      }
    }
  });

  test('a diagram\'s own colours are taken for the words we colour', () {
    const own =
        '%%{init: {"themeVariables": {"textColor": "#ffcc00", '
        '"edgeLabelBackground": "#003366"}}}%%\n';
    for (final dark in [true, false]) {
      List<DiagramOpDto> ops(String code) =>
          DiagramsService.layOut('$own$code', dark: dark).ops;
      const yellow = 0xffffcc00;

      final lines = ops('erDiagram\n  FERRY ||--o{ CROSSING : makes');
      final said = lines.indexWhere((op) => op.text == 'makes');
      expect(lines[said].fill, yellow);
      expect(lines[said - 1].fill, 0xff003366);

      final ends = ops('classDiagram\n  Harbour "1" --> "9" Vessel');
      expect(ends.singleWhere((op) => op.text == '9').fill, yellow);

      final board = ops('kanban\n  todo[To do]\n    net[Mend the net]');
      expect(board.singleWhere((op) => op.text == 'To do').fill, yellow);
    }
  });

  test('what stands at the ends of a class line is beside its label', () {
    for (final direction in ['TB', 'LR']) {
      final ops = DiagramsService.layOut('''
classDiagram
  direction $direction
  Harbour "1" o-- "0..n" Vessel : berths
''', dark: false).ops;
      final said = ops.indexWhere((op) => op.text == 'berths');
      // The label's own ground, drawn right before its words.
      final label = ops[said - 1];
      expect(label.kind, DiagramOpKind.rect);
      for (final end in ops.where((op) => {'1', '0..n'}.contains(op.text))) {
        final apart =
            end.x! + end.width! <= label.x! ||
            end.x! >= label.x! + label.width! ||
            end.y! + end.height! <= label.y! ||
            end.y! >= label.y! + label.height!;
        expect(apart, isTrue, reason: '$direction ${end.text}');
      }
    }
    final dark = DiagramsService.layOut(
      'classDiagram\n  Harbour "1" --> "9" Vessel',
      dark: true,
    ).ops.where((op) => op.kind == DiagramOpKind.text);
    // As any other word of the diagram, not black on the dark page.
    expect(dark.map((op) => op.fill).toSet(), hasLength(1));
  });

  test('a scene larger than any host draws is refused as too large', () async {
    final diagrams = DiagramsService();
    final chain = [
      for (var i = 0; i < 200; i++)
        '  n$i[Buoy $i] --> n${i + 1}[Buoy ${i + 1}]',
    ].join('\n');
    await expectLater(
      diagrams.render(DiagramQuery(code: 'graph TD\n$chain')),
      throwsA(_refused(ConduitErrorCodes.invalidParams, 'tooLarge')),
    );
  });

  test(
    'a scene with a number that is not finite is refused, not sent',
    () async {
      final diagrams = DiagramsService();
      final digits = '9' * 400;
      await expectLater(
        diagrams.render(
          DiagramQuery(
            code:
                'quadrantChart\n  x-axis Low --> High\n  y-axis Slow --> Fast\n'
                '  Dock: [0.5, 0.5] stroke-width: ${digits}px',
          ),
        ),
        throwsA(_refused(ConduitErrorCodes.invalidParams, 'syntax')),
      );
    },
  );

  test('source the engine cannot read is refused as a syntax error, and a '
      'kind it does not draw as unsupported', () async {
    final diagrams = DiagramsService();
    await expectLater(
      diagrams.render(const DiagramQuery(code: 'graph TD\n  A --> (((')),
      throwsA(_refused(ConduitErrorCodes.invalidParams, 'syntax')),
    );
    await expectLater(
      diagrams.render(const DiagramQuery(code: 'a tide table, not a diagram')),
      throwsA(
        isA<RpcError>().having(
          (e) => e.args['reason'],
          'reason',
          isIn(<String>['syntax', 'unsupported']),
        ),
      ),
    );
  });

  test('too long a source is refused before anything is laid out', () async {
    var laidOut = 0;
    final diagrams = DiagramsService(
      layout: (query) async {
        laidOut++;
        return _scene;
      },
    );
    await expectLater(
      diagrams.render(
        DiagramQuery(
          code: 'pie\n${'"s" : 1\n' * DiagramsService.maxCodeLength}',
        ),
      ),
      throwsA(_refused(ConduitErrorCodes.invalidParams, 'tooLarge')),
    );
    expect(laidOut, 0);
  });

  test('a diagram with too many things to draw is refused', () {
    // A crowded pie draws at least two things a slice: its wedge and its
    // legend.
    final slices = [
      for (var i = 0; i < DiagramsService.maxOps ~/ 2 + 50; i++) '"s$i" : 1',
    ].join('\n');
    final code = 'pie\n$slices';
    expect(code.length, lessThan(DiagramsService.maxCodeLength));
    expect(
      () => DiagramsService.layOut(code, dark: false),
      throwsA(_refused(ConduitErrorCodes.invalidParams, 'tooLarge')),
    );
  });

  test('a layout that does not finish in time is refused as a timeout', () {
    fakeAsync((async) {
      final never = Completer<DiagramSceneDto>();
      final diagrams = DiagramsService(
        limit: const Duration(seconds: 3),
        layout: (query) => never.future,
      );
      Object? failure;
      diagrams
          .render(const DiagramQuery(code: 'graph TD; Dock --> Ferry'))
          .then<void>(
            (_) {},
            onError: (Object error) {
              failure = error;
            },
          );
      async.elapse(const Duration(seconds: 2));
      expect(failure, isNull);
      async.elapse(const Duration(seconds: 1));
      expect(failure, _refused(ConduitErrorCodes.timeout));
    });
  });

  test('at most two lay out at once; the next waits for one to end', () async {
    final started = <String>[];
    final begun = {
      for (final code in ['one', 'two', 'three']) code: Completer<void>(),
    };
    final ends = {
      for (final code in ['one', 'two', 'three'])
        code: Completer<DiagramSceneDto>(),
    };
    final diagrams = DiagramsService(
      layout: (query) {
        started.add(query.code);
        begun[query.code]!.complete();
        return ends[query.code]!.future;
      },
    );
    final first = diagrams.render(const DiagramQuery(code: 'one'));
    final second = diagrams.render(const DiagramQuery(code: 'two'));
    final third = diagrams.render(const DiagramQuery(code: 'three'));
    await begun['two']!.future;
    expect(started, ['one', 'two']);
    ends['one']!.complete(_scene);
    await first;
    await begun['three']!.future;
    expect(started, ['one', 'two', 'three']);
    ends['two']!.complete(_scene);
    ends['three']!.complete(_scene);
    await Future.wait([second, third]);
  });

  test(
    'a diagram asked for again in the same theme is not laid out again',
    () async {
      final asked = <DiagramQuery>[];
      final diagrams = DiagramsService(
        layout: (query) async {
          asked.add(query);
          return _scene;
        },
      );
      await diagrams.render(const DiagramQuery(code: 'graph TD; Dock'));
      await diagrams.render(const DiagramQuery(code: 'graph TD; Dock'));
      await diagrams.render(
        const DiagramQuery(code: 'graph TD; Dock', dark: true),
      );
      expect(asked, const [
        DiagramQuery(code: 'graph TD; Dock'),
        DiagramQuery(code: 'graph TD; Dock', dark: true),
      ]);
    },
  );
}
