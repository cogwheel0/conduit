import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/shared/widgets/platform_ui/src/notice_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late Completer<void> made;

  Future<void> pumpPane(WidgetTester tester) async {
    made = Completer<void>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (call) => call.method == 'create' ? made.future : Future.value(),
    );
    await tester.pumpWidget(
      const MaterialApp(
        home: ShownWithNativeView(
          child: Stack(
            children: [
              UiKitView(viewType: 'glass'),
              Text('Prompt saved'),
            ],
          ),
        ),
      ),
    );
  }

  double drawn(WidgetTester tester) => tester
      .widget<Opacity>(
        find.ancestor(
          of: find.text('Prompt saved'),
          matching: find.byType(Opacity),
        ),
      )
      .opacity;

  testWidgets('the words are drawn once the native view is there', (
    tester,
  ) async {
    await pumpPane(tester);
    await tester.pump(const Duration(milliseconds: 50));
    check(drawn(tester)).equals(0);
    expect(find.bySemanticsLabel('Prompt saved'), findsOneWidget);

    made.complete();
    await tester.pump();
    await tester.pump();
    await tester.pump();
    check(drawn(tester)).equals(1);
  });

  testWidgets('the words are drawn without a native view, too', (tester) async {
    await pumpPane(tester);
    await tester.pump(ShownWithNativeView.atLatest);
    await tester.pump();
    check(drawn(tester)).equals(1);
  });
}
