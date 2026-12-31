part of 'note_editor_permissions_test.dart';

/// A notice that comes while a note is open moves no line of it.
void _stillCases({
  required AppDatabase Function() db,
  required Future<void> Function(Map<String, dynamic> note) store,
  required Future<Object?> Function(WidgetTester tester, _DetailApi api) pump,
}) {
  final md = [for (var i = 0; i < 40; i++) 'Line $i of the walk'].join('\n\n');
  final notice = find.byKey(const ValueKey<String>('note-access-notice'));
  final text = find.byType(FleatherEditor);

  for (final offset in [0.0, 300.0]) {
    testWidgets('why a change was refused lies over the page: the text stays, '
        'scrolled by $offset, and its end comes clear of it', (tester) async {
      final api = _DetailApi(detail: _noteJson(writeAccess: true, md: md));
      await store(_noteJson(writeAccess: true, md: md));
      await pump(tester, api);
      final top = tester.getTopLeft(text);
      await tester.dragFrom(const Offset(400, 400), Offset(0, -offset));
      await tester.pumpAndSettle();
      expect(top.dy - tester.getTopLeft(text).dy, offset == 0 ? 0 : greaterThan(200));
      expect(notice, findsNothing);

      tester
          .widget<FleatherEditor>(text)
          .controller
          .replaceText(0, 0, 'unsaved ');
      await tester.pump();
      final before = tester.getTopLeft(text);
      await db().notesDao.storeNoteAccessProjection(
        'note-1',
        writeAccess: false,
      );
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 50));
      expect(notice, findsOneWidget);
      expect(tester.getTopLeft(text), before);
      expect(
        tester.getRect(notice).bottom,
        lessThan(tester.getSize(find.byType(NoteEditorPage)).height),
      );
      final discard = find.byKey(const ValueKey<String>('note-discard-draft'));
      expect(discard.hitTestable(), findsOneWidget);

      await tester.dragFrom(const Offset(400, 300), const Offset(0, -9000));
      await tester.pumpAndSettle();
      final end = tester.getRect(text);
      expect(end.bottom, lessThanOrEqualTo(tester.getRect(notice).top));

      // Answered, it says only that the note can be read, and the text stays again.
      await tester.tap(discard);
      await tester.pumpAndSettle();
      expect(discard, findsNothing);
      expect(tester.getRect(text), end);
    });
  }

  testWidgets('that a note can only be read is above it from the opening on', (
    tester,
  ) async {
    await store(_noteJson(writeAccess: false, md: md));
    await pump(tester, _DetailApi(detail: _noteJson(writeAccess: false, md: md)));
    expect(
      tester.getRect(notice).bottom,
      lessThanOrEqualTo(tester.getTopLeft(text).dy),
    );
  });
}
