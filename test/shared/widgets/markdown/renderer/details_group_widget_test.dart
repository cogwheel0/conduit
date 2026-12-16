import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/assistant_detail_header.dart';
import 'package:conduit/shared/widgets/markdown/renderer/details_block_widget.dart';
import 'package:conduit/shared/widgets/markdown/renderer/details_group_widget.dart';
import 'package:conduit/shared/widgets/markdown/streaming_markdown_widget.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Reasoning, tool calls and code-interpreter runs with nothing between them,
/// drawn as one group (`MarkdownDetailsGroup`).
void main() {
  String think({bool done = true, String body = 'Which harbour?'}) =>
      '<details type="reasoning" done="$done"${done ? ' duration="2"' : ''}>\n'
      '<summary>${done ? 'Thought for 2 seconds' : 'Thinking…'}</summary>\n'
      '$body\n</details>\n\n';
  String tool(String name, {String? status, bool done = true}) =>
      '<details type="tool_calls" done="$done" id="call_$name" name="$name" '
      'arguments="{}"${status == null ? '' : ' status="$status"'}'
      '${done ? ' result="&quot;ok&quot;"' : ''}>\n'
      '<summary>Tool Executed</summary>\n</details>\n\n';

  Widget harness(String content, {bool streaming = true}) => ProviderScope(
    child: MaterialApp(
      theme: AppTheme.light(TweakcnThemes.t3Chat),
      localizationsDelegates: conduitLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: StreamingMarkdownWidget(
            content: content,
            isStreaming: streaming,
            stateScopeId: 'message-1',
          ),
        ),
      ),
    ),
  );

  void reduceMotion(WidgetTester tester) {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
  }

  final groupHeader = find.descendant(
    of: find.byType(MarkdownDetailsGroup),
    matching: find.byType(AssistantDetailHeader),
  );

  // A section's row is drawn when its header is; the group also builds each
  // section once, empty, for its embeds.
  Finder row(bool Function(MarkdownDetailsBlock block) test) => find.descendant(
    of: find.byWidgetPredicate(
      (widget) => widget is MarkdownDetailsBlock && test(widget),
    ),
    matching: find.byType(AssistantDetailHeader),
  );

  testWidgets('the header is a button that says whether the group is open', (
    tester,
  ) async {
    reduceMotion(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      harness('${think()}${tool('web_search')}Done.', streaming: false),
    );

    expect(
      tester.getSemantics(groupHeader.first),
      containsSemantics(isButton: true, hasExpandedState: true),
    );
    expect(
      tester.getSemantics(groupHeader.first),
      isNot(containsSemantics(isExpanded: true)),
    );

    await tester.tap(groupHeader.first);
    await tester.pumpAndSettle();

    expect(
      tester.getSemantics(groupHeader.first),
      containsSemantics(isButton: true, isExpanded: true),
    );
    semantics.dispose();
  });

  testWidgets('an open group stays open while it grows and its header '
      'changes', (tester) async {
    reduceMotion(tester);
    await tester.pumpWidget(harness('${think()}${tool('web_search')}'));
    await tester.tap(groupHeader.first);
    await tester.pumpAndSettle();
    expect(row((block) => block.detailsData.name == 'web_search'), findsOne);

    await tester.pumpWidget(
      harness(
        '${think()}${tool('web_search')}'
        '${think(done: false, body: 'Comparing')}${tool('fetch_page')}',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(MarkdownDetailsGroup), findsOne);
    expect(row((block) => block.detailsData.name == 'web_search'), findsOne);
    expect(row((block) => block.detailsData.name == 'fetch_page'), findsOne);
  });

  testWidgets('a call waiting on the user is not hidden in a closed group', (
    tester,
  ) async {
    reduceMotion(tester);
    await tester.pumpWidget(
      harness(
        '${think()}${tool('web_search')}'
        '${tool('send_mail', status: 'pending', done: false)}',
      ),
    );

    bool waiting(MarkdownDetailsBlock block) =>
        block.detailsData.status == 'pending';
    expect(row(waiting), findsOne);
    expect(
      row((block) => block.detailsData.name == 'web_search'),
      findsNothing,
    );

    await tester.tap(groupHeader.first);
    await tester.pumpAndSettle();

    expect(row(waiting), findsOne);
    expect(row((block) => block.detailsData.name == 'web_search'), findsOne);
  });

  testWidgets('reasoning rows with the same summary open independently', (
    tester,
  ) async {
    reduceMotion(tester);
    await tester.pumpWidget(
      harness(
        '${think(done: false, body: 'First reasoning block')}'
        '${think(done: false, body: 'Second reasoning block')}',
      ),
    );
    await tester.tap(groupHeader.first);
    await tester.pumpAndSettle();

    Finder reasoning(String body) =>
        row((block) => block.detailsData.bodyMarkdown.contains(body));
    await tester.tap(reasoning('First reasoning block'));
    await tester.pumpAndSettle();

    expect(find.text('First reasoning block'), findsOne);
    expect(find.text('Second reasoning block'), findsNothing);

    await tester.tap(reasoning('Second reasoning block'));
    await tester.pumpAndSettle();

    expect(find.text('First reasoning block'), findsOne);
    expect(find.text('Second reasoning block'), findsOne);
  });
}
