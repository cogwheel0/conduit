import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/markdown/markdown_compile_service.dart';
import 'package:conduit/shared/widgets/markdown/markdown_render_gate.dart';
import 'package:conduit/shared/widgets/markdown/renderer/chunked_block_column.dart';
import 'package:conduit/shared/widgets/markdown/renderer/conduit_markdown_widget.dart';
import 'package:conduit/shared/widgets/markdown/streaming_markdown_widget.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// Past the block threshold and, with ChunkedBlockColumn's default chunk
/// sizes (48 first, then 96 per frame), still two reveal frames; larger
/// documents only add layout time.
const int _largeParagraphCount = markdownChunkedPartInflationThreshold + 32;
const String _lastParagraph = 'Paragraph ${_largeParagraphCount - 1}';

String _manyParagraphs(int paragraphCount) {
  final buffer = StringBuffer();
  for (var index = 0; index < paragraphCount; index += 1) {
    buffer.writeln('Paragraph $index with some **bold** and `code` text.');
    buffer.writeln();
  }
  return buffer.toString();
}

Widget _harness(Widget child) {
  return ProviderScope(
    child: MaterialApp(
      theme: AppTheme.light(TweakcnThemes.t3Chat),
      localizationsDelegates: conduitLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: SizedBox(width: 400, child: child),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('large settled documents inflate blocks across frames', (
    tester,
  ) async {
    final prepared = prepareMarkdownContent(
      _manyParagraphs(_largeParagraphCount),
      streaming: false,
    );
    final document = compilePreparedMarkdownSync(prepared);
    check(
      document.blocks.length,
    ).isGreaterThan(markdownChunkedPartInflationThreshold);

    await tester.pumpWidget(
      _harness(ConduitMarkdownWidget(compiledDocument: document)),
    );

    final chunkedFinder = find.byType(ChunkedBlockColumn);
    check(tester.any(chunkedFinder)).isTrue();

    // First frame reveals only the initial chunk.
    final initiallyVisible = find.textContaining(
      'Paragraph 0 ',
      findRichText: true,
    );
    check(tester.any(initiallyVisible)).isTrue();
    check(
      tester.any(find.textContaining(_lastParagraph, findRichText: true)),
    ).isFalse();

    // Subsequent frames stream in the rest; settle bounds the reveal loop.
    await tester.pumpAndSettle();
    check(
      tester.any(find.textContaining(_lastParagraph, findRichText: true)),
    ).isTrue();
  });

  testWidgets('blocks read from their end come in from there, and stay as '
      'the others are laid out above them', (tester) async {
    await tester.pumpWidget(
      _harness(
        BlocksFromTheEnd(
          when: () => true,
          child: ChunkedBlockColumn(
            children: [
              for (var i = 0; i < 160; i++)
                StatefulBuilder(
                  key: i == 159 ? const ValueKey('last') : null,
                  builder: (_, _) => Text('block $i'),
                ),
            ],
          ),
        ),
      ),
    );
    check(tester.any(find.text('block 112'))).isTrue();
    check(tester.any(find.text('block 111'))).isFalse();
    final last = tester.state(find.byKey(const ValueKey('last')));

    await tester.pumpAndSettle();
    check(
      tester.getTopLeft(find.text('block 0')).dy,
    ).isLessThan(tester.getTopLeft(find.text('block 1')).dy);
    check(tester.state(find.byKey(const ValueKey('last')))).identicalTo(last);
  });

  testWidgets('small documents keep the single-frame column', (tester) async {
    final prepared = prepareMarkdownContent(
      _manyParagraphs(10),
      streaming: false,
    );
    final document = compilePreparedMarkdownSync(prepared);

    await tester.pumpWidget(
      _harness(ConduitMarkdownWidget(compiledDocument: document)),
    );

    check(tester.any(find.byType(ChunkedBlockColumn))).isFalse();
    check(
      tester.any(find.textContaining('Paragraph 9 ', findRichText: true)),
    ).isTrue();
  });

  testWidgets(
    'settled chat bodies chunk the display-part column',
    (tester) async {
      // The chat path splits a document into ONE display part per root block,
      // so per-part documents never cross ConduitMarkdownWidget's own block
      // threshold — the parts column itself must chunk (the 5.4s freeze).
      await tester.pumpWidget(
        _harness(
          StreamingMarkdownWidget(
            content: _manyParagraphs(_largeParagraphCount),
            isStreaming: false,
          ),
        ),
      );

      check(tester.any(find.byType(ChunkedBlockColumn))).isTrue();
      check(
        tester.any(find.textContaining('Paragraph 0 ', findRichText: true)),
      ).isTrue();
      check(
        tester.any(find.textContaining(_lastParagraph, findRichText: true)),
      ).isFalse();

      await tester.pumpAndSettle();
      check(
        tester.any(find.textContaining(_lastParagraph, findRichText: true)),
      ).isTrue();
    },
  );

  for (final (what, answerId) in [('stays', 'answer'), ('goes', 'other')]) {
    testWidgets('the text shown $what until ${answerId == 'answer' ? 'another '
        'version of its answer' : 'another answer in its place'} is prepared', (
      tester,
    ) async {
      final prepared = Completer<void>();
      late final MarkdownCompileService service;
      service = MarkdownCompileService(
        workerManager: WorkerManager(),
        debugPrepareContentOverride: (content, streaming) async {
          await prepared.future;
          return prepareMarkdownContent(content, streaming: streaming);
        },
        debugCompilePreparedOverride: (content) async =>
            service.compilePreparedSynchronously(content),
      );
      addTearDown(service.dispose);
      Future<void> show(String version, String answerId) => tester.pumpWidget(
        ProviderScope(
          overrides: [
            markdownCompileServiceProvider.overrideWithValue(service),
          ],
          child: _harness(
            StreamingMarkdownWidget(
              content: '$version\n\n${_manyParagraphs(160)}',
              isStreaming: false,
              stateScopeId: '$answerId|$version',
              answerId: answerId,
              debugTreatAsWidgetTest: false,
            ),
          ),
        ),
      );
      bool shows(String text) =>
          tester.any(find.textContaining(text, findRichText: true));
      await show('The first.', 'answer');
      await tester.pumpAndSettle();
      final last = tester.element(
        find.textContaining(_lastParagraph, findRichText: true).last,
      );

      await show('The second.', answerId);
      check(shows('The first.')).equals(answerId == 'answer');
      check(last.mounted).equals(answerId == 'answer');

      prepared.complete();
      await tester.pump();
      await tester.pump();
      check(shows('The second.')).isTrue();
      check(shows('The first.')).isFalse();
      await tester.pumpAndSettle();
    });
  }

  test('render gate tracks incomplete regions and notifies on edges', () {
    final gate = MarkdownRenderGate();
    var notifications = 0;
    gate.addListener(() => notifications += 1);

    check(gate.isComplete).isTrue();
    gate.markRegionIncomplete();
    check(gate.isComplete).isFalse();
    check(notifications).equals(1);

    // A second incomplete region does not re-notify (already incomplete).
    gate.markRegionIncomplete();
    check(notifications).equals(1);

    gate.markRegionComplete();
    check(gate.isComplete).isFalse();
    gate.markRegionComplete();
    check(gate.isComplete).isTrue();
    check(notifications).equals(2);
  });
}
