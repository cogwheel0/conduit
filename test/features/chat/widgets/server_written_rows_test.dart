import 'dart:ui' show SemanticsAction;

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/server_written_rows.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey, SystemChannels;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

ChatMessage _user(String content, {String? serverWritten}) => ChatMessage(
  id: 'm-1',
  role: 'user',
  content: content,
  timestamp: DateTime.utc(2026, 12, 1),
  serverWritten: serverWritten,
  // As Open WebUI's `meta` pairs a report's delegation with its chat.
  serverWrittenChats: const {'deleg_1': 'chat-sub-1'},
);

// As subagents.py writes a report.
const _report =
    '[ASYNC SUBAGENT COMPLETE - deleg_1]\n'
    'Title: Tide pool facts\n'
    'Original task: List three facts about tide pools\n'
    'Subagent chat: chat-sub-1\n'
    'Status: completed   Duration: 12.3s\n'
    '--- RESULT ---\n'
    'Anemones close when the water leaves. '
    '[Download report](https://example.test/tide-report)';

Future<void> _pump(WidgetTester tester, Widget child) => tester.pumpWidget(
  ProviderScope(
    child: MaterialApp(
      theme: AppTheme.light(TweakcnThemes.t3Chat),
      localizationsDelegates: conduitLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: child),
    ),
  ),
);

void main() {
  test('only a message the server wrote is drawn as rows', () {
    check(serverWrittenRowsFor(_user('Water the ferns'))).isNull();
    for (final (kind, content) in [
      ('subagent', _report),
      ('timer', 'Water the ferns'),
      (
        'message',
        '<message from="chat-2" title="Garden log">\nThe build is green.\n</message>',
      ),
    ]) {
      check(
        serverWrittenRowsFor(_user(content, serverWritten: kind)),
        because: kind,
      ).isNotNull();
    }
  });

  testWidgets('a sub-agent\'s report is a quiet line, collapsed until '
      'tapped, then its result, whose links open, and its Thread', (
    tester,
  ) async {
    final opened = <String>[];
    final threads = <String>[];
    await _pump(
      tester,
      ServerWrittenRows(
        rows: serverWrittenRows(_user(_report, serverWritten: 'subagent'))!,
        onLinkTap: (url, _) => opened.add(url),
        onOpenChat: (row) => threads.add(row.chatId!),
      ),
    );
    check(find.text('Thread').evaluate()).isEmpty();
    check(
      find.textContaining('Sub-agent finished · Tide pool facts').evaluate(),
    ).isNotEmpty();
    check(find.textContaining('Anemones close', findRichText: true).evaluate())
        .isEmpty();

    await tester.tap(find.textContaining('Sub-agent finished'));
    await tester.pumpAndSettle();
    check(find.textContaining('Anemones close', findRichText: true).evaluate())
        .isNotEmpty();

    await tester.tapOnText(find.textRange.ofSubstring('Download report'));
    check(opened).deepEquals(['https://example.test/tide-report']);

    // The sub-agent's own chat, as the web's "Open thread".
    await tester.tap(find.text('Thread'));
    check(threads).deepEquals(['chat-sub-1']);
  });

  testWidgets('a report with no result still opens, to its Thread', (
    tester,
  ) async {
    final threads = <String>[];
    final empty = _report.substring(0, _report.indexOf('--- RESULT ---') + 15);
    await _pump(
      tester,
      ServerWrittenRows(
        rows: serverWrittenRows(_user(empty, serverWritten: 'subagent'))!,
        onOpenChat: (row) => threads.add(row.chatId!),
      ),
    );
    await tester.tap(find.textContaining('Sub-agent finished'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Thread'));
    check(threads).deepEquals(['chat-sub-1']);
  });

  testWidgets('a screen reader opens Thread with its own tap', (tester) async {
    final semantics = tester.ensureSemantics();
    final threads = <String>[];
    await _pump(
      tester,
      ServerWrittenRows(
        rows: serverWrittenRows(_user(_report, serverWritten: 'subagent'))!,
        onOpenChat: (row) => threads.add(row.chatId!),
      ),
    );
    await tester.tap(find.textContaining('Sub-agent finished'));
    await tester.pumpAndSettle();

    final node = tester.getSemantics(find.bySemanticsLabel('Thread'));
    check(node.getSemanticsData().hasAction(SemanticsAction.tap)).isTrue();
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await tester.pump();
    check(threads).deepEquals(['chat-sub-1']);
    semantics.dispose();
  });

  testWidgets('a report opens from the keyboard', (tester) async {
    await _pump(
      tester,
      serverWrittenRowsFor(_user(_report, serverWritten: 'subagent'))!,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    check(find.textContaining('Anemones close', findRichText: true).evaluate())
        .isNotEmpty();
  });

  testWidgets('a command\'s result is a quiet line with its exit code, that '
      'opens to its output as written, or No output', (tester) async {
    await _pump(
      tester,
      const ServerWrittenRows(
        rows: [
          ServerWrittenRow(
            kind: ServerWrittenKind.process,
            outcome: SubAgentOutcome.failed,
            title: 'cd survey\nmake report',
            body: '**not bold** [not a link](https://example.test/x)',
            exitCode: 2,
          ),
          ServerWrittenRow(
            kind: ServerWrittenKind.process,
            outcome: SubAgentOutcome.lost,
            title: 'tail -f log',
          ),
        ],
      ),
    );
    final failed = find.textContaining(
      'Command failed · cd survey make report · 2',
    );
    final lost = find.textContaining('Command lost · tail -f log');
    check(failed.evaluate()).isNotEmpty();
    check(lost.evaluate()).isNotEmpty();

    await tester.tap(failed);
    await tester.tap(lost);
    await tester.pumpAndSettle();
    check(
      find.text('**not bold** [not a link](https://example.test/x)').evaluate(),
    ).isNotEmpty();
    check(find.text('No output').evaluate()).isNotEmpty();
  });

  // A long output scrolls in a box of its own, so the answer below stays in
  // reach; a short one is as tall as it is.
  testWidgets('a command\'s opened output: a long one is a box of the same '
      'height however long; a short one fits', (
    tester,
  ) async {
    Future<double> opened(String output) async {
      await _pump(
        tester,
        ServerWrittenRows(
          key: UniqueKey(),
          rows: [
            ServerWrittenRow(
              kind: ServerWrittenKind.process,
              outcome: SubAgentOutcome.finished,
              title: 'make survey-report',
              body: output,
            ),
          ],
        ),
      );
      await tester.tap(find.textContaining('Command finished'));
      await tester.pumpAndSettle();
      return tester.getSize(find.byType(ServerWrittenRows)).height;
    }

    String rows(int count) => [
      for (var i = 0; i < count; i++) 'row ${'$i'.padLeft(5, '0')}',
    ].join('\n');

    final long = await opened(rows(3000));
    final longer = await opened(rows(6000));
    check(longer).equals(long);
    final short = await opened('Wrote 3 rows.');
    check(short).isLessThan(long);
    check(find.text('Wrote 3 rows.').evaluate()).isNotEmpty();
  });

  testWidgets('a drag in a command\'s output scrolls it, and past its end '
      'scrolls the page around it', (tester) async {
    final page = ScrollController();
    addTearDown(page.dispose);
    await _pump(
      tester,
      ListView(
        controller: page,
        children: [
          CommandOutputBox(
            output: [for (var i = 0; i < 60; i++) 'buoy $i'].join('\n'),
          ),
          const SizedBox(height: 2000),
        ],
      ),
    );
    final box = find.descendant(
      of: find.byType(CommandOutputBox),
      matching: find.byType(Scrollable),
    );
    final output = tester.state<ScrollableState>(box).position;
    await tester.drag(box, const Offset(0, -2000));
    await tester.pumpAndSettle();
    check(output.pixels).equals(output.maxScrollExtent);
    check(page.offset).isGreaterThan(0);
  });

  // A selection copies the output as the program printed it, all of it:
  // its line breaks, blank lines and long lines, short or long.
  testWidgets('copying a command\'s output gives all its text as printed', (
    tester,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    Future<String?> copyAll(String output) async {
      copied = null;
      await _pump(tester, CommandOutputBox(key: UniqueKey(), output: output));
      // The text registers for selection a frame after it is laid out.
      await tester.pump();
      final region = tester.state<SelectableRegionState>(
        find.byType(SelectableRegion),
      );
      region.selectAll();
      await tester.pump();
      region.contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!();
      await tester.pump();
      return copied;
    }

    const short = 'Wrote 3 rows.\n\n  indented\nDone.';
    check(await copyAll(short)).equals(short);
    final long = [
      'header',
      '',
      '${'x' * 999}😀${'x' * 200}',
      '',
      for (var i = 0; i < 3000; i++) 'row $i',
    ].join('\n');
    check(await copyAll(long)).equals(long);
  });

  // Past the server's default limit (with its limit turned off), the box
  // shows the end, from a line's start.
  test('an output past 100,000 characters shows its end', () {
    final output = [for (var i = 0; i < 20000; i++) 'row $i'].join('\n');
    final shown = CommandOutputBox.shown(output);
    check(shown.length).isLessOrEqual(CommandOutputBox.shownAtMost + 2);
    check(shown).startsWith('…\nrow ');
    check(shown).endsWith('row 19999');
    check(output.endsWith(shown.substring(2))).isTrue();
    check(CommandOutputBox.shown('Wrote 3 rows.')).equals('Wrote 3 rows.');
  });
}
