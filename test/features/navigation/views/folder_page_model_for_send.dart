part of 'folder_page_test.dart';

/// Which model a message sent in a folder takes when none is picked yet, and
/// whose draft a model picked there is for.
void modelForSendTests() {
  final l10n = lookupAppLocalizations(const Locale('en'));
  const byDefault = Model(id: 'tide', name: 'Tide');
  const picked = Model(id: 'reef', name: 'Reef');

  Future<ProviderContainer> open(
    WidgetTester tester,
    Future<Model?> defaultModel, {
    AppDatabase? db,
    List<Override> overrides = const [],
  }) async {
    final errorWidgetBuilder = ErrorWidget.builder;
    final onError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = errorWidgetBuilder;
      FlutterError.onError = onError;
    });
    final container = _createContainer(
      folders: const [
        Folder(id: 'work', name: 'Work'),
        Folder(id: 'other', name: 'Other'),
      ],
      api: _ProjectApi(null, const {}),
      isAuthenticated: true,
      database: db,
      modelPicked: false,
      availableModels: const [byDefault, picked],
      extraOverrides: [
        defaultModelProvider.overrideWith((ref) => defaultModel),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_epochProvider),
        ),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);
    // The notice says whether there are models to pick from.
    await container.read(modelsProvider.future);
    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> send(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField).first, text);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
    await tester.pump();
  }

  for (final (what, wait) in [
    ('no model to take', Duration.zero),
    ('a server that does not say its default', const Duration(seconds: 5)),
  ]) {
    testWidgets('Send with $what asks for a model and keeps the words', (
      tester,
    ) async {
      final container = await open(
        tester,
        wait == Duration.zero ? Future.value() : Completer<Model?>().future,
      );
      await send(tester, 'Any herons?');
      await tester.pump(wait);
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text(l10n.noModelSelected), findsOneWidget);
      expect(find.text('Any herons?'), findsOneWidget);
      expect(find.byType(FolderPage), findsOneWidget);
      expect(container.read(chatMessagesProvider), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });
  }

  // LibreChat's models are waited for after the folder's own.
  testWidgets('a model picked while a send waits for a model is the one it '
      'takes', (tester) async {
    final db = AppDatabase(
      DatabaseConnection(
        NativeDatabase.memory(),
        closeStreamsSynchronously: true,
      ),
    );
    addTearDown(() => pumpDatabaseOperation(tester, db.close));
    final catalog = Completer<List<Model>>();
    final container = await open(
      tester,
      Future.value(byDefault),
      db: db,
      overrides: [
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        libreChatModelCatalogProvider.overrideWith((ref) => catalog.future),
      ],
    );
    final made = Completer<void>();
    container.listen(activeConversationProvider, (_, chat) {
      if (chat != null && !made.isCompleted) made.complete();
    });
    await send(tester, 'Any herons?');
    container.read(isManualModelSelectionProvider.notifier).set(true);
    container.read(selectedModelProvider.notifier).set(picked);
    catalog.complete(const []);
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(() => made.future);
    await tester.pumpAndSettle();

    expect(container.read(selectedModelProvider), picked);
    expect(container.read(chatMessagesProvider).last.model, picked.id);
  });

  testWidgets('a send that found no model says so in its own folder only', (
    tester,
  ) async {
    final defaultModel = Completer<Model?>();
    final container = await open(tester, defaultModel.future);
    await send(tester, 'Any herons?');
    NavigationService.router.go('/folder/other');
    await tester.pumpAndSettle();
    defaultModel.complete(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(NavigationService.currentRoute, '/folder/other');
    expect(find.text(l10n.noModelSelected), findsNothing);
    expect(container.read(chatMessagesProvider), isEmpty);
  });

  for (final (what, change) in <(String, void Function(ProviderContainer))>[
    ('another folder', (_) => NavigationService.router.go('/folder/other')),
    (
      'another account',
      (container) => container.read(_epochProvider.notifier).rotate(),
    ),
  ]) {
    testWidgets('a model picked in a sheet left open over $what is not taken '
        'there', (tester) async {
      final container = await open(tester, Future.value());
      await tester.tap(
        find.byKey(const ValueKey<String>('folder-page-model-selector')),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final pick = tester
          .widget<ModelSelectorSheet>(find.byType(ModelSelectorSheet))
          .onPick!;
      change(container);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      pick(picked);
      await tester.pump(const Duration(seconds: 1));

      expect(container.read(selectedModelProvider), isNull);
      expect(container.read(isManualModelSelectionProvider), isFalse);
    });
  }
}
