@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/diagrams_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:mermaid_core/mermaid_core.dart' as mermaid;
import 'package:test/test.dart';

Matcher _refused(String code, [String? reason]) => isA<RpcError>()
    .having((e) => e.code, 'code', code)
    .having((e) => e.args['reason'], 'reason', reason);

const _scene = DiagramSceneDto(width: 1, height: 1);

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
    final title = scene.ops.singleWhere((op) => op.text == words);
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
