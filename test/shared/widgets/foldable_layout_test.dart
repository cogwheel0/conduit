import 'package:checks/checks.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/sidebar_layout_contract.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';
import 'package:cupertino_native_better/cupertino_native_better.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

// iPhone Duo's inner display in landscape, as its simulator reports it: the
// system bar strip down the right edge, the status cluster at its top, and a
// 40-point fold.
const _window = Size(951, 669);
const _strip = EdgeInsets.only(right: 84, bottom: 34);
const _statusCluster = Rect.fromLTRB(867, 0, 951, 124);
const _fold = Rect.fromLTRB(455.5, 0, 495.5, 669);

CNFoldableState _duo({bool halfOpen = false}) => CNFoldableState(
  isSupported: true,
  hinge: CNHinge(
    status: halfOpen ? CNHingeStatus.partiallyOpen : CNHingeStatus.fullyOpen,
    angle: halfOpen ? 2.3 : 3.14,
  ),
  verticalBarSide: CNVerticalBarSide.right,
  regions: [
    const CNReservedRegion(
      kind: CNReservedRegionKind.occlusion,
      frame: _statusCluster,
      margins: EdgeInsets.zero,
      isActive: true,
    ),
    CNReservedRegion(
      kind: CNReservedRegionKind.division,
      frame: _fold,
      margins: EdgeInsets.zero,
      isActive: halfOpen,
    ),
  ],
);

void main() {
  tearDown(() => CNFoldable.debugSetState(CNFoldableState.unsupported));

  Future<void> pumpDuo(
    WidgetTester tester,
    Widget child, {
    CNFoldableState? state,
    EdgeInsets padding = _strip,
  }) async {
    CNFoldable.debugSetState(state ?? _duo());
    tester.view.physicalSize = _window;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(
          size: _window,
          padding: padding,
          viewPadding: padding,
        ),
        child: FoldableScope(child: child),
      ),
    );
  }

  Widget rail() => const Directionality(
    textDirection: TextDirection.ltr,
    child: Stack(
      children: [
        Positioned.fill(
          child: SystemBarStripRail(
            children: [SizedBox.square(key: ValueKey('action'), dimension: 44)],
          ),
        ),
      ],
    ),
  );

  testWidgets('the strip rail stacks below the status cluster', (tester) async {
    await pumpDuo(tester, rail());

    // Where iOS puts its own: flush below the status bar's region, in line
    // with the status bar, which sits 6 points in from the strip's centre.
    final action = tester.getRect(find.byKey(const ValueKey('action')));
    check(action.top).equals(_statusCluster.bottom);
    check(action.center.dx).equals(_statusCluster.center.dx - 6);
    // The bars keep the room iOS keeps above its own beside the strip.
    check(
      MediaQuery.paddingOf(tester.element(find.byKey(const ValueKey('action'))))
          .top,
    ).equals(FoldableScope.stripTopInset);
  });

  testWidgets('a pane that stops short of the strip has no rail', (
    tester,
  ) async {
    await pumpDuo(tester, rail(), padding: const EdgeInsets.only(bottom: 34));

    check(find.byKey(const ValueKey('action')).evaluate()).isEmpty();
  });

  testWidgets('iPhone Duo docks the sidebar only on its inner display in '
      'landscape', (tester) async {
    late bool docked;
    Widget probe(Size size) => MediaQuery(
      data: MediaQueryData(size: size),
      child: Builder(
        builder: (context) {
          docked = usesPersistentTabletSidebar(context);
          return const SizedBox.shrink();
        },
      ),
    );

    await pumpDuo(tester, probe(_window));
    check(docked).isTrue();

    await pumpDuo(tester, probe(const Size(669, 951)));
    check(docked).isFalse();
  });

  testWidgets('a dialog opens on the side of the fold it was opened from', (
    tester,
  ) async {
    await pumpDuo(
      tester,
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              for (final (alignment, label) in [
                (Alignment.centerLeft, 'left'),
                (Alignment.centerRight, 'right'),
              ])
                Align(
                  alignment: alignment,
                  child: Builder(
                    builder: (context) => TextButton(
                      onPressed: () => ThemedDialogs.showCustom<void>(
                        context: context,
                        builder: (_) => Dialog(
                          child: SizedBox.square(
                            key: ValueKey('dialog-$label'),
                            dimension: 100,
                          ),
                        ),
                      ),
                      child: Text(label),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      state: _duo(halfOpen: true),
    );

    await tester.tap(find.text('right'));
    await tester.pumpAndSettle();
    check(tester.getCenter(find.byKey(const ValueKey('dialog-right'))).dx)
        .isGreaterThan(_fold.right);
    Navigator.of(tester.element(find.text('right'))).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.text('left'));
    await tester.pumpAndSettle();
    check(tester.getCenter(find.byKey(const ValueKey('dialog-left'))).dx)
        .isLessThan(_fold.left);
  });
}
