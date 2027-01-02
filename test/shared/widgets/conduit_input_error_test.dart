import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/conduit_input_styles.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _error =
    'Bitte gib eine vollständige Webadresse ein, die mit http:// oder '
    'https:// beginnt, zum Beispiel https://example.com/artikel.';

void main() {
  final fields = <String, Widget Function(BuildContext, String?)>{
    'a form field': (_, error) =>
        ConduitInput(label: 'Titel', errorText: error),
    'a field with the form look': (context, error) => AdaptiveTextField(
      decoration: context.conduitInputStyles.standard(error: error),
    ),
    'a field without a look': (_, error) => AdaptiveTextField(
      decoration: InputDecoration(errorText: error, errorMaxLines: 20),
    ),
  };

  for (final MapEntry(key: name, value: build) in fields.entries) {
    testWidgets(
      '$name says all of why it is refused below it, aloud too, and keeps the '
      'keyboard',
      (tester) async {
        late ConduitThemeExtension theme;
        Future<void> pump(String? error) => tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            home: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(3.1)),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: SizedBox(
                    // Twice a phone's: the test font's letters are twice as wide.
                    width: 640,
                    child: Builder(
                      builder: (context) {
                        theme = context.conduitTheme;
                        return build(context, error);
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await pump(null);
        await tester.enterText(find.byType(EditableText), 'Garten');
        final editable = tester.state<EditableTextState>(
          find.byType(EditableText),
        );
        await pump(_error);
        await tester.pumpAndSettle();

        expect(find.text(_error), findsOneWidget);
        expect(
          tester.getTopLeft(find.text(_error)).dy,
          greaterThanOrEqualTo(
            tester.getBottomLeft(find.byType(EditableText)).dy,
          ),
        );
        final said = tester.renderObject<RenderParagraph>(
          find.descendant(
            of: find.text(_error),
            matching: find.byType(RichText),
          ),
        );
        expect(said.didExceedMaxLines, isFalse);
        expect(said.size.width, lessThanOrEqualTo(640));
        expect(said.text.style?.color, theme.error);
        expect(
          tester.getSemantics(find.text(_error)),
          isSemantics(label: _error, isTextField: false),
        );
        if (PlatformUiCapabilities.isIOS) {
          expect(
            tester.getSemantics(find.text(_error)),
            isSemantics(isLiveRegion: true),
          );
        }
        if (name == 'a form field') {
          expect(
            find.semantics.byPredicate(
              (node) =>
                  node.label == 'Titel' && node.flagsCollection.isTextField,
            ),
            findsOne,
          );
        }

        void keepsKeyboard() {
          expect(
            tester.state<EditableTextState>(find.byType(EditableText)),
            same(editable),
          );
          expect(editable.widget.focusNode.hasFocus, isTrue);
        }

        keepsKeyboard();
        await pump(null);
        await tester.pumpAndSettle();
        expect(find.text(_error), findsNothing);
        keepsKeyboard();
        expect(tester.takeException(), isNull);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );
  }

  // Five lines in the test font, two in a real one: a file before this one can have
  // loaded that.
  const hint = 'Dein Standard (durch Kommas getrennt)';
  final hinted =
      <String, Widget Function(ValueChanged<String>, ValueChanged<String>)>{
        'a form field': (typed, submitted) =>
            ConduitInput(hint: hint, onChanged: typed, onSubmitted: submitted),
        'a field': (typed, submitted) => AdaptiveTextField(
          placeholder: hint,
          onChanged: typed,
          onSubmitted: submitted,
        ),
        'a field that is checked': (typed, submitted) => AccessibleFormField(
          hint: hint,
          onChanged: typed,
          onSubmitted: submitted,
        ),
      };
  for (final MapEntry(key: name, value: build) in hinted.entries) {
    testWidgets(
      'at a large text size $name shows its hint whole, and still takes one line',
      (tester) async {
        String? typed;
        String? submitted;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            home: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(3.1)),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: SizedBox(
                    width: 620,
                    child: build(
                      (value) => typed = value,
                      (value) => submitted = value,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        final box = find.byType(
          PlatformUiCapabilities.isIOS ? CupertinoTextField : TextField,
        );
        final shown = tester.renderObject<RenderParagraph>(
          find.descendant(
            of: find.textContaining(hint),
            matching: find.byType(RichText),
          ),
        );
        expect(shown.didExceedMaxLines, isFalse);
        expect(shown.size.height, greaterThan(1.5 * 16 * 3.1));
        expect(shown.size.width, lessThanOrEqualTo(620));
        final field = tester.getRect(box);
        final hintBox = tester.getRect(find.textContaining(hint));
        expect(hintBox.top, greaterThanOrEqualTo(field.top));
        expect(hintBox.bottom, lessThanOrEqualTo(field.bottom));

        await tester.enterText(find.byType(EditableText), 'Ende,\nStopp');
        expect(typed, 'Ende,Stopp');
        await tester.pumpAndSettle();
        expect(tester.getSize(box).height, lessThan(field.height));
        await tester.testTextInput.receiveAction(TextInputAction.done);
        expect(submitted, 'Ende,Stopp');
        expect(
          tester.testTextInput.setClientArgs!['inputAction'],
          'TextInputAction.done',
        );
        expect(tester.takeException(), isNull);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );
  }

  for (final (what, field) in [
    (
      'a hidden password',
      const AdaptiveTextField(placeholder: hint, obscureText: true),
    ),
    (
      'a field of a fixed height',
      const AdaptiveTextField(placeholder: hint, wrapsHint: false),
    ),
  ]) {
    testWidgets(
      'at a large text size $what keeps one line',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            home: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(3.1)),
              child: Scaffold(body: Center(child: field)),
            ),
          ),
        );
        final box = find.byType(EditableText);
        expect(tester.widget<EditableText>(box).maxLines, 1);
        final height = tester.getSize(box).height;
        await tester.enterText(box, 'Garten');
        await tester.pump();
        expect(tester.getSize(box).height, height);
        expect(tester.takeException(), isNull);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );
  }

  testWidgets(
    'at a large text size a dialog that asks for a line shows its hint whole',
    (tester) async {
      tester.view.physicalSize = const Size(500, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late BuildContext page;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(3.1)),
            child: child!,
          ),
          // A dialog has the app's text size, not that of a page which limits its own.
          home: MediaQuery.withNoTextScaling(
            child: Builder(
              builder: (context) {
                page = context;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      const words = 'Strg+A, Alt+Tab, Cmd+C';
      final answer = AdaptiveAlertDialog.inputShow(
        context: page,
        title: 'Taste',
        input: const AdaptiveAlertDialogInput(placeholder: words),
        actions: [AlertAction(title: 'OK', onPressed: () {})],
      );
      await tester.pumpAndSettle();
      final shown = tester.renderObject<RenderParagraph>(
        find.descendant(of: find.text(words), matching: find.byType(RichText)),
      );
      expect(shown.didExceedMaxLines, isFalse);
      expect(shown.size.height, greaterThan(1.5 * 16 * 3.1));
      final box = tester.getRect(
        find.byType(
          PlatformUiCapabilities.isIOS ? CupertinoTextField : TextField,
        ),
      );
      final inside = tester.getRect(find.text(words));
      expect(inside.top, greaterThanOrEqualTo(box.top));
      expect(inside.bottom, lessThanOrEqualTo(box.bottom));
      await tester.enterText(find.byType(EditableText), 'Cmd+\nC');
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(await answer, 'Cmd+C');
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
}
