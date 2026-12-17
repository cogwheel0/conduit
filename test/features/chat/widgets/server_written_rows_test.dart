import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/server_written_rows.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/utils/server_written_messages.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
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
      'tapped, then its result, whose links open', (tester) async {
    final opened = <String>[];
    await _pump(
      tester,
      ServerWrittenRows(
        rows: serverWrittenRows(_user(_report, serverWritten: 'subagent'))!,
        onLinkTap: (url, _) => opened.add(url),
      ),
    );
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
            duration: '2',
            body: '**not bold** [not a link](https://example.test/x)',
          ),
          ServerWrittenRow(
            kind: ServerWrittenKind.process,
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
}
