import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('row heights measured before a Bold Text switch are forgotten', (
    tester,
  ) async {
    final controller = ChatTimelineViewportController();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    });
    final ids = List<String>.generate(60, (index) => 'message-$index');
    // One row builder throughout, as in the app: a new one would forget the
    // heights by itself. Bold text wraps onto more lines.
    Widget row(BuildContext context, int index) => Builder(
      builder: (context) => SizedBox(
        height: MediaQuery.boldTextOf(context) ? 80 : 40,
        child: Text(ids[index]),
      ),
    );
    Widget host({required bool boldText}) => MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(boldText: boldText),
            child: ChatTimelineViewport(
              controller: controller,
              ownerGeneration: 1,
              messageIds: ids,
              topContentInset: 0,
              bottomPadding: 0,
              horizontalPadding: 16,
              cacheExtent: 200,
              physics: const AlwaysScrollableScrollPhysics(),
              maintainVisibleAnchor: false,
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
              rowBuilder: row,
            ),
          ),
        ),
      ),
    );

    await tester.pumpWidget(host(boldText: false));
    await tester.pumpAndSettle();
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable))
        .position;
    double totalExtent() =>
        position.maxScrollExtent -
        position.minScrollExtent +
        position.viewportDimension;
    // Measure every row once, in regular weight.
    for (
      var offset = position.maxScrollExtent;
      offset > position.minScrollExtent;
      offset -= 300
    ) {
      position.jumpTo(offset);
      await tester.pump();
    }
    check(totalExtent()).isCloseTo(60 * 40, 1);

    await tester.pumpWidget(host(boldText: true));
    await tester.pump();
    check(totalExtent()).isCloseTo(60 * 80, 1);
  });
}
