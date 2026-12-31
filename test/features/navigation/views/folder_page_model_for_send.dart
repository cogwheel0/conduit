part of 'folder_page_test.dart';

/// What the folder page does when a message has no model to take, and whose
/// draft a model picked there is for. Which model a message takes is the
/// core's to say (`takeModelForSend`, under test there).
void modelForSendTests() {
  final l10n = lookupAppLocalizations(const Locale('en'));
  const byDefault = Model(id: 'tide', name: 'Tide');
  const picked = Model(id: 'reef', name: 'Reef');

  Future<ProviderContainer> open(
    WidgetTester tester,
    Future<Model?> defaultModel,
  ) async {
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
      modelPicked: false,
      availableModels: const [byDefault, picked],
      extraOverrides: [
        defaultModelProvider.overrideWith((ref) => defaultModel),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_epochProvider),
        ),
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

  testWidgets('Send with no model to take asks for one and keeps the words', (
    tester,
  ) async {
    final container = await open(tester, Future.value());
    await send(tester, 'Any herons?');
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text(l10n.noModelSelected), findsOneWidget);
    expect(find.text('Any herons?'), findsOneWidget);
    expect(find.byType(FolderPage), findsOneWidget);
    expect(container.read(chatMessagesProvider), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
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
    // Out of the box, the words stand where they were.
    expect(find.text('Any herons?'), findsNothing);
    expect(
      tester
          .state<ChatSendFlightScopeState>(find.byType(ChatSendFlightScope))
          .showsCopy,
      isTrue,
    );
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
