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

  /// The folder's page with a message written on it, for one model or for two.
  Future<
    ({
      ProviderContainer container,
      AppDatabase db,
      _ProjectApi api,
      int Function() stops,
    })
  >
  open(
    WidgetTester tester, {
    required bool compares,
    String role = 'admin',
    List<Override> overrides = const [],
  }) async {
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
        isOwnChatStreamingProvider.overrideWith((ref) => ref.watch(answering)),
        stopGenerationProvider.overrideWithValue(() => stops++),
        activeServerProvider.overrideWith((ref) async => api.serverConfig),
        syncEngineProvider.overrideWith(_NoDrainEngine.new),
        isOnlineProvider.overrideWithValue(true),
        currentUserProvider2.overrideWithValue(
          User(id: 'me', username: 'me', email: 'me@example.test', role: role),
        ),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_epochProvider),
        ),
        ...overrides,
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
    return (container: container, db: db, api: api, stops: () => stops);
  }

  /// Lets the database work until [moment], and draws. A few milliseconds go
  /// by.
  Future<void> reach(WidgetTester tester, Future<void> moment) async {
    await pumpDatabaseOperation(tester, () => moment);
    await tester.pump();
  }

  /// The router going to the chat, next.
  Future<void> chatOpens() {
    final opens = Completer<void>();
    final router = NavigationService.router.routerDelegate;
    late final VoidCallback look;
    look = () {
      if (router.currentConfiguration.uri.path != '/chat') return;
      router.removeListener(look);
      opens.complete();
    };
    router.addListener(look);
    return opens.future;
  }

  /// The first answer beginning to run.
  Future<void> answerRuns(ProviderContainer container) {
    final runs = Completer<void>();
    container.listen(chatMessagesProvider, (_, messages) {
      if (!runs.isCompleted && messages.any((m) => m.isStreaming)) {
        runs.complete();
      }
    });
    return runs.future;
  }

  /// Time for a second tap, well within the half second, and past it.
  const within = Duration(milliseconds: 400);
  final after = kStopTakesSendsPlace - within + const Duration(milliseconds: 1);

  for (final compares in [false, true]) {
    final models = compares ? ', of two models' : '';
    testWidgets('a second tap on Send stops no answer in the chat the folder '
        'opens$models', (tester) async {
      final (:container, db: _, api: _, :stops) = await open(
        tester,
        compares: compares,
      );

      final opens = chatOpens();
      await tester.tap(send);
      await reach(tester, opens);
      expect(find.byType(FolderPage), findsNothing);
      expect(
        container.read(chatMessagesProvider).where((m) => m.isStreaming),
        hasLength(compares ? 2 : 1),
      );

      await tester.tap(stop);
      await tester.pump(within);
      await tester.tap(stop);
      expect(stops(), 0);
      await tester.pump(after);
      await tester.tap(stop);
      expect(stops(), 1);
    });
  }

  // What the account may do is read before a comparison is shown.
  testWidgets('a comparison whose folder is left while it is prepared goes '
      'out', (tester) async {
    final rights = Completer<Map<String, dynamic>>();
    final (:container, :db, api: _, stops: _) = await open(
      tester,
      compares: true,
      role: 'user',
      overrides: [userPermissionsProvider.overrideWith((ref) => rights.future)],
    );

    await tester.tap(send);
    await _databaseIdle(tester, db);
    await tester.pump();
    expect(container.read(chatMessagesProvider), isEmpty);
    NavigationService.router.go('/elsewhere');
    await tester.pumpAndSettle();
    expect(find.byType(FolderPage), findsNothing);
    rights.complete(const {});

    final chats = await pumpDatabaseOperation(
      tester,
      () => db.chatsDao.watchChatList().firstWhere((chats) => chats.isNotEmpty),
    );
    expect(chats, hasLength(1));
    final rows = await pumpDatabaseOperation(
      tester,
      () => db.messagesDao.getForChat(chats.single.id),
    );
    expect(rows.where((m) => m.role == 'user').single.content, 'Any herons?');
    expect(
      container.read(chatMessagesProvider).where((m) => m.error != null),
      isEmpty,
    );
  });

  testWidgets('the half second begins as the chat shows Stop, however long the '
      'folder has shown its own, and only the first time', (tester) async {
    final (:container, db: _, :api, :stops) = await open(
      tester,
      compares: true,
    );
    api.holdSettings = Completer<void>();
    final runs = answerRuns(container);
    await tester.tap(send);
    await reach(tester, runs);
    expect(stop, findsOneWidget);
    expect(NavigationService.currentRoute, '/folder/work');
    await tester.pump(kStopTakesSendsPlace * 2);
    final opens = chatOpens();
    api.holdSettings!.complete();
    await reach(tester, opens);
    expect(find.byType(FolderPage), findsNothing);

    await tester.tap(stop);
    await tester.pump(within);
    await tester.tap(stop);
    expect(stops(), 0);

    // The answer runs on when the chat is opened again: no send brought this
    // Stop.
    NavigationService.router.go('/elsewhere');
    await tester.pumpAndSettle();
    expect(stop, findsNothing);
    final opensAgain = chatOpens();
    NavigationService.router.go('/chat');
    await reach(tester, opensAgain);
    await tester.tap(stop);
    expect(stops(), 1);
  });
}
