part of 'folder_page_test.dart';

/// The chat page the folder opens: at once, as in the app.
final _chatPage = Provider<Page<void>>(
  (_) => const NoTransitionPage(child: Scaffold(body: SizedBox.shrink())),
);
final _streams = Provider<bool>((_) => false);

/// A message sent on the folder's page brings Stop in another message box, the
/// chat's, where Send was.
void sendTwiceTests() {
  const a = Model(id: 'm-a', name: 'Model A');
  const b = Model(id: 'm-b', name: 'Model B');
  final send = find.byKey(const ValueKey('primary-btn-send'));
  final stop = find.byKey(const ValueKey('primary-btn-stop'));

  for (final compares in [false, true]) {
    testWidgets('a second tap on Send stops no answer in the chat the folder '
        'opens${compares ? ', of two models' : ''}', (tester) async {
      final db = AppDatabase(NativeDatabase.memory());
      final folder = {
        'id': 'work',
        'name': 'Work',
        'created_at': 1,
        'updated_at': 2,
        'data': {
          'model_ids': [a.id, if (compares) b.id],
        },
      };
      await tester.runAsync(() => db.foldersDao.replaceServerFolders([folder]));
      final api = _ProjectApi(null, const {});
      addTearDown(api.dispose);
      var stops = 0;
      final answering = Provider<bool>(
        (ref) => ref.watch(chatMessagesProvider).any((m) => m.isStreaming),
      );
      final container = _createContainer(
        api: api,
        isAuthenticated: true,
        database: db,
        folders: [Folder.fromJson(folder)],
        liveFolders: true,
        selectedModel: a,
        availableModels: const [a, b],
        extraOverrides: [
          _chatPage.overrideWithValue(
            NoTransitionPage(
              child: Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: ModernChatInput(onSendMessage: (_) {}),
                ),
              ),
            ),
          ),
          _streams.overrideWith((ref) => ref.watch(answering)),
          isOwnChatStreamingProvider.overrideWith(
            (ref) => ref.watch(answering),
          ),
          stopGenerationProvider.overrideWithValue(() => stops++),
          activeServerProvider.overrideWith((ref) async => api.serverConfig),
          syncEngineProvider.overrideWith(_NoDrainEngine.new),
          isOnlineProvider.overrideWithValue(true),
        ],
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await _databaseIdle(tester, db);
        await pumpDatabaseOperation(tester, db.close);
      });
      container.listen(activeServerProvider, (_, _) {});
      await tester.runAsync(() => container.read(activeServerProvider.future));
      await tester.pumpWidget(_buildHarnessFromContainer(container));
      for (var i = 0; i < 3; i++) {
        await _databaseIdle(tester, db);
        await tester.pumpAndSettle();
      }
      await tester.enterText(find.byType(TextField).first, 'Any herons?');
      await tester.pump();

      await tester.tap(send);
      // No time goes by: only the database is waited for.
      for (
        var i = 0;
        i < 20 && find.byType(FolderPage).evaluate().isNotEmpty;
        i++
      ) {
        await _databaseIdle(tester, db);
        await tester.pump();
      }
      expect(NavigationService.currentRoute, '/chat');
      expect(
        container.read(chatMessagesProvider).where((m) => m.isStreaming),
        hasLength(compares ? 2 : 1),
      );

      await tester.tap(stop);
      await tester.pump(kStopTakesSendsPlace - const Duration(milliseconds: 1));
      await tester.tap(stop);
      expect(stops, 0);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.tap(stop);
      expect(stops, 1);
    });
  }
}
