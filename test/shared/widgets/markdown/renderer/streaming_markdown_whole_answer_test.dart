/// An answer's text is on screen as soon as its row is, and all of it is in
/// the frame its answer ends in: anything later moves what stands below it.
library;

import 'package:checks/checks.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/markdown/streaming_markdown_widget.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Too long to be prepared in the frame while it streams.
String _answer(int paragraphs) => [
  for (var i = 0; i < paragraphs; i++)
    'Paragraph $i: the tide comes in slowly over the flat sand and turns.',
].join('\n\n');

void main() {
  Future<void> show(
    WidgetTester tester,
    String content, {
    required bool streaming,
  }) => tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        home: Scaffold(
          body: SingleChildScrollView(
            child: StreamingMarkdownWidget(
              content: content,
              isStreaming: streaming,
              stateScopeId: 'answer',
              // As in the app: long text is prepared off the frame.
              debugTreatAsWidgetTest: false,
            ),
          ),
        ),
      ),
    ),
  );

  Future<void> leave(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    // The workers' idle time.
    await tester.pump(const Duration(minutes: 1));
  }

  testWidgets('a running answer built anew shows its text at once', (
    tester,
  ) async {
    await show(tester, _answer(20), streaming: true);

    check(tester.any(find.textContaining('Paragraph 19:'))).isTrue();
    await leave(tester);
  });

  testWidgets('the frame an answer ends in holds its last words', (
    tester,
  ) async {
    await show(tester, _answer(20), streaming: true);
    check(tester.any(find.textContaining('Paragraph 22:'))).isFalse();

    await show(tester, _answer(23), streaming: false);

    check(tester.any(find.textContaining('Paragraph 22:'))).isTrue();
    await leave(tester);
  });
}
