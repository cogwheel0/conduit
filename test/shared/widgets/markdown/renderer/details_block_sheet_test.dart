import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/markdown/compiled_markdown_document.dart';
import 'package:conduit/shared/widgets/markdown/renderer/details_block_widget.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'reasoning sheet wraps body in SelectionArea and copies thinking text',
    (tester) async {
      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<Object?, Object?>?;
            copiedText = args?['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      const thinkingText = 'Step 1: check inputs.\nStep 2: compute result.';
      const detailsData = CompiledMarkdownDetailsData(
        summaryText: 'Thought for 4 seconds',
        bodyMarkdown: thinkingText,
        bodyStartIndex: 0,
        hasBody: true,
        kind: CompiledMarkdownDetailsKind.reasoning,
        type: 'reasoning',
        name: '',
        isDone: true,
        isPending: false,
        durationSeconds: 4,
        hasDuration: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(TweakcnThemes.conduit),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: MarkdownDetailsBlock(
              detailsData: detailsData,
              bodyBuilder: (context, data) => Text(data.bodyMarkdown),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('Thought for'));
      await tester.pumpAndSettle();

      check(find.byType(SelectionArea).evaluate()).isNotEmpty();

      final copyButton = find.byKey(
        const ValueKey<String>('reasoning-details-sheet-copy'),
      );
      check(copyButton.evaluate()).isNotEmpty();

      await tester.tap(copyButton);
      await tester.pump();
      check(copiedText).equals(thinkingText);

      // Flush the copy-confirmation reset timer before teardown.
      await tester.pump(const Duration(seconds: 3));
    },
  );
}
