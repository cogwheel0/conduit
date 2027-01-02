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
    double above = 0,
  }) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final header = [
      title,
      const Text('What is set here goes along with every chat in this folder.'),
      SizedBox(height: above),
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
                  ? DraggableScrollableSheet(
                      initialChildSize: 0.8,
                      minChildSize: 0.4,
                      maxChildSize: 0.95,
                      builder: (_, controller) => SheetColumn.draggable(
                        controller: controller,
                        header: header,
                        body: list,
                        footer: footer,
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
    testWidgets('at a large text size a ${draggable ? 'dragged' : 'fixed'} '
        'sheet holds a heading higher than itself from its first frame', (
      tester,
    ) async {
      await show(
        tester,
        scale: 3.1,
        size: const Size(402, 874),
        draggable: draggable,
        above: 840,
      );
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(
        find.text(last.data!),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('what a drag moves in a ${draggable ? 'dragged' : 'fixed'} '
        'sheet stays the same as the phone is turned', (tester) async {
      // Lower than the list, in any font.
      const size = Size(402, 640);
      await show(tester, scale: 1.5, size: size, draggable: draggable);
      bool listScrolls() =>
          tester
                  .widget<SingleChildScrollView>(
                    find.byKey(SheetColumn.scrollKey),
                  )
                  .physics
              is NeverScrollableScrollPhysics;
      expect(listScrolls(), isTrue);
      final drag = await tester.startGesture(
        tester.getCenter(find.byType(ListView)),
      );
      await drag.moveBy(const Offset(0, -30));
      await drag.moveBy(const Offset(0, -30));
      tester.view.physicalSize = const Size(440, 640);
      await tester.pump();
      expect(listScrolls(), isTrue, reason: 'turned');
      await drag.up();
      await tester.pumpAndSettle();
      expect(listScrolls(), isTrue);
      expect(tester.takeException(), isNull);
    });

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
            // On what scrolls: a title held in place moves nothing.
            final scrolls = find.byType(Scrollable);
            final held =
                tester
                        .widget<SingleChildScrollView>(
                          find.byKey(SheetColumn.scrollKey),
                        )
                        .physics
                    is NeverScrollableScrollPhysics;
            final area = tester.getRect(held ? scrolls.last : scrolls.first);
            final from = Offset(
              area.center.dx,
              (math.max(area.top, 0) + math.min(area.bottom, bottom) - dy) / 2,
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

  testWidgets('a sheet follows one finger down past where its title has to '
      'move and up again, and changes what scrolls only after it', (
    tester,
  ) async {
    await show(tester, scale: 1, size: const Size(874, 402), draggable: true);
    // Opens 117 high and goes down to 59. Its title and button take 60, and it
    // scrolls as one from 104 down.
    tester.view.viewInsets = const FakeViewPadding(bottom: 255);
    await tester.pumpAndSettle();
    double top() => tester.getTopLeft(find.byType(SheetColumn)).dy;
    bool held() =>
        tester
                .widget<SingleChildScrollView>(
                  find.byKey(SheetColumn.scrollKey),
                )
                .physics
            is NeverScrollableScrollPhysics;
    expect(held(), isTrue);
    final start = top();
    Future<void> follow(List<double> moves, {required bool heldBy}) async {
      final finger = await tester.startGesture(
        // On the list's first rows, above the button and the keyboard.
        Offset(437, math.min(top() + 50, 402 - 255 - 5)),
      );
      await finger.moveBy(Offset(0, 20 * moves.first.sign));
      await tester.pump();
      var at = top();
      for (final move in moves) {
        await finger.moveBy(Offset(0, move));
        await tester.pump();
        expect(top(), moreOrLessEquals(at += move), reason: '$moves');
        expect(held(), heldBy);
        expect(tester.takeException(), isNull);
      }
      await finger.up();
      await tester.pumpAndSettle();
    }

    await follow([10, 10, 10, 8], heldBy: true);
    expect(held(), isFalse);
    await follow([-10, -10, -10], heldBy: false);
    expect(top(), lessThan(start + 15));
    expect(held(), isTrue);
  });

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
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(offsets(), [100, 0]);
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(offsets(), [0, 100]);
  });

  testWidgets('where all three scroll, a body that would fill its room is as '
      'high as what it holds', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(402, 80);
    addTearDown(tester.view.reset);
    for (final draggable in [false, true]) {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      Widget body(ScrollController _) => const Center(
        child: SizedBox.square(key: Key('wheel'), dimension: 30),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: draggable
                ? SheetColumn.draggable(
                    key: UniqueKey(),
                    controller: controller,
                    header: const [title],
                    body: body,
                    footer: const [button],
                  )
                : SheetColumn(
                    key: UniqueKey(),
                    header: const [title],
                    body: body,
                    footer: const [button],
                  ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final wheel = tester.getRect(find.byKey(const Key('wheel')));
      expect(wheel.top, tester.getRect(find.text(title.data!)).bottom);
      expect(tester.getRect(find.text(button.data!)).top, wheel.bottom);
    }
  });
}
