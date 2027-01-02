import 'dart:io';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/test_fonts.dart';

const _methods = ['Password', 'SSO', 'LDAP', 'Token'];

void main() {
  setUpAll(() async {
    await loadTestFonts();
    final sans = File('test/assets/fonts/Roboto.ttf').readAsBytesSync();
    await (FontLoader(
      'CupertinoSystemText',
    )..addFont(Future.value(ByteData.sublistView(sans)))).load();
  });
  tearDown(PlatformUiCapabilities.resetDebugOverrides);

  Future<void> show(
    WidgetTester tester, {
    required double textScale,
    List<String> labels = _methods,
    double width = 370,
    bool enabled = true,
    bool typed = false,
    int chosen = 1,
    int? off,
    void Function(int index)? onChanged,
  }) async {
    PlatformUiCapabilities.debugPlatformOverride = defaultTargetPlatform;
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1400, 874);
    addTearDown(tester.view.reset);
    var selected = chosen;
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: width,
              child: StatefulBuilder(
                builder: (context, setState) {
                  void choose(int index) {
                    setState(() => selected = index);
                    onChanged?.call(index);
                  }

                  if (!typed) {
                    return AdaptiveSegmentedControl(
                      labels: labels,
                      selectedIndex: selected,
                      enabled: enabled,
                      semanticLabel: 'Sign in with',
                      onValueChanged: choose,
                    );
                  }
                  return AdaptiveValueSegmentedControl<int>(
                    segments: [
                      for (final (index, label) in labels.indexed)
                        AdaptiveSegment(
                          value: index,
                          label: Text(label),
                          enabled: index != off,
                        ),
                    ],
                    value: selected,
                    semanticLabel: 'Sign in with',
                    unchosenLabel: 'Not chosen yet',
                    onChanged: enabled ? choose : null,
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder segments() => find.byWidgetPredicate(
    (widget) =>
        widget is CupertinoSlidingSegmentedControl<int> ||
        widget is SegmentedButton<int>,
  );

  /// Each word of the choice is on the screen, on one line.
  void expectWhole(WidgetTester tester, Iterable<String> labels) {
    for (final label in labels) {
      // The one iOS draws for the chosen segment's weight lies over another.
      for (final element in find.text(label).evaluate()) {
        final text = element.renderObject! as RenderParagraph;
        expect(
          text.getMaxIntrinsicWidth(double.infinity),
          lessThanOrEqualTo(text.size.width + 0.5),
          reason: label,
        );
        expect(text.textSize.height, lessThanOrEqualTo(text.size.height));
      }
      expect(find.text(label), findsWidgets, reason: label);
    }
  }

  const platforms = TargetPlatformVariant({
    TargetPlatform.iOS,
    TargetPlatform.android,
  });

  for (final (name, typed) in [
    ('a choice', false),
    ('a choice of values', true),
  ]) {
    testWidgets('$name keeps its segments up to 1.3, and where they hold '
        'their words', (tester) async {
      for (final (scale, labels, width) in [
        (1.0, _methods, 370.0),
        (1.3, _methods, 370.0),
        // Too narrow already, and as it was.
        (1.3, _methods, 200.0),
        (2.0, const ['Page', 'Code'], 370.0),
        (3.1, _methods, 1200.0),
      ]) {
        await show(
          tester,
          typed: typed,
          textScale: scale,
          labels: labels,
          width: width,
        );
        expect(segments(), findsOneWidget, reason: '$scale $labels in $width');
        if (scale > 1.3) expectWhole(tester, labels);
      }
    }, variant: platforms);

    testWidgets('$name whose large words its segments would cut is a row that '
        'says what is chosen, and a menu of whole words', (tester) async {
      final semantics = tester.ensureSemantics();
      var haptics = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'HapticFeedback.vibrate') haptics++;
          return null;
        },
      );
      for (final scale in [2.0, 3.1]) {
        final picked = <int>[];
        haptics = 0;
        await show(
          tester,
          typed: typed,
          textScale: scale,
          onChanged: picked.add,
        );
        expect(segments(), findsNothing);
        expectWhole(tester, ['SSO']);
        final row = find.semantics.byLabel('Sign in with');
        expect(
          row,
          isSemantics(
            label: 'Sign in with',
            value: 'SSO',
            isButton: true,
            isEnabled: true,
            hasTapAction: true,
          ),
        );

        await tester.tap(find.text('SSO'));
        await tester.pumpAndSettle();
        expectWhole(tester, _methods);
        await tester.tap(find.text('Token').last);
        await tester.pumpAndSettle();
        expect(picked, [3]);
        expect(haptics, 1);
        expect(find.text('Token'), findsOneWidget);
        expect(row.evaluate().single.value, 'Token');
      }
      semantics.dispose();
    }, variant: platforms);

    testWidgets('$name that is off opens no menu, and says so', (tester) async {
      final semantics = tester.ensureSemantics();
      await show(tester, typed: typed, textScale: 3.1, enabled: false);
      await tester.tap(find.text('SSO'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('Token'), findsNothing);
      expect(
        find.semantics.byLabel('Sign in with'),
        matchesSemantics(
          label: 'Sign in with',
          value: 'SSO',
          isButton: true,
          hasEnabledState: true,
        ),
      );
      semantics.dispose();
    }, variant: platforms);
  }

  testWidgets('a row says that nothing is chosen yet, and its menu offers no '
      'value that is off', (tester) async {
    final picked = <int>[];
    await show(
      tester,
      typed: true,
      textScale: 3.1,
      chosen: -1,
      off: 2,
      onChanged: picked.add,
    );
    await tester.tap(find.text('Not chosen yet'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('LDAP'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(picked, isEmpty);
    // The menu is still open.
    await tester.tap(find.text('Token'));
    await tester.pumpAndSettle();
    expect(picked, [3]);
    expect(find.text('Token'), findsOneWidget);
  }, variant: platforms);

  testWidgets('a menu whose choice left the page chooses nothing', (
    tester,
  ) async {
    final picked = <int>[];
    await show(tester, typed: true, textScale: 3.1, onChanged: picked.add);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    await tester.tap(find.text('SSO'));
    await tester.pumpAndSettle();
    navigator.removeRouteBelow(
      ModalRoute.of(tester.element(find.text('Token')))!,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Token'));
    await tester.pumpAndSettle();
    expect(picked, isEmpty);
  }, variant: platforms);
}
