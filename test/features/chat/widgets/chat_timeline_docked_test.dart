// A card that docks at the message field lies over the page.
import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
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
    double card = 0,
    double box = _box,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatTimelineViewport(
            controller: list,
            ownerGeneration: 1,
            messageIds: [for (var i = 0; i < 12; i++) 'message-$i'],
            restsAtEnd: !follows,
            topContentInset: 60,
            bottomPadding: box + card,
            dockedHeight: card,
            horizontalPadding: 16,
            cacheExtent: 1200,
            physics: const AlwaysScrollableScrollPhysics(),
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
            rowBuilder: (_, index) => index < 11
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
      Future<double> open(WidgetTester tester, {double card = 0}) async {
        tester.view
          ..physicalSize = const Size(411, 914)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await show(tester, follows: follows, card: card);
        return top(tester);
      }

      testWidgets('stays as a card comes and goes', (tester) async {
        final before = await open(tester);
        check(before).equals(914 - _box - 200);
        for (final card in [_card, 0.0, 120.0, _card, 40.0, 0.0]) {
          await show(tester, follows: follows, card: card);
          check(because: '$card', top(tester)).equals(before);
        }
        check(list.liveDistanceFromLatest).equals(0);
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

      testWidgets('moves with the message field', (tester) async {
        final before = await open(tester);
        await show(tester, follows: follows, box: _box + 60);
        check(top(tester)).equals(before - 60);
        await show(tester, follows: follows);
        check(top(tester)).equals(before);
      });
    });
  }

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
