// A long answer comes in above the screen with its first blocks and gets the
// rest over the next frames. What is on screen stays under the finger, and the
// answer's last line is the first one seen.
import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/shared/widgets/markdown/renderer/chunked_block_column.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _lines = 100;

/// An answer of [_lines] short paragraphs, as the markdown renderer builds a
/// settled one.
Widget _shortLines() => ChunkedBlockColumn(
  children: [
    for (var line = 1; line <= _lines; line++)
      SizedBox(height: 62, child: Text('line $line')),
  ],
);

Widget _below() => Column(
  children: [
    for (var part = 0; part < 20; part++)
      SizedBox(height: 200, child: Text('below $part')),
  ],
);

/// A chat of [before] short messages, the answer, and a long message.
Future<ScrollPosition> _openAtEnd(WidgetTester tester, int before) async {
  tester.view
    ..physicalSize = const Size(411, 914)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final ids = [for (var i = 0; i < before + 2; i++) 'message-$i'];
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ChatTimelineViewport(
          controller: ChatTimelineViewportController(),
          ownerGeneration: 1,
          messageIds: ids,
          topContentInset: 60,
          bottomPadding: 80,
          horizontalPadding: 16,
          cacheExtent: 1200,
          physics: const AlwaysScrollableScrollPhysics(),
          maintainVisibleAnchor: true,
          followLatest: false,
          pinAutomatic: false,
          hideUntilSettled: false,
          onPointerDown: () {},
          onUserDragStart: () {},
          onUserDragEnd: () {},
          onMetricsChanged: (_) {},
          onPinEndSpaceChanged: (_) {},
          onTrailingRefresh: () async {},
          onNativeScrollToTop: () async {},
          rowBuilder: (_, index) => index < before
              ? const SizedBox(height: 60)
              : index == before
              ? _shortLines()
              : _below(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  final position = tester
      .state<ScrollableState>(find.byType(Scrollable))
      .position;
  position.jumpTo(position.maxScrollExtent);
  await tester.pumpAndSettle();
  return position;
}

/// The texts on screen, from the top, with where each starts.
Map<String, double> _onScreen(WidgetTester tester) {
  final shown =
      [
          for (final element in find.byType(Text).evaluate())
            (
              text: (element.widget as Text).data!,
              rect: tester.getRect(find.byWidget(element.widget)),
            ),
        ].where((text) => text.rect.bottom > 0 && text.rect.top < 914).toList()
        ..sort((a, b) => a.rect.top.compareTo(b.rect.top));
  return {for (final text in shown) text.text: text.rect.top};
}

void main() {
  // Up to 50 messages the list grows down from the oldest one; in a longer
  // chat it grows up and down from one in between.
  for (final before in [1, 48, 49, 60]) {
    testWidgets('a finger keeps what it moves, $before messages before', (
      tester,
    ) async {
      final position = await _openAtEnd(tester, before);
      final finger = await tester.startGesture(const Offset(200, 300));
      await finger.moveBy(const Offset(0, 30));
      await tester.pump();

      var last = _onScreen(tester);
      while (!last.containsKey('line ${_lines - 5}')) {
        final offset = position.pixels;
        await finger.moveBy(const Offset(0, 25));
        await tester.pump();
        final now = _onScreen(tester);
        final kept = now.keys.where(last.containsKey);
        check(
          because: 'at $offset, ${last.keys} then ${now.keys}',
          kept,
        ).isNotEmpty();
        check(now[kept.first]! - last[kept.first]!).isCloseTo(25, 1);
        last = now;
      }
      await finger.up();
      await tester.pumpAndSettle();
    });
  }

  testWidgets('a fling passes from below into the last line and goes on', (
    tester,
  ) async {
    final position = await _openAtEnd(tester, 1);
    position.jumpTo(position.pixels - 1700);
    await tester.pump();
    await tester.fling(
      find.byType(ChatTimelineViewport),
      const Offset(0, 100),
      4000,
      warnIfMissed: false,
    );

    var last = _onScreen(tester);
    while (!last.containsKey('line ${_lines - 5}')) {
      await tester.pump(const Duration(milliseconds: 16));
      final now = _onScreen(tester);
      final kept = now.keys.where(last.containsKey);
      check(because: '${last.keys} then ${now.keys}', kept).isNotEmpty();
      final moved = now[kept.first]! - last[kept.first]!;
      check(moved).isGreaterThan(0);
      check(moved).isLessThan(70);
      last = now;
    }
    check(position.isScrollingNotifier.value).isTrue();
    await tester.pumpAndSettle();
  });
}
