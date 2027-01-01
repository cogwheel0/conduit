part of 'folder_page_test.dart';

final _readsAgain = NotifierProvider<_ReadsAgain, int>(_ReadsAgain.new);

class _ReadsAgain extends Notifier<int> {
  @override
  int build() => 0;

  void read() => state++;
}

Conversation _conversation(String id, String title) => Conversation(
  id: id,
  title: title,
  createdAt: DateTime(2026, 3, 9),
  updatedAt: DateTime(2026, 3, 9),
  folderId: 'work',
);

/// A folder's list that is [chats].
class _ListedChats extends FolderConversationSummaries {
  _ListedChats(this.chats) : super('');

  final List<Conversation> chats;

  @override
  Future<List<Conversation>> build() async => chats;
}

/// One that is [read] anew with each [_readsAgain].
class _ReadChats extends FolderConversationSummaries {
  _ReadChats(this.read) : super('');

  final Future<List<Conversation>> Function() read;

  @override
  Future<List<Conversation>> build() {
    ref.watch(_readsAgain);
    return read();
  }
}

class _HeldFolderApi extends Fake implements ApiService {
  Completer<void>? held;

  @override
  Future<List<Map<String, dynamic>>> getSharedFolderChats(
    String folderId, {
    int maxPages = 50,
  }) async {
    await held?.future;
    return const [];
  }
}

void chatListCases() {
  for (final chats in [
    const <Conversation>[],
    [_conversation('moor', 'Mooring lines')],
  ]) {
    testWidgets('a list of ${chats.length} that is read again stays', (
      tester,
    ) async {
      // Another user's: the account's own list lacks it.
      var read = Future.value(chats);
      final container = _createContainer(
        folders: const [Folder(id: 'work', name: 'Work')],
        extraOverrides: [
          folderConversationSummariesProvider('work')
              .overrideWith(() => _ReadChats(() => read)),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_buildHarnessFromContainer(container));
      await tester.pumpAndSettle();
      final shown = find.text(
        chats.isEmpty ? 'No conversations yet' : 'Mooring lines',
      );
      expect(shown, findsOneWidget);

      final held = Completer<List<Conversation>>();
      read = held.future;
      container.read(_readsAgain.notifier).read();
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(shown, findsOneWidget);
      expect(
        find.byWidgetPredicate((w) => '${w.runtimeType}' == '_LoadingIndicator'),
        findsNothing,
      );

      held.complete([_conversation('tide', 'Tide tables')]);
      await tester.pumpAndSettle();
      expect(find.text('Tide tables'), findsOneWidget);
    });
  }

  testWidgets('a pull is over once the server has answered', (tester) async {
    final api = _HeldFolderApi();
    final container = _createContainer(
      api: api,
      isAuthenticated: true,
      folders: const [Folder(id: 'work', name: 'Work', shared: true)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();

    final held = api.held = Completer<void>();
    var isOver = false;
    final pull = tester
        .widget<ConduitRefreshIndicator>(find.byType(ConduitRefreshIndicator))
        .onRefresh()
        .then((_) => isOver = true);
    await tester.pump(const Duration(seconds: 1));
    expect(isOver, isFalse);
    held.complete();
    await tester.pumpAndSettle();
    await pull;
    expect(isOver, isTrue);
  });

  testWidgets('folder conversation open uses the shared full loader', (
    tester,
  ) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });

    final timestamp = DateTime(2026, 1, 1);
    final conversation = withChatStorageProvenance(
      Conversation(
        id: 'folder-chat-1',
        title: 'Folder Chat',
        createdAt: timestamp,
        updatedAt: timestamp,
        folderId: 'work',
      ),
      ChatStorageKind.directLocal,
    );
    final full = withChatStorageProvenance(
      conversation.copyWith(
        messages: [
          ChatMessage(
            id: 'assistant-1',
            role: 'assistant',
            content: 'Loaded through the shared provider',
            timestamp: timestamp,
          ),
        ],
      ),
      ChatStorageKind.directLocal,
    );
    final scopedId = conversationScopedId(conversation);
    var loadCalls = 0;
    final container = _createContainer(
      folders: const [Folder(id: 'work', name: 'Work')],
      conversations: [conversation],
      extraOverrides: [
        folderConversationSummariesProvider('work')
            .overrideWith(() => _ListedChats([conversation])),
        loadConversationProvider(scopedId).overrideWith((ref) async {
          loadCalls += 1;
          return full;
        }),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();

    container.read(selectedFilterIdsProvider.notifier).set(const ['filter-a']);
    await tester.tap(
      find.byKey(const ValueKey<String>('folder-chat-folder-chat-1')),
    );
    await tester.pumpAndSettle();

    expect(loadCalls, 1);
    expect(container.read(activeConversationProvider)?.id, 'folder-chat-1');
    expect(
      container.read(activeConversationProvider)?.messages.single.content,
      'Loaded through the shared provider',
    );
    expect(container.read(selectedFilterIdsProvider), isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    ErrorWidget.builder = originalErrorWidgetBuilder;
    FlutterError.onError = originalFlutterErrorOnError;
  });
}
