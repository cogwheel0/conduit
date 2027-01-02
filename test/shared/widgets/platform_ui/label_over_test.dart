import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/src/label_over.dart';
import 'package:conduit/shared/widgets/platform_ui/src/platform_ui_capabilities.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    "at a large text size a field's label is whole above it, and names it as before",
    (tester) async {
      final semantics = tester.ensureSemantics();
      const label = 'Custom headers of the server';
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      // Before Android 9 (API 28) TalkBack isn't told a field's name.
      for (final (scale, sdk) in [(1.0, 28), (2.0, 28), (2.0, 27)]) {
        PlatformUiCapabilities.debugAndroidSdkIntOverride = sdk;
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey(sdk),
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            home: Scaffold(
              body: MediaQuery(
                data: MediaQueryData(textScaler: TextScaler.linear(scale)),
                child: Center(
                  child: SizedBox(
                    width: 200,
                    child: LabelOver(
                      label: label,
                      builder: (label) => TextField(
                        decoration: InputDecoration(labelText: label),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        final large = scale > 1;
        final words = find.text(label);
        final field = find.byType(TextField);
        expect(
          tester
              .renderObject<RenderParagraph>(
                find.descendant(of: words, matching: find.byType(RichText)),
              )
              .didExceedMaxLines,
          !large,
        );
        expect(
          find.descendant(of: field, matching: words),
          large ? findsNothing : findsOneWidget,
        );
        if (large) {
          expect(
            tester.getRect(words).bottom,
            lessThanOrEqualTo(tester.getRect(field).top),
          );
        }
        if (!large || sdk < 28) await tester.showKeyboard(field);
        await tester.pump();
        expect(tester.testTextInput.hasAnyClients, isTrue, reason: '$scale');
        final said = <SemanticsNode>[];
        bool visit(SemanticsNode node) {
          if (node.label.isNotEmpty) said.add(node);
          node.visitChildren(visit);
          return true;
        }

        visit(tester.binding.pipelineOwner.semanticsOwner!.rootSemanticsNode!);
        final alone = sdk < 28 && PlatformUiCapabilities.isAndroid;
        expect(said.map((node) => node.label), [
          if (alone) label,
          label,
        ], reason: '$scale on $sdk');
        expect(said.last, isSemantics(isTextField: true));
        if (alone) expect(said.first, isSemantics(isTextField: false));
      }
      semantics.dispose();
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}
