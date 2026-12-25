import 'package:conduit/platform/screen_dump.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/screen_check.dart';

void main() {
  testWidgets('a dump of the screen is what the screen check judges', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final focus = FocusNode();
    final secret = FocusNode();
    addTearDown(focus.dispose);
    addTearDown(secret.dispose);
    EditableText field(String words, FocusNode node, {bool obscure = false}) =>
        EditableText(
          controller: TextEditingController(text: words),
          focusNode: node,
          obscureText: obscure,
          style: const TextStyle(color: Color(0xFFBBBBBB), fontSize: 15),
          cursorColor: const Color(0xFF000000),
          backgroundCursorColor: const Color(0xFF888888),
        );
    Widget button(String? label, {String? hint}) => Semantics(
      button: true,
      label: label,
      hint: hint,
      child: GestureDetector(
        onTap: () {},
        child: const SizedBox(width: 48, height: 48),
      ),
    );
    try {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: ColoredBox(
            color: const Color(0xFFFFFFFF),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Plums',
                    style: TextStyle(color: Color(0xFFAAAAAA), fontSize: 17),
                  ),
                  Semantics(
                    button: true,
                    label: 'Send',
                    child: GestureDetector(
                      onTap: () {},
                      child: const SizedBox(width: 30, height: 30),
                    ),
                  ),
                  SizedBox(width: 200, child: field('Quinces', focus)),
                  SizedBox(
                    width: 200,
                    child: field('invented-secret', secret, obscure: true),
                  ),
                  IndexedStack(
                    index: 0,
                    children: [
                      const SizedBox(width: 48, height: 48),
                      const Text(
                        'Figs',
                        style: TextStyle(color: Color(0xFFAAAAAA)),
                      ),
                    ],
                  ),
                  const Visibility(
                    visible: false,
                    maintainState: true,
                    maintainAnimation: true,
                    maintainSize: true,
                    child: Text(
                      'Dates',
                      style: TextStyle(color: Color(0xFFAAAAAA)),
                    ),
                  ),
                  Offstage(
                    child: Semantics(
                      button: true,
                      label: 'Gone',
                      child: GestureDetector(
                        onTap: () {},
                        child: const SizedBox(width: 48, height: 48),
                      ),
                    ),
                  ),
                  button(null, hint: 'Opens a menu'),
                  Opacity(
                    opacity: 0,
                    alwaysIncludeSemantics: true,
                    child: button('Ghost'),
                  ),
                  Opacity(opacity: 0, child: button('Faded')),
                  // A white box clipped to its left half, on black.
                  SizedBox(
                    width: 100,
                    height: 20,
                    child: ColoredBox(
                      color: const Color(0xFF000000),
                      child: Stack(
                        children: [
                          const ClipRect(
                            child: Align(
                              alignment: Alignment.centerLeft,
                              widthFactor: 0.5,
                              child: SizedBox(
                                width: 100,
                                height: 20,
                                child: ColoredBox(color: Color(0xFFFFFFFF)),
                              ),
                            ),
                          ),
                          const Positioned(
                            right: 0,
                            child: Text(
                              'Limes',
                              style: TextStyle(color: Color(0xFFFFFFFF)),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // Cut to its left half for good: no scrolling brings the rest.
                  ClipRect(
                    child: Align(
                      widthFactor: 0.5,
                      heightFactor: 1,
                      child: button('Kiwis'),
                    ),
                  ),
                  // Rows 48 tall in a list 110 tall: the third shows its top.
                  SizedBox(
                    width: 200,
                    height: 110,
                    child: ListView(
                      children: [
                        for (final name in ['Row 1', 'Row 2', 'Row 3'])
                          button(name),
                      ],
                    ),
                  ),
                  const DecoratedBox(
                    decoration: ShapeDecoration(
                      color: Color(0xFF222222),
                      shape: RoundedRectangleBorder(),
                    ),
                    child: Text(
                      'Pears',
                      style: TextStyle(color: Color(0xFFFFFFFF), fontSize: 17),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      final dump = buildScreenDump();
      final nodes = (dump['nodes']! as List).cast<Map<String, Object?>>();
      final text = nodes.singleWhere((n) => n['text'] == 'Plums');
      expect(text['fg'], '#AAAAAAFF');
      expect(text['bg'], '#FFFFFFFF');
      final send = nodes.singleWhere(
        (n) => (n['a11y'] as Map?)?['label'] == 'Send',
      );
      // A shaped card's own colour is what its text is drawn on.
      expect(nodes.singleWhere((n) => n['text'] == 'Pears')['bg'], '#222222FF');
      expect(send['kind'], 'control');
      expect((send['frame']! as Map)['w'], 30);
      final typed = nodes.singleWhere((n) => n['text'] == 'Quinces');
      expect(typed['fg'], '#BBBBBBFF');
      expect(typed['fontSize'], 15);
      expect(nodes.where((n) => n['text'] == '•' * 15), hasLength(1));
      expect(dump.toString(), isNot(contains('invented-secret')));
      expect(nodes.singleWhere((n) => n['text'] == 'Limes')['bg'], '#000000FF');
      expect(buildScreenDump(brightness: Brightness.dark)['scheme'], 'dark');
      final cut = nodes.singleWhere(
        (n) => (n['a11y'] as Map?)?['label'] == 'Row 3',
      );
      expect((cut['frame']! as Map)['h'], 14);
      expect((cut['hit']! as Map)['h'], 48);
      for (final unseen in ['Figs', 'Dates']) {
        expect(nodes.singleWhere((n) => n['text'] == unseen)['hidden'], isTrue);
      }

      expect(
        [for (final f in judgeScreen(dump)) '${f.rule} ${f.name}'],
        [
          'contrast Plums',
          'small-target Send',
          // What is typed, or hidden, never stands in for a field's name.
          'small-target textField#4',
          'unnamed textField#4',
          'contrast Quinces',
          'small-target textField#6',
          'unnamed textField#6',
          'contrast ${'•' * 15}',
          // Nor does a hint for a button's.
          'unnamed button#10',
          'small-target Kiwis',
          // Not drawn, and still in the semantics tree; "Faded" is in neither.
          'hidden-reachable Ghost',
        ],
      );
    } finally {
      semantics.dispose();
    }
  });
}
