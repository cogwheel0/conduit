part of 'folder_page_test.dart';

void _editIconTests() {
  testWidgets('a folder edited without a look at its icon keeps it', (
    tester,
  ) async {
    final api = _FakeFolderApiService();
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [Folder(id: 'work', name: 'Work')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('folder-page-overflow-button')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey<String>('folder-edit-name-field')),
      'Renamed Work',
    );
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.lastUpdatedName, 'Renamed Work');
    expect(api.lastUpdatedMeta?['icon'], 'briefcase');
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a folder edit closes its form with Save, and says so when it '
      'is refused', (tester) async {
    final api = _FakeFolderApiService()..away = true;
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [Folder(id: 'work', name: 'Work')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('folder-page-overflow-button')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    final name = find.byKey(const ValueKey<String>('folder-edit-name-field'));
    await tester.enterText(name, 'Renamed Work');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(name, findsNothing);
    expect(find.textContaining('Unable to connect to server'), findsOneWidget);
    expect(find.text('Renamed Work'), findsNothing);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
