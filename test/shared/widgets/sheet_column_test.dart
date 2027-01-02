import 'dart:math' as math;

import 'package:conduit/shared/widgets/sheet_column.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  const title = Text('Settings of a folder');
  const button = Text('Save');
  const first = Text('Row 0');
  const last = Text('Row 11');

  /// A sheet as the folder's settings are, or one that isn't dragged.
  Future<void> show(
    WidgetTester tester, {
    required double scale,
    required Size size,
    required bool draggable,
  }) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    const header = [
      title,
      Text('What is set here goes along with every chat in this folder.'),
    ];
    const footer = [button];
    Widget list(ScrollController controller) => ListView(
      controller: controller,
      shrinkWrap: true,
      children: [
        for (var i = 0; i < 12; i++)
          SizedBox(height: 60, child: Text('Row $i')),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            resizeToAvoidBottomInset: false,
            body: Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: draggable
                  ? LayoutBuilder(
                      builder: (_, room) => DraggableScrollableSheet(
                        initialChildSize: 0.8,
                        minChildSize: 0.4,
                        maxChildSize: 0.95,
                        builder: (_, controller) => SheetColumn.draggable(
                          controller: controller,
                          leastHeight: room.maxHeight * 0.4,
                          header: header,
                          body: list,
                          footer: footer,
                        ),
                      ),
                    )
                  : SheetColumn(header: header, body: list, footer: footer),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final draggable in [true, false]) {
    for (final scale in [1.0, 2.0, 3.1]) {
      for (final (size, keyboard) in [
        (const Size(402, 874), 336.0),
        (const Size(874, 402), 200.0),
      ]) {
        testWidgets('${draggable ? 'a dragged' : 'a fixed'} sheet reaches all '
            'of it, up and down again, at $scale in ${size.width} x '
            '${size.height}, with the keyboard and without', (tester) async {
          await show(tester, scale: scale, size: size, draggable: draggable);
          var bottom = size.height;
          Future<void> swipe(double dy, {double speed = 0}) async {
            final sheet = tester.getRect(find.byType(SheetColumn));
            // Under the title, which moves nothing while it is held in place.
            final from = Offset(
              sheet.center.dx,
              (math.max(sheet.top, 0) + 3 * bottom) / 4 - dy / 2,
            );
            await (speed == 0
                ? tester.dragFrom(from, Offset(0, dy), touchSlopY: 0)
                : tester.flingFrom(from, Offset(0, dy), speed));
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
          }

          Future<void> swipeUntilSeen(Text text, double dy) async {
            final finder = find.text(text.data!).hitTestable();
            for (var i = 0; i < 60 && finder.evaluate().isEmpty; i++) {
              await swipe(dy);
            }
            expect(finder, findsOneWidget, reason: '${text.data} by $dy');
          }

          // The list may have scrolled, or the sheet.
          Future<void> swipeToTop() async {
            List<double> places() => [
              tester.getTopLeft(find.byType(SheetColumn)).dy,
              for (final scrollable in tester.stateList<ScrollableState>(
                find.byType(Scrollable),
              ))
                scrollable.position.pixels,
            ];
            for (var i = 0; i < 60; i++) {
              final before = places();
              await swipe(30);
              if (listEquals(places(), before)) return;
            }
            fail('The sheet has no top.');
          }

          for (final raised in [0.0, keyboard, 0.0]) {
            // It comes and goes while the sheet is scrolled to its end.
            tester.view.viewInsets = FakeViewPadding(bottom: raised);
            bottom = size.height - raised;
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            await swipeToTop();
            await swipeUntilSeen(title, 30);
            await swipeUntilSeen(first, -30);
            for (final part in [last, button]) {
              await swipeUntilSeen(part, -30);
            }
            for (var i = 0; i < 4; i++) {
              await swipe(-60, speed: 1200);
            }
            await swipeUntilSeen(button, -30);
            await swipe(60, speed: 1200);
            await swipe(60, speed: 300);
            await swipeToTop();
            await swipeUntilSeen(title, 30);
            await swipeUntilSeen(first, -30);
            await swipeUntilSeen(last, -30);
          }
        });
      }
    }
  }

  testWidgets('what scrolls takes over how far it was scrolled', (
    tester,
  ) async {
    await show(tester, scale: 1, size: const Size(874, 402), draggable: false);
    List<double> offsets() => [
      for (final scrollable in tester.stateList<ScrollableState>(
        find.byType(Scrollable),
      ))
        scrollable.position.pixels,
    ];
    await tester.drag(find.text('Row 2'), const Offset(0, -100), touchSlopY: 0);
    await tester.pumpAndSettle();
    expect(offsets(), [0, 100]);
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.pumpAndSettle();
    expect(offsets(), [100, 0]);
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(offsets(), [0, 100]);
  });
}
