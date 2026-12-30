// The list hides itself until it has found its place. A chat's first message,
// just sent, is not kept from the screen by that where it already stands in it.
import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  for (final fits in [true, false]) {
    testWidgets(
      fits
          ? 'is painted from its first frame, and stays where it is'
          : 'taller than the screen, is not painted before it is in its place',
      (tester) async {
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
                  height: index == 0 && !fits ? 1500 : 52,
                  child: Text('row $index'),
                ),
              ),
            ),
          ),
        );
        final transcript = tester.renderObject(
          find.byKey(const ValueKey<String>('sliver-transcript-visibility')),
        );
        if (!fits) {
          expect(transcript, paintsNothing);
          await tester.pumpAndSettle();
          expect(transcript, paints..paragraph());
          return;
        }
        final first = controller.rowRect('user')!.top;
        for (var frame = 1; frame <= 8; frame++) {
          expect(transcript, paints..paragraph(), reason: 'frame $frame');
          check(
            because: 'frame $frame',
            controller.rowRect('user')!.top,
          ).equals(first);
          await tester.pump(const Duration(milliseconds: 16));
        }
      },
    );
  }
}
