part of 'folder_page_test.dart';

/// Which model a message sent in a folder takes when none is picked yet, and
/// whose draft a model picked there is for.
void modelForSendTests() {
  final l10n = lookupAppLocalizations(const Locale('en'));
  const byDefault = Model(id: 'tide', name: 'Tide');
  const picked = Model(id: 'reef', name: 'Reef');

  Future<ProviderContainer> open(
    WidgetTester tester,
    Future<Model?>? defaultModel, {
    Future<Model?> Function(Ref ref)? readDefault,
    ApiService? api,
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
      api: api ?? _ProjectApi(null, const {}),
      isAuthenticated: true,
      database: db,
      modelPicked: false,
      availableModels: const [byDefault, picked],
      extraOverrides: [
        defaultModelProvider.overrideWith(
          readDefault ?? (ref) => defaultModel!,
        ),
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

  testWidgets('a model picked while the notice waits for the picker to close '
      'leaves nothing to say', (tester) async {
    final defaultModel = Completer<Model?>();
    final container = await open(tester, defaultModel.future);
    await send(tester, 'Any herons?');
    await tester.tap(
      find.byKey(const ValueKey<String>('folder-page-model-selector')),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final sheet = find.byType(ModelSelectorSheet);
    expect(sheet, findsOneWidget);
    defaultModel.complete(null);
    await tester.pump(const Duration(seconds: 1));
    tester.widget<ModelSelectorSheet>(sheet).onPick!(picked);
    Navigator.of(tester.element(sheet)).pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(sheet, findsNothing);
    expect(container.read(selectedModelProvider), picked);
    expect(find.text(l10n.noModelSelected), findsNothing);
    expect(find.text('Any herons?'), findsOneWidget);
  });

  testWidgets('a note attached while a send waits leaves the draft without a '
      'model', (tester) async {
    final defaultModel = Completer<Model?>();
    final container = await open(tester, defaultModel.future);
    await send(tester, 'Any herons?');
    container
        .read(contextAttachmentsProvider.notifier)
        .addWeb(displayName: 'Tides', content: 'Ebb at six.', url: '');
    defaultModel.complete(byDefault);
    await tester.pump(const Duration(seconds: 1));

    expect(container.read(selectedModelProvider), isNull);
    expect(find.text('Any herons?'), findsOneWidget);
    expect(container.read(chatMessagesProvider), isEmpty);
  });

  // The default asked for in the folder left behind came to nothing there, and
  // this folder's own data is still on its way when Send is pressed.
  testWidgets('a send in the folder opened next asks for the default anew', (
    tester,
  ) async {
    final db = AppDatabase(
      DatabaseConnection(
        NativeDatabase.memory(),
        closeStreamsSynchronously: true,
      ),
    );
    addTearDown(() => pumpDatabaseOperation(tester, db.close));
    await pumpDatabaseOperation(
      tester,
      () => db.foldersDao.replaceServerFolders([
        {'id': 'other', 'name': 'Other', 'created_at': 1, 'updated_at': 2},
      ]),
    );
    final api = _HeldFolderApi('other');
    addTearDown(api.release);
    final container = await open(
      tester,
      null,
      readDefault: (ref) async =>
          ref.read(pendingFolderIdProvider) == 'other' ? byDefault : null,
      db: db,
      api: api,
    );
    NavigationService.router.go('/folder/other');
    await tester.pump();
    await _databaseIdle(tester, db);
    await tester.pump();
    expect(api.held, isTrue);
    final made = Completer<void>();
    container.listen(activeConversationProvider, (_, chat) {
      if (chat != null && !made.isCompleted) made.complete();
    });
    await send(tester, 'Any herons?');
    await _databaseIdle(tester, db);
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text(l10n.noModelSelected), findsNothing);
    await tester.runAsync(() => made.future);
    await tester.pumpAndSettle();
    expect(container.read(chatMessagesProvider).last.model, byDefault.id);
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

/// Holds the first read of folder [id], the one its page asks for as it opens,
/// until [release]. Later ones, such as a send's, are answered at once.
class _HeldFolderApi extends _ProjectApi {
  _HeldFolderApi(this.id) : super(null, const {});

  final String id;
  final _gate = Completer<void>();
  bool held = false;

  void release() => _gate.isCompleted ? null : _gate.complete();

  @override
  Future<Map<String, dynamic>?> getFolderById(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (id == this.id && !held) {
      held = true;
      await _gate.future;
    }
    return super.getFolderById(id, authSnapshot: authSnapshot);
  }
}
