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

  final name = find.byKey(const ValueKey<String>('folder-edit-name-field'));
  final overflow = find.byKey(
    const ValueKey<String>('folder-page-overflow-button'),
  );
  String typed(WidgetTester tester) =>
      tester.widget<TextField>(name).controller!.text;

  testWidgets('a refused folder edit is told of on the page, and its form comes '
      'back as it was filled in', (tester) async {
    final api = _FakeFolderApiService()..away = true;
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [Folder(id: 'work', name: 'Work')],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(overflow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    await tester.enterText(name, 'Renamed Work');
    final emoji = find.byKey(const ValueKey<String>('folder-emoji-field'));
    await tester.ensureVisible(emoji);
    await tester.enterText(emoji, '🔥');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(name, findsNothing);
    expect(find.textContaining('Unable to connect to server'), findsOneWidget);

    api.away = false;
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    expect(typed(tester), 'Renamed Work');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.lastUpdatedName, 'Renamed Work');
    expect(api.lastUpdatedMeta?['icon'], 'fire');
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a folder name that is taken keeps the form and what was typed', (
    tester,
  ) async {
    final api = _FakeFolderApiService();
    await tester.pumpWidget(
      _buildHarness(
        api: api,
        folders: const [
          Folder(id: 'work', name: 'Work'),
          Folder(id: 'home', name: 'Home'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(overflow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Folder'));
    await tester.pumpAndSettle();
    await tester.enterText(name, 'home');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(typed(tester), 'home');
    expect(find.text('The name “home” is already taken.'), findsOneWidget);
    expect(api.lastUpdatedName, isNull);

    await tester.enterText(name, 'Homework');
    await tester.pumpAndSettle();
    expect(find.text('The name “home” is already taken.'), findsNothing);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(name, findsNothing);
    expect(api.lastUpdatedName, 'Homework');
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
