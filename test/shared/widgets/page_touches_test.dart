import 'package:checks/checks.dart';
import 'package:conduit/shared/widgets/page_touches.dart';
import 'package:conduit_core/features/web_embed/web_embed_touches.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A page 1,000 high, in a list 600 high or alone.
class _Page extends StatefulWidget {
  const _Page({this.height = 1000});

  final double height;

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  late final touches = PageTouches(this);
  late final drags =
      touches.recognizers.single.constructor()
            as HorizontalDragGestureRecognizer
        ..onStart = (_) => taken++;
  int taken = 0;

  @override
  void dispose() {
    drags.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.opaque,
    onPointerDown: drags.addPointer,
    child: SizedBox(height: widget.height),
  );
}

final class _View extends Fake implements InAppWebViewController {
  final handlers = <String, dynamic Function(List<dynamic>)>{};

  @override
  void addJavaScriptHandler({
    required String handlerName,
    required Function callback,
  }) => handlers[handlerName] = callback as dynamic Function(List<dynamic>);
}

void main() {
  late ScrollController chat;

  Future<_PageState> show(WidgetTester tester, {double height = 1000}) async {
    chat = ScrollController();
    addTearDown(chat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ListView(
          controller: chat,
          children: [
            const SizedBox(height: 300),
            _Page(height: height),
            const SizedBox(height: 900),
          ],
        ),
      ),
    );
    chat.jumpTo(300);
    await tester.pump();
    return tester.state(find.byType(_Page));
  }

  /// Whether a drag by [by] from [from] on the page is the page's; else it
  /// moved the chat, back where it was now.
  Future<bool> pages(
    WidgetTester tester,
    _PageState page,
    Offset from,
    Offset by,
  ) async {
    page.taken = 0;
    await tester.dragFrom(from, by);
    final moved = chat.offset != 300;
    chat.jumpTo(300);
    await tester.pump();
    check(moved).equals(page.taken == 0);
    return page.taken > 0;
  }

  const up = Offset(0, -100), down = Offset(0, 100);

  testWidgets('a swipe on a page is the chat\'s, but for the parts that have a '
      'use for it', (tester) async {
    final page = await show(tester);
    page.touches.parts = [
      _part(top: 0, height: 100, holds: true),
      // As high as the chat's own window.
      _part(top: 0, height: 600, holds: true),
      _part(top: 200, height: 100, down: true),
      _part(top: 300, height: 100, up: true),
    ];
    for (final (y, by, own) in [
      (50.0, up, true),
      (50.0, down, true),
      (150.0, up, false),
      (150.0, down, false),
      (150.0, const Offset(100, 0), true),
      // A list in the page at its start, and one at its end.
      (250.0, up, true),
      (250.0, down, false),
      (350.0, up, false),
      (350.0, down, true),
      (500.0, up, false),
    ]) {
      check(
        because: 'from $y by $by',
        await pages(tester, page, Offset(100, y), by),
      ).equals(own);
    }
  });

  testWidgets('along the sides of a page that can fill the screen, a swipe is '
      'the chat\'s whatever the page says', (tester) async {
    for (final (height, sides) in [(1000.0, false), (400.0, true)]) {
      final page = await show(tester, height: height);
      page.touches.parts = [
        // All of it, in halves that are lower than the screen.
        _part(top: 0, height: 200, holds: true),
        _part(top: 200, height: 800, up: true, down: true),
      ];
      for (final (x, own) in [
        (10.0, sides),
        (31.0, sides),
        (33.0, true),
        (400.0, true),
        (790.0, sides),
      ]) {
        for (final y in [100.0, 300.0]) {
          check(
            because: '$x, $y on a page $height high',
            await pages(tester, page, Offset(x, y), up),
          ).equals(own);
        }
      }
      // Sideways swipes stay the page's there.
      check(await pages(tester, page, const Offset(10, 100), const Offset(100, 0)))
          .isTrue();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a finger that rests, and a second one, are the page\'s', (
    tester,
  ) async {
    final page = await show(tester);
    final resting = await tester.startGesture(const Offset(100, 100));
    await tester.pump(const Duration(milliseconds: 299));
    check(page.taken).equals(0);
    await tester.pump(const Duration(milliseconds: 1));
    check(page.taken).equals(1);
    await resting.moveBy(up);
    await resting.up();
    check(chat.offset).equals(300);

    page.taken = 0;
    final first = await tester.startGesture(const Offset(100, 100));
    final second = await tester.startGesture(const Offset(200, 200));
    await second.moveBy(down);
    await first.moveBy(up);
    check(page.taken).isGreaterThan(0);
    check(chat.offset).equals(300);
    await first.up();
    await second.up();
  });

  testWidgets('a page is given the script that tells its parts, in each of its '
      'frames, and is heard', (tester) async {
    final page = await show(tester);
    check(PageTouches.script.source).equals(webEmbedTouchesScript);
    check(PageTouches.script.forMainFrameOnly).isFalse();
    final view = _View();
    page.touches.parts = [_part(top: 0, height: 100, holds: true)];
    page.touches.listen(view);
    // Another page's.
    check(page.touches.parts).isEmpty();
    view.handlers[kWebEmbedTouchesHandler]!([
      [
        [0, 200, 800, 50, 0],
      ],
    ]);
    check(await pages(tester, page, const Offset(100, 220), up)).isTrue();
    check(await pages(tester, page, const Offset(100, 100), up)).isFalse();
  });

  testWidgets('a page with nothing to scroll around it has every touch', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SizedBox(width: 800, child: _Page()),
        ),
      ),
    );
    final page = tester.state<_PageState>(find.byType(_Page));
    final finger = await tester.startGesture(const Offset(100, 100));
    check(page.taken).equals(1);
    await finger.up();
  });
}

({
  double left,
  double top,
  double width,
  double height,
  bool holds,
  bool up,
  bool down,
})
_part({
  required double top,
  required double height,
  bool holds = false,
  bool up = false,
  bool down = false,
}) => (
  left: 0,
  top: top,
  width: 800,
  height: height,
  holds: holds,
  up: up,
  down: down,
);
