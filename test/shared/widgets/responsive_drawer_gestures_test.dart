import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show SelectedContent;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conduit/shared/widgets/markdown/streaming_markdown_widget.dart';
import 'package:conduit/features/navigation/widgets/responsive_drawer_layout.dart';
import 'package:conduit/shared/widgets/horizontal_gesture_ownership.dart';

import 'responsive_drawer_layout_test_support.dart';

void main() {
  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    for (final startX in [10.0, 190.0]) {
      for (final verticalDelta in [-80.0, 80.0]) {
        testWidgets(
          'opening drag locks chat scrolling at x=$startX, dy=$verticalDelta on ${platform.name}',
          (tester) async {
            await drawerTestWithTargetPlatform(platform, () async {
              final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
              final scroll = ScrollController(initialScrollOffset: 300);
              addTearDown(scroll.dispose);
              await tester.pumpWidget(
                drawerTestBuildHarness(
                  size: drawerTestMobileSize,
                  layoutKey: layoutKey,
                  edgeFraction: 1,
                  child: ListView.builder(
                    controller: scroll,
                    itemExtent: 60,
                    itemCount: 100,
                    itemBuilder: (_, index) => Text('Synthetic message $index'),
                  ),
                ),
              );
              final gesture = await tester.startGesture(Offset(startX, 400));
              for (final delta in [
                const Offset(28, 3),
                Offset(50, verticalDelta),
                Offset(50, verticalDelta / 2),
              ]) {
                await gesture.moveBy(delta);
                await tester.pump(const Duration(milliseconds: 16));
                expect(scroll.offset, 300);
              }
              await gesture.up();
              await tester.pumpAndSettle();
              expect(layoutKey.currentState!.isOpen, isTrue);
              expect(scroll.offset, 300);

              layoutKey.currentState!.close();
              await tester.pumpAndSettle();
              await tester.dragFrom(Offset(startX, 400), const Offset(0, -160));
              await tester.pumpAndSettle();
              expect(scroll.offset, greaterThan(300));
              expect(layoutKey.currentState!.isOpen, isFalse);
            });
          },
        );
      }
    }
  }

  testWidgets('drag settle open emits no sidebar haptic', (tester) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

    final calls = await drawerTestRecordPlatformCalls(() async {
      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
        ),
      );

      await tester.dragFrom(const Offset(10, 200), const Offset(260, 0));
      await tester.pumpAndSettle();
    });

    expect(layoutKey.currentState!.isOpen, isTrue);
    expect(drawerTestSettleHapticCalls(calls), isEmpty);
  });

  testWidgets('non-scrollable content retains the wide drawer drag region', (
    tester,
  ) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

    await tester.pumpWidget(
      drawerTestBuildHarness(size: drawerTestMobileSize, layoutKey: layoutKey),
    );

    await tester.dragFrom(const Offset(190, 200), const Offset(180, 0));
    await tester.pumpAndSettle();

    expect(layoutKey.currentState!.isOpen, isTrue);
  });

  testWidgets('full-width drawer drag opens from the right half of content', (
    tester,
  ) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

    await tester.pumpWidget(
      drawerTestBuildHarness(
        size: drawerTestMobileSize,
        layoutKey: layoutKey,
        edgeFraction: 1,
      ),
    );

    await tester.dragFrom(const Offset(300, 200), const Offset(80, 0));
    await tester.pumpAndSettle();

    expect(layoutKey.currentState!.isOpen, isTrue);
  });

  testWidgets('explicit gesture owner keeps ordinary full-width drags', (
    tester,
  ) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

    await tester.pumpWidget(
      drawerTestBuildHarness(
        size: drawerTestMobileSize,
        layoutKey: layoutKey,
        edgeFraction: 1,
        child: const HorizontalGestureExclusion(
          child: ColoredBox(color: Colors.orange, child: SizedBox.expand()),
        ),
      ),
    );

    await tester.dragFrom(const Offset(300, 200), const Offset(80, 0));
    await tester.pumpAndSettle();

    expect(layoutKey.currentState!.isOpen, isFalse);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      'completed markdown allows an immediate full-width drawer drag on ${platform.name}',
      (tester) async {
        await drawerTestWithTargetPlatform(platform, () async {
          final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

          await tester.pumpWidget(
            drawerTestBuildHarness(
              size: drawerTestMobileSize,
              layoutKey: layoutKey,
              edgeFraction: 1,
              child: const ProviderScope(
                child: Material(
                  child: Padding(
                    padding: EdgeInsets.only(top: 180),
                    child: StreamingMarkdownWidget(
                      content:
                          'Completed assistant text still leaves a quick '
                          'rightward swipe available to the navigation drawer.',
                      isStreaming: false,
                      debugTreatAsWidgetTest: true,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final selectionArea = find.byType(SelectionArea);
          expect(selectionArea, findsOneWidget);
          final selectionRect = tester.getRect(selectionArea);
          final dragStart = Offset(300, selectionRect.center.dy);
          expect(selectionRect.contains(dragStart), isTrue);

          await tester.dragFrom(dragStart, const Offset(80, 0));
          await tester.pumpAndSettle();

          expect(layoutKey.currentState!.isOpen, isTrue);
        });
      },
    );
  }

  testWidgets('true screen edge retains drawer priority over exclusions', (
    tester,
  ) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

    await tester.pumpWidget(
      drawerTestBuildHarness(
        size: drawerTestMobileSize,
        layoutKey: layoutKey,
        edgeFraction: 1,
        child: const HorizontalGestureExclusion(
          child: ColoredBox(color: Colors.orange, child: SizedBox.expand()),
        ),
      ),
    );

    await tester.dragFrom(const Offset(10, 200), const Offset(160, 0));
    await tester.pumpAndSettle();

    expect(layoutKey.currentState!.isOpen, isTrue);
  });

  testWidgets('full-width drawer recognizer is inert for an ordinary tap', (
    tester,
  ) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
    var openStartCount = 0;

    await tester.pumpWidget(
      drawerTestBuildHarness(
        size: drawerTestMobileSize,
        layoutKey: layoutKey,
        edgeFraction: 1,
        onOpenStart: () => openStartCount++,
      ),
    );

    await tester.tapAt(const Offset(300, 200));
    await tester.pumpAndSettle();

    expect(openStartCount, 0);
    expect(layoutKey.currentState!.isOpen, isFalse);
  });

  testWidgets('a single physical move preserves the accepted drawer delta', (
    tester,
  ) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

    await tester.pumpWidget(
      drawerTestBuildHarness(
        size: drawerTestMobileSize,
        layoutKey: layoutKey,
        edgeFraction: 1,
      ),
    );

    await tester.dragFrom(
      const Offset(300, 200),
      const Offset(80, 0),
      touchSlopX: 0,
      touchSlopY: 0,
    );
    await tester.pumpAndSettle();

    expect(layoutKey.currentState!.isOpen, isTrue);
  });

  testWidgets('non-opening drag directions leave full-width drawer inert', (
    tester,
  ) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
    var openStartCount = 0;

    await tester.pumpWidget(
      drawerTestBuildHarness(
        size: drawerTestMobileSize,
        layoutKey: layoutKey,
        edgeFraction: 1,
        onOpenStart: () => openStartCount++,
      ),
    );

    await tester.dragFrom(const Offset(300, 200), const Offset(30, 140));
    await tester.pumpAndSettle();

    expect(layoutKey.currentState!.isOpen, isFalse);
    expect(openStartCount, 0);

    await tester.dragFrom(const Offset(300, 200), const Offset(-100, 0));
    await tester.pumpAndSettle();

    expect(layoutKey.currentState!.isOpen, isFalse);
    expect(openStartCount, 0);
  });

  testWidgets(
    'right-half horizontal scroll drag wins over full-width drawer drag',
    (tester) async {
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
      final scrollController = ScrollController();

      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
          edgeFraction: 1,
          child: drawerTestBuildHorizontalScrollableContent(
            controller: scrollController,
          ),
        ),
      );
      await tester.pump();

      await tester.dragFrom(const Offset(300, 200), const Offset(80, 0));
      await tester.pumpAndSettle();

      expect(scrollController.offset, 0);
      expect(layoutKey.currentState!.isOpen, isFalse);

      await tester.dragFrom(const Offset(300, 200), const Offset(-160, 0));
      await tester.pumpAndSettle();

      expect(scrollController.offset, greaterThan(0));
      expect(layoutKey.currentState!.isOpen, isFalse);
    },
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      'SelectionArea long-press drag wins over the drawer on ${platform.name}',
      (tester) async {
        await drawerTestWithTargetPlatform(platform, () async {
          final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
          SelectedContent? selectedContent;

          await tester.pumpWidget(
            drawerTestBuildHarness(
              size: drawerTestMobileSize,
              layoutKey: layoutKey,
              edgeFraction: 1,
              child: Material(
                child: HorizontalGestureExclusion(
                  child: SelectionArea(
                    onSelectionChanged: (content) => selectedContent = content,
                    contextMenuBuilder: (_, _) => const SizedBox.shrink(),
                    magnifierConfiguration: TextMagnifierConfiguration.disabled,
                    child: const PrioritizedHorizontalGesture(
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: Padding(
                          padding: EdgeInsets.only(top: 180),
                          child: Text(
                            key: ValueKey('selectable-copy'),
                            'Selection gestures keep direct control of this text '
                            'instead of opening the navigation drawer.',
                            softWrap: false,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          final textRect = tester.getRect(
            find.byKey(const ValueKey('selectable-copy')),
          );
          await drawerTestLongPressDrag(
            tester,
            Offset(300, textRect.center.dy),
            const Offset(70, 0),
          );

          expect(selectedContent?.plainText, isNotEmpty);
          expect(layoutKey.currentState!.isOpen, isFalse);
        });
      },
    );
  }

  testWidgets(
    'text-field long-press selection wins over full-width drawer drag',
    (tester) async {
      await drawerTestWithTargetPlatform(TargetPlatform.iOS, () async {
        final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
        final textController = TextEditingController(
          text:
              'Editable text keeps cursor and selection gestures in the field',
        );
        addTearDown(textController.dispose);

        await tester.pumpWidget(
          drawerTestBuildHarness(
            size: drawerTestMobileSize,
            layoutKey: layoutKey,
            edgeFraction: 1,
            child: Material(
              child: Align(
                alignment: Alignment.topLeft,
                child: Padding(
                  padding: const EdgeInsets.only(top: 180),
                  child: TextField(
                    key: const ValueKey('editable-copy'),
                    controller: textController,
                    maxLines: 1,
                    contextMenuBuilder: (_, _) => const SizedBox.shrink(),
                    magnifierConfiguration: TextMagnifierConfiguration.disabled,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final fieldRect = tester.getRect(
          find.byKey(const ValueKey('editable-copy')),
        );
        await tester.dragFrom(
          Offset(300, fieldRect.center.dy),
          const Offset(70, 0),
        );
        await tester.pumpAndSettle();

        expect(layoutKey.currentState!.isOpen, isFalse);

        await drawerTestLongPressDrag(
          tester,
          Offset(300, fieldRect.center.dy),
          const Offset(70, 0),
        );

        expect(textController.selection.isCollapsed, isFalse);
        expect(layoutKey.currentState!.isOpen, isFalse);
      });
    },
  );

  testWidgets(
    'embedded horizontal controls override Markdown drawer priority',
    (tester) async {
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
      var horizontalUpdates = 0;
      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
          edgeFraction: 1,
          child: HorizontalGestureExclusion(
            child: PrioritizedHorizontalGesture(
              child: HorizontalGestureExclusion(
                excludePrioritizedGestures: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragUpdate: (_) => horizontalUpdates++,
                  child: const SizedBox.expand(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.dragFrom(const Offset(190, 200), const Offset(120, 0));
      await tester.pumpAndSettle();
      expect(horizontalUpdates, greaterThan(0));
      expect(layoutKey.currentState!.isOpen, isFalse);
    },
  );

  testWidgets(
    'eager descendant gesture owner wins over full-width drawer drag',
    (tester) async {
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
          edgeFraction: 1,
          child: HorizontalGestureExclusion(
            child: PrioritizedHorizontalGesture(
              child: drawerTestBuildEagerGestureOwner(),
            ),
          ),
        ),
      );

      await tester.dragFrom(const Offset(300, 200), const Offset(80, 0));
      await tester.pumpAndSettle();

      expect(layoutKey.currentState!.isOpen, isFalse);
    },
  );

  testWidgets(
    'horizontal scrollable away from the leading edge wins the edge drag',
    (tester) async {
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
      final scrollController = ScrollController(initialScrollOffset: 120);

      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
          child: drawerTestBuildHorizontalScrollableContent(
            controller: scrollController,
            key: const ValueKey('horizontal-scrollable'),
          ),
        ),
      );
      await tester.pump();

      await tester.dragFrom(const Offset(10, 200), const Offset(180, 0));
      await tester.pumpAndSettle();

      expect(layoutKey.currentState!.isOpen, isFalse);
      expect(scrollController.offset, lessThan(120));
    },
  );

  testWidgets(
    'horizontal scrollable at the leading edge wins drags away from the screen edge',
    (tester) async {
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
      final scrollController = ScrollController();

      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
          edgeFraction: 1,
          child: drawerTestBuildHorizontalScrollableContent(
            controller: scrollController,
          ),
        ),
      );
      await tester.pump();

      await tester.dragFrom(const Offset(21, 200), const Offset(-180, 0));
      await tester.pumpAndSettle();

      expect(layoutKey.currentState!.isOpen, isFalse);
      expect(scrollController.offset, greaterThan(0));
    },
  );

  testWidgets('wide markdown table keeps center-origin horizontal drags', (
    tester,
  ) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

    await tester.pumpWidget(
      drawerTestBuildHarness(
        size: drawerTestMobileSize,
        layoutKey: layoutKey,
        child: const ProviderScope(
          child: Material(
            child: StreamingMarkdownWidget(
              content: drawerTestWideMarkdownTable,
              isStreaming: false,
              debugTreatAsWidgetTest: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final table = find.byType(Table);
    expect(table, findsOneWidget);
    final horizontalScrollable = find.ancestor(
      of: table,
      matching: find.byType(Scrollable),
    );
    expect(horizontalScrollable, findsOneWidget);
    final scrollableState = tester.state<ScrollableState>(horizontalScrollable);
    expect(scrollableState.position.maxScrollExtent, greaterThan(0));

    final tableRect = tester.getRect(table);
    await tester.dragFrom(
      Offset(190, tableRect.center.dy),
      const Offset(180, 0),
    );
    await tester.pumpAndSettle();

    expect(layoutKey.currentState!.isOpen, isFalse);

    final initialScrollOffset = scrollableState.position.pixels;
    await tester.dragFrom(
      Offset(190, tableRect.center.dy),
      const Offset(-180, 0),
    );
    await tester.pumpAndSettle();

    expect(scrollableState.position.pixels, greaterThan(initialScrollOffset));
    expect(layoutKey.currentState!.isOpen, isFalse);
  });

  testWidgets('wide markdown table keeps fresh drags from body-cell padding', (
    tester,
  ) async {
    final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();

    await tester.pumpWidget(
      drawerTestBuildHarness(
        size: drawerTestMobileSize,
        layoutKey: layoutKey,
        child: const ProviderScope(
          child: Material(
            child: StreamingMarkdownWidget(
              content: drawerTestWideMarkdownTable,
              isStreaming: false,
              debugTreatAsWidgetTest: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final table = find.byType(Table);
    expect(table, findsOneWidget);
    final horizontalScrollable = find.ancestor(
      of: table,
      matching: find.byType(Scrollable),
    );
    expect(horizontalScrollable, findsOneWidget);
    final scrollableState = tester.state<ScrollableState>(horizontalScrollable);
    expect(scrollableState.position.maxScrollExtent, greaterThan(0));

    // Exercise the non-interactive padding at the bottom of a body cell,
    // matching a fresh drag on table chrome rather than on cell text.
    final tableRect = tester.getRect(table);
    final bodyCellPaddingPoint = Offset(190, tableRect.bottom - 8);
    expect(tableRect.contains(bodyCellPaddingPoint), isTrue);

    final textRects = find
        .descendant(of: table, matching: find.byType(Text))
        .evaluate()
        .map((element) {
          final renderBox = element.renderObject! as RenderBox;
          return renderBox.localToGlobal(Offset.zero) & renderBox.size;
        });
    expect(
      textRects.any((rect) => rect.contains(bodyCellPaddingPoint)),
      isFalse,
    );

    await tester.dragFrom(bodyCellPaddingPoint, const Offset(-180, 0));
    await tester.pumpAndSettle();

    final scrolledOffset = scrollableState.position.pixels;
    expect(scrolledOffset, greaterThan(0));
    expect(layoutKey.currentState!.isOpen, isFalse);

    await tester.dragFrom(bodyCellPaddingPoint, const Offset(180, 0));
    await tester.pumpAndSettle();

    expect(scrollableState.position.pixels, lessThan(scrolledOffset));
    expect(layoutKey.currentState!.isOpen, isFalse);
  });

  testWidgets(
    'horizontal scrollable at the leading edge can still open the drawer',
    (tester) async {
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
      final scrollController = ScrollController();

      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
          edgeFraction: 1,
          child: drawerTestBuildHorizontalScrollableContent(
            controller: scrollController,
          ),
        ),
      );
      await tester.pump();

      await tester.dragFrom(const Offset(10, 200), const Offset(260, 0));
      await tester.pumpAndSettle();

      expect(layoutKey.currentState!.isOpen, isTrue);
    },
  );

  group('a drawer drawn outside Flutter', () {
    testWidgets('takes the opening drag, and Flutter\'s drawer stays closed; '
        'without one, Flutter\'s drawer opens', (tester) async {
      for (final external in [DrawerTestExternalDrawer(), null]) {
        final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
        await tester.pumpWidget(
          drawerTestBuildHarness(
            size: drawerTestMobileSize,
            layoutKey: layoutKey,
            edgeFraction: 1,
            externalDrawer: external,
          ),
        );

        await tester.flingFrom(
          const Offset(190, 200),
          const Offset(180, 0),
          1000,
        );
        await tester.pumpAndSettle();

        final flutterDrawerLeft = tester
            .getTopLeft(find.byKey(const ValueKey('drawer')))
            .dx;
        if (external == null) {
          expect(flutterDrawerLeft, 0);
          continue;
        }
        expect(flutterDrawerLeft, lessThan(0));
        expect(external.calls, ['start', 'end']);
        // Followed the finger toward open, the whole way.
        expect(external.offsets, isNotEmpty);
        expect(external.offsets.last, closeTo(180, 0.5));
        expect(external.endVelocity, greaterThan(0));
        expect(layoutKey.currentState!.isOpen, isTrue);
      }
    });

    testWidgets('choosing the other drawer while one is out puts it away', (
      tester,
    ) async {
      final external = DrawerTestExternalDrawer();
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
      Future<void> build(DrawerTestExternalDrawer? drawer) => tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
          externalDrawer: drawer,
        ),
      );
      double flutterDrawerLeft() =>
          tester.getTopLeft(find.byKey(const ValueKey('drawer'))).dx;

      // Flutter's drawer is out (Labs is reached from it) when the native
      // one becomes the choice.
      await build(null);
      await drawerTestOpenDrawer(tester, layoutKey);
      expect(flutterDrawerLeft(), 0);
      await build(external);
      await tester.pumpAndSettle();
      expect(flutterDrawerLeft(), lessThan(0));
      expect(layoutKey.currentState!.isOpen, isFalse);

      // And back: the native drawer is out when Flutter's becomes the
      // choice again.
      layoutKey.currentState!.open();
      expect(external.calls, ['open']);
      await build(null);
      await tester.pumpAndSettle();
      expect(external.calls, ['open', 'close']);
      expect(flutterDrawerLeft(), lessThan(0));
      expect(layoutKey.currentState!.isOpen, isFalse);
    });

    testWidgets('a drag of Flutter\'s drawer under way when the other is '
        'chosen moves it no further, and leaves it closed', (tester) async {
      final external = DrawerTestExternalDrawer();
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
      Future<void> build(DrawerTestExternalDrawer? drawer) => tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
          edgeFraction: 1,
          externalDrawer: drawer,
        ),
      );
      double flutterDrawerLeft() =>
          tester.getTopLeft(find.byKey(const ValueKey('drawer'))).dx;

      await build(null);
      final drag = await tester.startGesture(const Offset(190, 200));
      await drag.moveBy(const Offset(40, 0));
      await drag.moveBy(const Offset(40, 0));
      await tester.pump();
      // The native list's choice resolves as the app starts, mid-drag.
      await build(external);
      await drag.moveBy(const Offset(120, 0));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();

      expect(flutterDrawerLeft(), lessThan(0));
      expect(layoutKey.currentState!.isOpen, isFalse);
      expect(external.calls, isEmpty);
    });

    testWidgets('the bar button opens and closes it', (tester) async {
      final external = DrawerTestExternalDrawer();
      final layoutKey = GlobalKey<ResponsiveDrawerLayoutState>();
      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          layoutKey: layoutKey,
          externalDrawer: external,
        ),
      );

      layoutKey.currentState!.toggle();
      layoutKey.currentState!.toggle();
      await tester.pumpAndSettle();

      expect(external.calls, ['open', 'close']);
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('drawer'))).dx,
        lessThan(0),
      );
    });

    testWidgets('does not open from a sideways scroller that owns the drag, '
        'or while it is already out', (tester) async {
      final external = DrawerTestExternalDrawer();
      final scroll = ScrollController(initialScrollOffset: 120);
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          edgeFraction: 1,
          externalDrawer: external,
          child: Column(
            children: [
              const Expanded(
                child: HorizontalGestureExclusion(
                  child: ColoredBox(
                    key: ValueKey('owner'),
                    color: Colors.orange,
                    child: SizedBox.expand(),
                  ),
                ),
              ),
              Expanded(
                child: drawerTestBuildHorizontalScrollableContent(
                  key: const ValueKey('scroller'),
                  controller: scroll,
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      final owner = tester.getCenter(find.byKey(const ValueKey('owner')));
      // Inside the opening band (390 points here), on the owner.
      await tester.dragFrom(Offset(190, owner.dy), const Offset(120, 0));
      // From the screen edge over a scroller that can still scroll back.
      final scroller = tester.getCenter(find.byKey(const ValueKey('scroller')));
      await tester.dragFrom(Offset(10, scroller.dy), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(external.calls, isEmpty);
      expect(scroll.offset, lessThan(120));

      // The screen edge opens it over an owner, but not once it is out.
      external.shown = true;
      await tester.dragFrom(Offset(10, owner.dy), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(external.calls, isEmpty);
      external.shown = false;
      await tester.dragFrom(Offset(10, owner.dy), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(external.calls, ['start', 'end']);
    });

    testWidgets('does not open under a pushed page or a sheet', (tester) async {
      final external = DrawerTestExternalDrawer();
      await tester.pumpWidget(
        drawerTestBuildHarness(
          size: drawerTestMobileSize,
          edgeFraction: 1,
          externalDrawer: external,
        ),
      );
      final navigator = Navigator.of(
        tester.element(find.byKey(const ValueKey('content'))),
      );

      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => const ColoredBox(
              color: Colors.green,
              child: SizedBox.expand(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(190, 400), const Offset(180, 0));
      await tester.pumpAndSettle();
      navigator.pop();
      await tester.pumpAndSettle();

      unawaited(
        showModalBottomSheet<void>(
          context: tester.element(find.byKey(const ValueKey('content'))),
          builder: (_) => const SizedBox(height: 200),
        ),
      );
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(190, 200), const Offset(180, 0));
      await tester.dragFrom(const Offset(190, 750), const Offset(180, 0));
      await tester.pumpAndSettle();

      expect(external.calls, isEmpty);
    });
  });
}
