import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/closes_for_chat.dart';
import 'package:conduit/shared/widgets/markdown/compiled_markdown_document.dart';
import 'package:conduit/shared/widgets/markdown/markdown_compile_service.dart';
import 'package:conduit/shared/widgets/markdown/renderer/chunked_block_column.dart';
import 'package:conduit/shared/widgets/markdown/renderer/conduit_markdown_widget.dart';
import 'package:conduit/shared/widgets/markdown/renderer/details_block_widget.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _harness(Widget child) => ProviderScope(
  child: MaterialApp(
    theme: AppTheme.light(TweakcnThemes.conduit),
    localizationsDelegates: conduitLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: child),
  ),
);

String _manyParagraphs(int count) {
  final buffer = StringBuffer();
  for (var i = 0; i < count; i++) {
    buffer.writeln('Paragraph $i with **bold** and `code`.');
    buffer.writeln();
  }
  return buffer.toString();
}

void main() {
  testWidgets(
    'reasoning sheet enables selection once settled and copies thinking text',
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

      const thinkingText = 'Step 1: check inputs.\n\nStep 2: compute result.';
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
        _harness(
          MarkdownDetailsBlock(
            detailsData: detailsData,
            bodyBuilder: (context, data) => ConduitMarkdownWidget(
              compiledDocument: compilePreparedMarkdownSync(
                prepareMarkdownContent(data.bodyMarkdown, streaming: false),
              ),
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
      check(
        ModalRoute.of(tester.element(copyButton))!.settings,
      ).isA<ClosesForChat>();

      await tester.tap(copyButton);
      await tester.pump();
      check(copiedText).equals(thinkingText);

      // Flush the copy-confirmation reset timer before teardown.
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets('a tool call in a thinking sheet has all of its output', (
    tester,
  ) async {
    const stored =
        '<details type="reasoning" done="true">\n'
        '<summary>Thought</summary>\n'
        'I read it.\n'
        '<details type="tool_calls" done="true" id="a5" name="read_log" '
        'result="wind &gt;5&#10;wind 3">\n'
        '<summary>Tool Executed</summary>\n'
        '</details>\n'
        '</details>';
    await tester.pumpWidget(
      _harness(
        ConduitMarkdownWidget(
          compiledDocument: compilePreparedMarkdownSync(
            prepareMarkdownContent(stored, streaming: false),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Thought'));
    await tester.pumpAndSettle();

    final call = tester
        .widgetList<MarkdownDetailsBlock>(find.byType(MarkdownDetailsBlock))
        .map((section) => section.detailsData)
        .singleWhere((data) => data.type == 'tool_calls');
    check(call.toolCallData!.resultText).equals('wind >5\nwind 3');
    check(call.bodyMarkdown).isEmpty();
  });

  testWidgets(
    'large settled reasoning sheet defers SelectionArea until chunked inflation completes',
    (tester) async {
      final bodyMarkdown = _manyParagraphs(
        markdownChunkedPartInflationThreshold + 32,
      );
      final compiled = compilePreparedMarkdownSync(
        prepareMarkdownContent(bodyMarkdown, streaming: false),
      );
      check(
        compiled.blocks.length,
      ).isGreaterThan(markdownChunkedPartInflationThreshold);

      final detailsData = CompiledMarkdownDetailsData(
        summaryText: 'Thought for 9 seconds',
        bodyMarkdown: bodyMarkdown,
        bodyStartIndex: 0,
        hasBody: true,
        kind: CompiledMarkdownDetailsKind.reasoning,
        type: 'reasoning',
        name: '',
        isDone: true,
        isPending: false,
        durationSeconds: 9,
        hasDuration: true,
      );

      await tester.pumpWidget(
        _harness(
          MarkdownDetailsBlock(
            detailsData: detailsData,
            bodyBuilder: (context, data) =>
                ConduitMarkdownWidget(compiledDocument: compiled),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('Thought for'));
      // Pump until the tracked sheet route mounts ChunkedBlockColumn (ThemedSheets
      // defers presentation by one frame for native chrome handoff).
      await tester.pump();
      await tester.pump();
      check(tester.any(find.byType(ChunkedBlockColumn))).isTrue();
      check(tester.any(find.byType(SelectionArea))).isFalse();

      // Once chunked inflation completes, SelectionArea turns on cleanly.
      await tester.pumpAndSettle();
      check(tester.any(find.byType(SelectionArea))).isTrue();
    },
  );

  testWidgets(
    'deferred heavy details sheet enables SelectionArea once streaming finishes',
    (tester) async {
      const detailsData = CompiledMarkdownDetailsData(
        summaryText: 'Thought for 2 seconds',
        bodyMarkdown: 'Working through options.',
        bodyStartIndex: 0,
        hasBody: true,
        kind: CompiledMarkdownDetailsKind.reasoning,
        type: 'reasoning',
        name: '',
        isDone: true,
        isPending: false,
        durationSeconds: 2,
        hasDuration: true,
      );

      Widget buildBlock({required bool deferHeavyContent}) => _harness(
        MarkdownDetailsBlock(
          detailsData: detailsData,
          deferHeavyContent: deferHeavyContent,
          bodyBuilder: (context, data) => ConduitMarkdownWidget(
            compiledDocument: compilePreparedMarkdownSync(
              prepareMarkdownContent(data.bodyMarkdown, streaming: false),
            ),
          ),
        ),
      );

      await tester.pumpWidget(buildBlock(deferHeavyContent: true));
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('Thought for'));
      await tester.pumpAndSettle();

      check(tester.any(find.byType(SelectionArea))).isFalse();

      // Streaming ends while the reasoning sheet is still open.
      await tester.pumpWidget(buildBlock(deferHeavyContent: false));
      await tester.pumpAndSettle();

      check(tester.any(find.byType(SelectionArea))).isTrue();
    },
  );
}
