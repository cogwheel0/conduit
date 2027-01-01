// A card that docks at the message field lies over the page.
import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/chat/widgets/docked_by_itself.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _box = 80.0;
const _card = 300.0;

void main() {
  late ValueNotifier<double> answer;
  late ChatTimelineViewportController list;

  Future<void> show(
    WidgetTester tester, {
    required bool follows,
    bool? atEnd,
    double card = 0,
    double box = _box,
    int rows = 12,
    String center = 'message-70',
    ScrollPhysics physics = const AlwaysScrollableScrollPhysics(),
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatTimelineViewport(
            controller: list,
            ownerGeneration: 1,
            messageIds: [
              for (var i = 0; i < rows; i++) i == 70 ? center : 'message-$i',
            ],
            restsAtEnd: atEnd ?? !follows,
            topContentInset: 60,
            bottomPadding: box + card,
            dockedHeight: card,
            horizontalPadding: 16,
            cacheExtent: 1200,
            physics: physics,
            pinnedUserMessageId: null,
            maintainVisibleAnchor: !follows,
            followLatest: follows,
            pinAutomatic: false,
            hideUntilSettled: false,
            onPointerDown: () {},
            onUserDragStart: () {},
            onUserDragEnd: () {},
            onMetricsChanged: (_) {},
            onPinEndSpaceChanged: (_) {},
            onTrailingRefresh: () async {},
            onNativeScrollToTop: () async {},
            rowBuilder: (_, index) => index < rows - 1
                ? SizedBox(height: 200, child: Text('message $index'))
                : ValueListenableBuilder(
                    valueListenable: answer,
                    builder: (_, height, _) => SizedBox(
                      height: height,
                      child: const Align(
                        alignment: Alignment.topLeft,
                        child: Text('the answer'),
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  double top(WidgetTester tester) => tester.getTopLeft(find.text('the answer')).dy;

  setUp(() {
    answer = ValueNotifier(200);
    list = ChatTimelineViewportController();
  });

  for (final follows in [true, false]) {
    group(follows ? 'a page that goes along' : 'a page at rest', () {
      Future<double> open(
        WidgetTester tester, {
        double card = 0,
        int rows = 12,
      }) async {
        tester.view
          ..physicalSize = const Size(411, 914)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await show(tester, follows: follows, card: card, rows: rows);
        return top(tester);
      }

      testWidgets('stays as a card comes and goes', (tester) async {
        final before = await open(tester);
        check(before).equals(914 - _box - 200);
        for (final card in [_card, 0.0, 120.0, _card, 40.0, 0.0]) {
          await show(tester, follows: follows, card: card);
          check(because: '$card', top(tester)).equals(before);
          check(because: '$card', list.liveDistanceFromLatest).equals(0);
        }
      });

      testWidgets('stays as a card goes that was there from the start, and the '
          'answer fills its room', (tester) async {
        final before = await open(tester, card: _card);
        await show(tester, follows: follows);
        check(top(tester)).equals(before);

        answer.value += _card;
        await tester.pumpAndSettle();
        check(top(tester)).equals(before);

        answer.value += 50;
        await tester.pumpAndSettle();
        check(top(tester)).equals(follows ? before - 50 : before);
      });

      // A page that goes along stops doing so with a drag: the chat page does it.
      if (!follows) {
        for (final up in [30.0, 400.0]) {
          testWidgets('is $up points from its end with a card and without', (
            tester,
          ) async {
            await open(tester);
            await tester.timedDrag(
              find.byType(ChatTimelineViewport),
              Offset(0, up),
              const Duration(seconds: 1),
            );
            await tester.pumpAndSettle();
            final before = tester.getTopLeft(find.text('message 9')).dy;
            final away = list.liveDistanceFromLatest!;
            check(away).isGreaterThan(5);
            for (final card in [_card, 120.0, 0.0]) {
              await show(tester, follows: follows, card: card);
              check(because: '$card', list.liveDistanceFromLatest!)
                  .isCloseTo(away, .5);
              check(because: '$card', tester.getTopLeft(find.text('message 9')).dy)
                  .equals(before);
            }
          });
        }

        testWidgets('closes the room with the next scroll', (tester) async {
        final before = await open(tester, card: _card);
        await show(tester, follows: follows);
        final finger = await tester.startGesture(const Offset(200, 300));
        for (var step = 0; step < 12; step++) {
          await finger.moveBy(const Offset(0, 35));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await tester.pump(const Duration(milliseconds: 400));
        await finger.up();
        await tester.pumpAndSettle();
        final up = top(tester);
        check(up).isGreaterThan(before + _card);
        await tester.fling(
          find.byType(ChatTimelineViewport),
          const Offset(0, -600),
          4000,
        );
        await tester.pumpAndSettle();
        check(top(tester)).equals(914 - _box - 200);
      });
      }

      for (final together in [true, false]) {
        testWidgets('is where it was once the keyboard goes with the card'
            '${together ? '' : ', and after it'}', (tester) async {
          final before = await open(tester);
          await show(tester, follows: follows, card: _card);
          tester.view.viewInsets = const FakeViewPadding(bottom: 320);
          await tester.pumpAndSettle();
          check(top(tester)).equals(before - 320);
          if (together) tester.view.resetViewInsets();
          await show(tester, follows: follows);
          tester.view.resetViewInsets();
          await tester.pumpAndSettle();
          check(top(tester)).equals(before);
        });
      }

      testWidgets('moves with the message field as a card goes', (tester) async {
        final before = await open(tester, card: _card);
        await show(tester, follows: follows, box: _box + 60);
        check(top(tester)).equals(before - 60);
      });

      for (final by in [60.0, -60.0]) {
        testWidgets('moves with the field where a card takes ${by < 0 ? 'the room '
                  'it leaves' : 'less by as much'}', (tester) async {
          final before = await open(tester);
          await show(tester, follows: follows, card: _card, box: _box);
          await show(
            tester,
            follows: follows,
            card: _card - by,
            box: _box + by,
          );
          check(top(tester)).equals(before - by);
        });
      }

      testWidgets('stays as a card goes while the row it is counted from gets its '
          'id', (tester) async {
        final before = await open(tester, rows: 120);
        await show(tester, follows: follows, card: _card, rows: 120);
        await show(tester, follows: follows, rows: 120, center: 'server-70');
        check(top(tester)).isCloseTo(before, .5);
      });

      testWidgets('moves with the message field', (tester) async {
        final before = await open(tester);
        await show(tester, follows: follows, box: _box + 60);
        check(top(tester)).equals(before - 60);
        await show(tester, follows: follows);
        check(top(tester)).equals(before);
      });
    });
  }

  for (final follows in [true, false]) {
    for (final goes in [true, false]) {
      testWidgets('a page ${follows ? 'that goes along' : 'at rest'} stays as the '
          'row it is counted from gets its id, ${goes ? 'after a card went' : 'under '
                    'a card'}', (tester) async {
        tester.view
          ..physicalSize = const Size(411, 914)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        for (final card in goes ? [_card, 0.0] : [0.0, _card]) {
          await show(tester, follows: follows, card: card, rows: 120);
        }
        final before = top(tester);
        await show(
          tester,
          follows: follows,
          card: goes ? 0 : _card,
          rows: 120,
          center: 'server-70',
        );
        check(top(tester)).isCloseTo(before, .5);

        if (!goes) return;
        // The room it left is still what the answer fills.
        answer.value += 100;
        await tester.pumpAndSettle();
        check(top(tester)).isCloseTo(before, .5);
      });
    }
  }

  testWidgets('a card that gets smaller as the field grows by as much is told', (
    tester,
  ) async {
    var told = 0;
    final heights = DockedHeights(onChanged: () => told++);
    Future<void> show(double card, double field) => tester.pumpWidget(
      DockedHeightsScope(
        heights: heights,
        child: Column(
          children: [
            DockedByItself(child: SizedBox(height: card)),
            SizedBox(height: field),
          ],
        ),
      ),
    );
    await show(100, 80);
    check(told).equals(1);
    await show(60, 120);
    check(heights.total).equals(60);
    check(told).equals(2);
    await show(60, 120);
    check(told).equals(2);
  });

  // The way up is longer than what is built: the way back has another row to count
  // from.
  for (final up in [120.0, 3000.0]) {
    for (final animated in [true, false]) {
      testWidgets('${animated ? 'the way' : 'the jump'} to the end from $up points '
          'up ends at the last words after a card went', (tester) async {
        tester.view
          ..physicalSize = const Size(411, 914)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await show(tester, follows: false, card: _card, rows: 120);
        await show(tester, follows: false, rows: 120);
        for (var left = up; left > 0; left -= 600) {
          await tester.timedDrag(
            find.byType(ChatTimelineViewport),
            Offset(0, left.clamp(0, 600)),
            const Duration(milliseconds: 300),
          );
          await tester.pumpAndSettle();
        }
        if (animated) {
          final way = list.animateToLatest(
            duration: const Duration(milliseconds: 300),
          );
          await tester.pumpAndSettle();
          await way;
        } else {
          list.jumpToLatest();
          await tester.pumpAndSettle();
        }
        check(top(tester)).isCloseTo(914 - _box - 200, .5);
        check(list.liveDistanceFromLatest).isCloseTo(0, .5);
        await tester.drag(
          find.byType(ChatTimelineViewport),
          const Offset(0, -200),
        );
        await tester.pumpAndSettle();
        check(top(tester)).isCloseTo(914 - _box - 200, .5);
      });
    }
  }

  for (final (what, others, over, stays) in [
    ('is held as the answer below gets shorter', 0, null, true),
    ('is not held any more once nothing was to get shorter', 0, 0, false),
    ('is held though a later one was given up', 1, 1, true),
    ('is held though an earlier one was given up', 1, 0, true),
  ]) {
    testWidgets('a place above an answer that is asked for again $what', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(411, 914)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      answer.value = 500;
      await show(tester, follows: false, atEnd: false);
      final before = top(tester);
      final holds = [
        for (var i = 0; i <= others; i++) list.holdPlaceAbove('message-11'),
      ];
      if (over != null) {
        // The second time says nothing of another one.
        holds[over]();
        holds[over]();
        await tester.pump();
      }
      answer.value = 200;
      await tester.pumpAndSettle();
      check(top(tester)).equals(stays ? before : 914 - _box - 200);
      for (final held in holds) {
        held();
      }
      await tester.pumpAndSettle();
      check(top(tester)).equals(stays ? before : 914 - _box - 200);
    });
  }

  testWidgets('a place held and let go of again leaves the room that another has', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(411, 914)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    answer.value = 500;
    await show(tester, follows: false, atEnd: false);
    final before = top(tester);
    final held = list.holdPlaceAbove('message-11');
    answer.value = 200;
    await tester.pumpAndSettle();
    check(top(tester)).equals(before);
    list.holdPlaceAbove('message-11')();
    await tester.pumpAndSettle();
    answer.value = 210;
    await tester.pumpAndSettle();
    check(top(tester)).equals(before);
    held();
    await tester.pumpAndSettle();
    check(top(tester)).equals(before);
  });

  testWidgets('the room under a chat gets no larger by pulling at it', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(411, 914)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const physics = AlwaysScrollableScrollPhysics(
      parent: BouncingScrollPhysics(),
    );
    await show(tester, follows: false, card: _card, physics: physics);
    await show(tester, follows: false, physics: physics);
    final before = top(tester);
    for (var pull = 0; pull < 3; pull++) {
      await tester.timedDrag(
        find.byType(ChatTimelineViewport),
        const Offset(0, -250),
        const Duration(milliseconds: 300),
      );
      await tester.pumpAndSettle();
      check(top(tester)).isCloseTo(before, .5);
    }
  });

  testWidgets('a second way to the end that overtakes the first ends there', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(411, 914)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await show(tester, follows: false, card: _card);
    await show(tester, follows: false);
    await tester.timedDrag(
      find.byType(ChatTimelineViewport),
      const Offset(0, 120),
      const Duration(milliseconds: 300),
    );
    await tester.pumpAndSettle();
    const duration = Duration(milliseconds: 300);
    final tops = <double>[top(tester)];
    list.animateToLatest(duration: duration).ignore();
    for (var i = 0; i < 40; i++) {
      if (i == 4) list.animateToLatest(duration: duration).ignore();
      await tester.pump(const Duration(milliseconds: 16));
      tops.add(top(tester));
    }
    await tester.pumpAndSettle();
    check(top(tester)).isCloseTo(914 - _box - 200, .5);
    // It never turns back into the blank room.
    for (final (i, now) in tops.indexed.skip(1)) {
      check(because: 'frame $i', now).isGreaterOrEqual(tops[i - 1] - .5);
    }
  });

  testWidgets('an answer that goes on under a card comes out above it', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(411, 914)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await show(tester, follows: true);
    final before = top(tester);
    await show(tester, follows: true, card: _card);
    answer.value += 100;
    await tester.pumpAndSettle();
    check(top(tester)).equals(before - 200);
    answer.value += 300;
    await tester.pumpAndSettle();
    check(top(tester)).equals(914 - _box - _card - 600);
  });
}
