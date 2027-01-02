import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';

/// That [sheet], open with something filled in, asks before a pull, and a tap
/// [beside] it, throw that away: Keep Editing leaves it, Discard closes it.
Future<void> expectSheetAsks(
  WidgetTester tester,
  Finder sheet, {
  bool beside = true,
}) async {
  final l10n = AppLocalizations.of(tester.element(sheet))!;
  Future<void> pull() async {
    await tester.flingFrom(
      tester.getRect(sheet).topCenter + const Offset(0, 12),
      const Offset(0, 500),
      1500,
    );
    await tester.pumpAndSettle();
  }

  Future<void> answer(String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  if (beside) {
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await answer(l10n.workspaceEditorKeepEditing);
    expect(sheet, findsOneWidget);
  }
  await pull();
  await answer(l10n.workspaceEditorKeepEditing);
  expect(sheet, findsOneWidget);
  await pull();
  await answer(l10n.workspaceEditorDiscardConfirm);
  expect(sheet, findsNothing);
}
