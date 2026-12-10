import 'package:conduit/platform/screen_dump.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/screen_check.dart';

void main() {
  testWidgets('a dump of the screen is what the screen check judges', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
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
    expect(send['kind'], 'control');
    expect((send['frame']! as Map)['w'], 30);

    expect(
      [for (final f in judgeScreen(dump)) '${f.rule} ${f.name}'],
      ['contrast Plums', 'small-target Send'],
    );
    semantics.dispose();
  });
}
