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

void knownListCases() {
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
          folderConversationSummariesProvider('work').overrideWith((ref) {
            ref.watch(_readsAgain);
            return read;
          }),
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
}
