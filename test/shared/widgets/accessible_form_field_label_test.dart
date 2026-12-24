import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'an iOS settings row keeps room for its value beside a long label',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 300,
                // flex 9 lets the label claim almost the whole row.
                child: AccessibleFormField(
                  label: 'A very long connection name label for this row',
                  hint: 'value',
                  iosSettingsRow: true,
                  iosLabelFlex: 9,
                  controller: TextEditingController(),
                ),
              ),
            ),
          ),
        ),
      );

      // A starved value field overflows the row and reports an exception.
      expect(tester.takeException(), isNull);
      final field = tester.getSize(find.byType(EditableText));
      expect(field.width, greaterThanOrEqualTo(TouchTarget.minimum - 1));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  /// Every named node of a form with one field, in order.
  Future<List<SemanticsNode>> pumpField(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        home: Scaffold(
          body: ListView(
            children: [
              Semantics(
                explicitChildNodes: true,
                child: AccessibleFormField(
                  label: 'Code',
                  semanticLabel: 'Enter the code from your app',
                  isRequired: true,
                  iosSettingsRow: true,
                  controller: TextEditingController(),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    final said = <SemanticsNode>[];
    bool visit(SemanticsNode node) {
      if (node.label.isNotEmpty) said.add(node);
      node.visitChildren(visit);
      return true;
    }

    visit(tester.binding.pipelineOwner.semanticsOwner!.rootSemanticsNode!);
    return said;
  }

  // Named by its label, the field is one stop of a screen reader, and voice
  // control finds it by the name on the screen. That it is required is in the
  // words: TalkBack and VoiceOver are not told the flag.
  testWidgets(
    "a field's label is not a stop of its own beside the field",
    (tester) async {
      final semantics = tester.ensureSemantics();
      final said = await pumpField(tester);
      expect(said.map((node) => node.label), ['Code, Required field']);
      expect(
        said.single,
        isSemantics(isTextField: true, hint: 'Enter the code from your app'),
      );
      semantics.dispose();
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  // #2173: Android before version 9 has no place for a field's name.
  testWidgets('where Android cannot name a field, its label is said before '
      'it', (tester) async {
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    final semantics = tester.ensureSemantics();
    for (final (sdkInt, own) in [(27, true), (28, false)]) {
      PlatformUiCapabilities.debugAndroidSdkIntOverride = sdkInt;
      await tester.pumpWidget(const SizedBox());
      final said = await pumpField(tester);
      expect(said.map((node) => node.label), [
        if (own) 'Code, Required field',
        'Code, Required field',
      ], reason: 'API $sdkInt');
      expect(said.last, isSemantics(isTextField: true));
      if (own) {
        expect(
          said.first,
          isSemantics(isTextField: false, hint: 'Enter the code from your app'),
        );
      }
    }
    semantics.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
