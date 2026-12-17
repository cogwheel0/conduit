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
    'Anemones close when the water leaves.';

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
      'tapped, then its result', (tester) async {
    await _pump(
      tester,
      serverWrittenRowsFor(_user(_report, serverWritten: 'subagent'))!,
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
  });

  testWidgets('a link in an opened report opens', (tester) async {
    final opened = <String>[];
    const linked =
        '[ASYNC SUBAGENT COMPLETE - deleg_1]\n'
        'Title: Tide pool facts\n'
        'Original task: Write the tide pool report\n'
        'Subagent chat: chat-sub-1\n'
        'Status: completed   Duration: 12.3s\n'
        '--- RESULT ---\n'
        '[Download report](https://example.test/tide-report)';
    final message = _user(linked, serverWritten: 'subagent');
    await _pump(
      tester,
      ServerWrittenRows(
        rows: serverWrittenRows(message)!,
        onLinkTap: (url, _) => opened.add(url),
      ),
    );
    await tester.tap(find.textContaining('Sub-agent finished'));
    await tester.pumpAndSettle();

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
}
