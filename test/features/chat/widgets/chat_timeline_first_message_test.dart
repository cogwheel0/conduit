// The list hides itself until it has found its place. A chat's first message,
// just sent, is not kept from the screen by that where it already stands in it.
import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/chat/widgets/painted_when.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  // The question's height; whether the turn, its answer's running footer and all,
  // fits above the composer.
  for (final (what, question, fits) in [
    ('that fits', 52.0, true),
    ('whose footer alone does not fit', 400.0, false),
    ('taller than the screen', 1500.0, false),
  ]) {
    testWidgets('a first turn $what is '
        '${fits ? 'painted from its first frame' : 'not painted before it is '
                  'in its place'}, and never moves where it is seen', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(400, 600)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final controller = ChatTimelineViewportController();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatTimelineViewport(
              controller: controller,
              ownerGeneration: 1,
              messageIds: const ['user', 'assistant'],
              pinnedUserMessageId: 'user',
              pinAutomatic: true,
              liveFooter: const SizedBox(height: 40, child: Text('footer')),
              topContentInset: 32,
              bottomPadding: 80,
              horizontalPadding: 16,
              cacheExtent: 600,
              physics: const AlwaysScrollableScrollPhysics(),
              maintainVisibleAnchor: false,
              followLatest: true,
              onPointerDown: () {},
              onUserDragStart: () {},
              onUserDragEnd: () {},
              onMetricsChanged: (_) {},
              onPinEndSpaceChanged: (_) {},
              onTrailingRefresh: () async {},
              onNativeScrollToTop: () async {},
              rowBuilder: (context, index) => SizedBox(
                height: index == 0 ? question : 52,
                child: Text('row $index'),
              ),
            ),
          ),
        ),
      );
      bool painted() {
        final question = find.text('row 0', skipOffstage: false).evaluate();
        return question.isNotEmpty && isPainted(question.single.renderObject!);
      }

      check(because: 'the first frame', painted()).equals(fits);
      double? seenAt;
      for (var frame = 1; frame <= 12; frame++) {
        final top = controller.rowRect('user')?.top;
        if (painted())
          check(because: 'frame $frame', top).equals(seenAt ??= top);
        await tester.pump(const Duration(milliseconds: 16));
      }
      check(seenAt).isNotNull();
    });
  }
}
