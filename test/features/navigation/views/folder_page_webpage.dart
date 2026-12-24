part of 'folder_page_test.dart';

/// Reads each page once the test says so.
class _WebpageApi extends _ProjectApi {
  _WebpageApi() : super(null, const {});

  final asked = <String>[];
  final page = Completer<Map<String, dynamic>?>();

  @override
  Future<Map<String, dynamic>?> processWebpage({
    required String url,
    String? collectionName,
  }) {
    asked.add(url);
    return page.future;
  }
}

/// A web page belongs to the folder's draft it was asked for (#2339).
void webpageTests() {
  const address = 'https://example.test/reeds';
  final l10n = lookupAppLocalizations(const Locale('en'));

  void newChat(ProviderContainer container) =>
      container.read(pendingFolderIdProvider.notifier).clear();

  for (final (name, change, attached, closed) in [
    ('the same draft', (_, _) async {}, true, true),
    (
      'another folder',
      (WidgetTester tester, _) async =>
          tester.element(find.byType(FolderPage)).go('/folder/home'),
      false,
      false,
    ),
    (
      'a new chat of no folder',
      (_, ProviderContainer container) async => newChat(container),
      false,
      false,
    ),
    (
      'the dialog closed and a new chat',
      (WidgetTester tester, ProviderContainer container) async {
        await tester.tapAt(const Offset(5, 5));
        await tester.pump(const Duration(seconds: 1));
        newChat(container);
      },
      false,
      true,
    ),
    (
      'another account',
      (_, ProviderContainer container) async =>
          container.invalidate(openWebUiAuthSessionEpochProvider),
      false,
      false,
    ),
  ]) {
    testWidgets('a web page waits for the connection on its way, and one that '
        'comes with $name open is ${attached ? 'attached' : 'dropped'}', (
      tester,
    ) async {
      final errorWidgetBuilder = ErrorWidget.builder;
      final onError = FlutterError.onError;
      final api = _WebpageApi();
      final server = Completer<ServerConfig?>();
      final container = _createContainer(
        folders: const [
          Folder(id: 'work', name: 'Work'),
          Folder(id: 'home', name: 'Home'),
        ],
        api: api,
        extraOverrides: [
          activeServerProvider.overrideWith((ref) => server.future),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => Object()),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_buildHarnessFromContainer(container));
      await tester.pumpAndSettle();
      tester
          .widget<ModernChatInput>(find.byType(ModernChatInput))
          .onWebAttachment!();
      await tester.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      await tester.enterText(
        find.descendant(of: dialog, matching: find.byType(EditableText)),
        address,
      );
      await tester.tap(find.text(l10n.attach));
      await tester.pump();
      expect(api.asked, isEmpty);
      server.complete(null);
      await tester.pump();
      expect(api.asked, [address]);

      await change(tester, container);
      await tester.pump();
      api.page.complete({
        'file': {
          'data': {'content': 'Reeds grow by the water.'},
          'meta': {'name': 'Reeds'},
        },
      });
      await tester.pumpAndSettle();

      expect(
        container.read(contextAttachmentsProvider).map((item) => item.url),
        attached ? [address] : isEmpty,
      );
      expect(dialog, closed ? findsNothing : findsOneWidget);
      expect(
        find.text(l10n.attachmentOwnerChanged),
        closed ? findsNothing : findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = errorWidgetBuilder;
      FlutterError.onError = onError;
    });
  }
}
