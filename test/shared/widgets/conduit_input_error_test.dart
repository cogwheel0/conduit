import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/conduit_input_styles.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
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
}
