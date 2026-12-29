part of 'folder_page_test.dart';

/// What the folder page's Temporary Chat switch shows when Send is pressed is
/// what the chat is. Switched while the message waits, it is the next one's.
void temporaryChatTests() {
  final toggle = find.byKey(const ValueKey<String>('folder-page-temp-button'));

  Future<void> show(WidgetTester tester, ProviderContainer container) async {
    final errorWidgetBuilder = ErrorWidget.builder;
    final onError = FlutterError.onError;
    addTearDown(() {
      ErrorWidget.builder = errorWidgetBuilder;
      FlutterError.onError = onError;
    });
    addTearDown(container.dispose);
    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    final errorWidgetBuilder = ErrorWidget.builder;
    await tester.pumpWidget(const SizedBox.shrink());
    ErrorWidget.builder = errorWidgetBuilder;
  }

  for (final byDefault in [false, true]) {
    testWidgets('Temporary Chat switched ${byDefault ? 'off' : 'on'} on the '
        'page is what the sent chat is', (tester) async {
      final db = AppDatabase(
        DatabaseConnection(
          NativeDatabase.memory(),
          closeStreamsSynchronously: true,
        ),
      );
      addTearDown(() => pumpDatabaseOperation(tester, db.close));
      final defaultModel = Completer<Model?>();
      final container = _createContainer(
        folders: const [Folder(id: 'work', name: 'Work')],
        modelPicked: false,
        settings: AppSettings(temporaryChatByDefault: byDefault),
        api: _ProjectApi(null, const {}),
        isAuthenticated: true,
        database: db,
        extraOverrides: [
          socketServiceProvider.overrideWithValue(null),
          defaultModelProvider.overrideWith((ref) => defaultModel.future),
        ],
      );
      await show(tester, container);
      // The chat page watches the switch once the folder gives way to it.
      container.listen(temporaryChatEnabledProvider, (_, _) {});
      expect(container.read(temporaryChatEnabledProvider), byDefault);
      await tester.tap(toggle);
      await tester.pumpAndSettle();

      final composer = tester.widget<ModernChatInput>(
        find.byType(ModernChatInput),
      );
      final made = Completer<void>();
      container.listen(activeConversationProvider, (_, chat) {
        if (chat != null && !made.isCompleted) made.complete();
      });
      // A temporary send ends with its reply, which nobody writes here.
      unawaited(composer.onSendMessage('Any herons?') as Future<Object?>);
      await tester.tap(toggle);
      defaultModel.complete(const Model(id: 'model-1', name: 'Model 1'));
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() => made.future);
      await tester.pumpAndSettle();
      await pumpComposerIdle(tester, container);

      final chat = container.read(activeConversationProvider);
      expect(chat?.folderId, 'work');
      expect(container.read(temporaryChatEnabledProvider), byDefault);
      await tester.runAsync(() async {
        final stored = await db.chatsDao.watchChatList().first;
        final queued = await db.outboxDao.pendingForChat(chat!.id);
        expect(stored, hasLength(byDefault ? 1 : 0));
        expect(queued, byDefault ? isNotEmpty : isEmpty);
      });
      await close(tester);
    });
  }

  // As on the chat page: Hermes and LibreChat keep every chat, so the switch
  // is not offered, but on LibreChat to turn it off, since it refuses.
  testWidgets('the switch is offered where the chat page offers it, and a '
      'LibreChat send with it on says why it is not sent', (tester) async {
    final libreChat = libreChatCatalog(
      startupConfig: const <String, dynamic>{},
      endpoints: const <String, dynamic>{
        'Sample': <String, dynamic>{'order': 0},
      },
      models: const <String, List<String>>{
        'Sample': <String>['sample-model'],
      },
    ).single;
    final session = LibreChatSessionHandle(
      session: const LibreChatSession(
        accessToken: 'synthetic-access',
        user: LibreChatUser(id: 'lc-user'),
      ),
      store: InMemoryLibreChatSessionStore(),
      renew: (current) async => current,
    );
    addTearDown(session.dispose);
    final container = _createContainer(
      folders: const [Folder(id: 'work', name: 'Work')],
      extraOverrides: [
        libreChatSessionHandleProvider.overrideWithValue(session),
      ],
    );
    await show(tester, container);
    expect(toggle, findsOneWidget);

    final model = container.read(selectedModelProvider.notifier);
    model.set(hermesSyntheticModel());
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);
    model.set(libreChat);
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);
    container.read(temporaryChatEnabledProvider.notifier).set(true);
    await tester.pumpAndSettle();
    expect(toggle, findsOneWidget);

    final composer = tester.widget<ModernChatInput>(
      find.byType(ModernChatInput),
    );
    await tester.runAsync(
      () async => composer.onSendMessage('Any herons?') as Future<Object?>,
    );
    await tester.pumpAndSettle();
    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.libreChatTemporaryChatOff), findsOneWidget);
    expect(find.byType(FolderPage), findsOneWidget);
    expect(container.read(temporaryChatEnabledProvider), isTrue);
    await close(tester);
  });

  testWidgets('an account that may not have temporary chats gets no switch, '
      'and a send with it on says why it is not sent', (tester) async {
    final container = _createContainer(
      folders: const [Folder(id: 'work', name: 'Work')],
      api: _ProjectApi(null, const {}),
      isAuthenticated: true,
      extraOverrides: [temporaryChatAllowedProvider.overrideWithValue(false)],
    );
    await show(tester, container);
    expect(toggle, findsNothing);
    container.read(temporaryChatEnabledProvider.notifier).set(true);
    await tester.pumpAndSettle();
    expect(toggle, findsOneWidget);

    final composer = tester.widget<ModernChatInput>(
      find.byType(ModernChatInput),
    );
    await tester.runAsync(
      () async => composer.onSendMessage('Any herons?') as Future<Object?>,
    );
    await tester.pumpAndSettle();
    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.temporaryChatNotAllowed), findsOneWidget);
    expect(container.read(activeConversationProvider), isNull);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);
    await close(tester);
  });

  // Written for the switch the user saw, it is never saved unasked.
  for (final typed in [true, false]) {
    testWidgets(
      'a chat the setting made temporary ${typed ? 'stays so' : 'is '
                'saved'} when the denial comes ${typed ? 'after' : 'before'} the '
      'first letter',
      (tester) async {
        final container = _createContainer(
          folders: const [Folder(id: 'work', name: 'Work')],
          settings: const AppSettings(temporaryChatByDefault: true),
          api: _ProjectApi(null, const {}),
          isAuthenticated: true,
          extraOverrides: [
            temporaryChatAllowedProvider.overrideWith(
              (ref) => ref.watch(_mayHaveTemporaryChats),
            ),
          ],
        );
        await show(tester, container);
        expect(container.read(temporaryChatEnabledProvider), isTrue);

        final field = find.byType(EditableText).first;
        if (typed) {
          await tester.enterText(field, 'H');
          await tester.pump();
        }
        container.read(_mayHaveTemporaryChats.notifier).deny();
        await tester.pumpAndSettle();
        expect(container.read(temporaryChatEnabledProvider), typed);
        expect(toggle, typed ? findsOneWidget : findsNothing);
        if (typed) {
          final composer = tester.widget<ModernChatInput>(
            find.byType(ModernChatInput),
          );
          await tester.runAsync(
            () async => composer.onSendMessage('Herons?') as Future<Object?>,
          );
          await tester.pumpAndSettle();
          final l10n = lookupAppLocalizations(const Locale('en'));
          expect(find.text(l10n.temporaryChatNotAllowed), findsOneWidget);
          expect(container.read(activeConversationProvider), isNull);
        }
        await close(tester);
      },
    );
  }
}

final _mayHaveTemporaryChats = NotifierProvider<_MayHaveTemporaryChats, bool>(
  _MayHaveTemporaryChats.new,
);

final class _MayHaveTemporaryChats extends Notifier<bool> {
  @override
  bool build() => true;

  void deny() => state = false;
}
