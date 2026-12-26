import 'package:checks/checks.dart';
import 'package:conduit/features/terminal/widgets/long_terminal_text.dart';
import 'package:conduit/features/terminal/widgets/terminal_files_section.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A terminal's text file in its dialog.
void main() {
  final lines = [
    for (var i = 0; i < 20000; i++) i.isEven ? 'High water $i' : '',
  ].join('\n');

  late String? clipboard;
  late String? refusal;

  Future<void> open(WidgetTester tester, String text) async {
    clipboard = null;
    refusal = null;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          if (refusal case final message?) {
            throw PlatformException(code: 'error', message: message);
          }
          clipboard = (call.arguments as Map)['text'] as String?;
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
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(TweakcnThemes.conduit),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showTerminalFileDialog(
              context,
              title: 'tides.log',
              path: '/srv/tides.log',
              preview: TerminalFileReadResult(
                fileName: 'tides.log',
                contentType: 'text/plain',
                text: text,
              ),
              onDownload: () {},
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  int made(WidgetTester tester) => tester
      .widgetList<Text>(
        find.descendant(of: find.byType(ListView), matching: find.byType(Text)),
      )
      .fold(0, (sum, text) => sum + text.data!.length);

  testWidgets('a short file is one text, with nothing beside it', (
    tester,
  ) async {
    await open(tester, 'High water\n' * 100);
    expect(find.byType(SelectableText), findsOne);
    expect(find.byType(LongTerminalText), findsNothing);
    expect(find.text('Copy'), findsNothing);
  });

  for (final (name, text) in [
    ('of many lines', lines),
    ('of one line', 'high-water,' * 400000),
  ]) {
    testWidgets('of a long file $name only what is shown is made, and Copy '
        'takes all of it', (tester) async {
      await open(tester, text);
      check(made(tester)).isGreaterThan(0);
      check(made(tester)).isLessThan(10000);
      await tester.drag(find.byType(ListView), const Offset(0, -3000));
      await tester.pumpAndSettle();
      check(made(tester)).isGreaterThan(0);
      check(made(tester)).isLessThan(10000);

      await tester.tap(find.text('Copy'));
      await tester.pump();
      check(clipboard == text).isTrue();
      expect(find.text('Copied'), findsOne);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('Copy'), findsOne);

      for (final (message, words) in [
        (
          'android.os.TransactionTooLargeException: data parcel size '
              '10485860 bytes',
          'This file is too long to copy. Download it instead.',
        ),
        ('Not allowed', 'Something went wrong. Please try again.'),
      ]) {
        refusal = message;
        await tester.tap(find.text('Copy'));
        await tester.pump();
        expect(find.text('Copied'), findsNothing);
        expect(find.text(words), findsOne);
      }
    });
  }

  testWidgets('what is selected of a long file is copied with its line breaks, '
      'and nothing offers to select all', (tester) async {
    await open(tester, lines);
    await tester.longPressAt(
      tester.getTopLeft(find.textContaining('High water').first) +
          const Offset(12, 8),
    );
    await tester.pumpAndSettle();
    // The menu's and the button.
    expect(find.text('Copy'), findsExactly(2));
    expect(find.text('Select all'), findsNothing);

    // To where the second piece begins.
    final pieces = find.descendant(
      of: find.byType(ListView),
      matching: find.byType(Text),
    );
    for (var turn = 0; pieces.evaluate().length < 2 && turn < 100; turn++) {
      await tester.drag(find.byType(ListView), const Offset(0, -200));
      await tester.pumpAndSettle();
    }
    final region = tester.state<SelectableRegionState>(
      find.byType(SelectableRegion),
    );
    region.selectAll(SelectionChangedCause.toolbar);
    await tester.pumpAndSettle();
    final items = region.contextMenuButtonItems;
    items
        .firstWhere((item) => item.type == ContextMenuButtonType.copy)
        .onPressed!();
    await tester.pumpAndSettle();
    // More than one piece, joined as the file has them.
    check(clipboard!.length).isGreaterThan(2100);
    check(lines).startsWith(clipboard!);

    clipboard = null;
    region.clearSelection();
    Actions.invoke(
      tester.element(find.textContaining('High water').first),
      const SelectAllTextIntent(SelectionChangedCause.keyboard),
    );
    region.contextMenuButtonItems
        .where((item) => item.type == ContextMenuButtonType.copy)
        .forEach((item) => item.onPressed!());
    await tester.pumpAndSettle();
    check(clipboard).isNull();
  });

  testWidgets('a NUL character in a long file is copied as it is, and one '
      'outside the basic plane', (tester) async {
    final text = [
      for (var i = 0; i < 20000; i++)
        '\u{10000}High\u0000water $i\u0000\u{10000}',
    ].join('\n');
    await open(tester, text);
    // To where the second piece begins.
    final pieces = find.descendant(
      of: find.byType(ListView),
      matching: find.byType(Text),
    );
    for (var turn = 0; pieces.evaluate().length < 2 && turn < 100; turn++) {
      await tester.drag(find.byType(ListView), const Offset(0, -200));
      await tester.pumpAndSettle();
    }
    final region = tester.state<SelectableRegionState>(
      find.byType(SelectableRegion),
    );
    region.selectAll(SelectionChangedCause.toolbar);
    await tester.pumpAndSettle();
    region.contextMenuButtonItems
        .firstWhere((item) => item.type == ContextMenuButtonType.copy)
        .onPressed!();
    await tester.pumpAndSettle();
    check(clipboard!.length).isGreaterThan(2100);
    check(text).contains(clipboard!);
  });
}
