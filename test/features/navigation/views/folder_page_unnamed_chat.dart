part of 'folder_page_test.dart';

void _unnamedChatTests() {
  testWidgets('a chat still called New Chat is listed in the app\'s language', (
    tester,
  ) async {
    tester.platformDispatcher.localesTestValue = const [Locale('de')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    // The page lists the folder's chats from the store.
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.chatsDao.upsertEnvelopeStub(
      id: 'unnamed',
      title: 'New Chat',
      createdAt: 1762560000,
      updatedAt: 1762560000,
      folderId: const Value('work'),
    );
    final container = _createContainer(
      api: _FakeFolderApiService(),
      folders: const [Folder(id: 'work', name: 'Work')],
      isAuthenticated: true,
      database: db,
      extraOverrides: [
        codeInterpreterOfferProvider.overrideWithValue(null),
        isOnlineProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();

    final tile = find.byKey(const ValueKey<String>('folder-chat-unnamed'));
    expect(
      find.descendant(of: tile, matching: find.text('Neuer Chat')),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
