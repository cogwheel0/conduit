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

  Future<void> cover(WidgetTester tester) async {
    Navigator.of(tester.element(find.byType(AlertDialog)))
        .push(MaterialPageRoute<void>(builder: (_) => const Text('Cover')))
        .ignore();
    await tester.pump(const Duration(seconds: 1));
  }

  for (final (name, change, attached, closed) in [
    ('the same draft', (_, _) async {}, true, true),
    (
      'the same draft, under another screen,',
      (WidgetTester tester, _) => cover(tester),
      true,
      true,
    ),
    (
      'a new chat, under another screen,',
      (WidgetTester tester, ProviderContainer container) async {
        await cover(tester);
        newChat(container);
      },
      false,
      false,
    ),
    (
      'the same draft, as the dialog is closing,',
      (WidgetTester tester, _) => tester.tapAt(const Offset(5, 5)),
      true,
      true,
    ),
    (
      'the same draft, left for another page,',
      (WidgetTester tester, _) async {
        tester.element(find.byType(FolderPage)).go('/elsewhere');
        await tester.pump(const Duration(seconds: 1));
      },
      true,
      true,
    ),
    (
      'the next draft of the same folder',
      (WidgetTester tester, _) async {
        for (final folder in ['home', 'work']) {
          tester.element(find.byType(FolderPage)).go('/folder/$folder');
          await tester.pump(const Duration(seconds: 1));
        }
      },
      false,
      false,
    ),
    (
      'a Hermes chat',
      (_, ProviderContainer container) async => container
          .read(selectedModelProvider.notifier)
          .set(hermesSyntheticModel()),
      false,
      false,
    ),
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
      const account = ServerConfig(
        id: 'srv',
        name: 'Server',
        url: 'https://srv.example.test',
      );
      var server = Completer<ServerConfig?>()..complete(account);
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
      await tester.pumpWidget(
        _buildHarnessFromContainer(container, branches: true),
      );
      NavigationService.router.go('/folder/work');
      await tester.pumpAndSettle();
      tester
          .widget<ModernChatInput>(find.byType(ModernChatInput))
          .onWebAttachment!();
      await tester.pumpAndSettle();
      // The connection is made again while the dialog is open.
      server = Completer<ServerConfig?>();
      container.invalidate(activeServerProvider);
      final dialog = find.byType(AlertDialog);
      await tester.enterText(
        find.descendant(of: dialog, matching: find.byType(EditableText)),
        address,
      );
      await tester.tap(find.text(l10n.attach));
      await tester.pump();
      expect(api.asked, isEmpty);
      server.complete(account);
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
      if (find.text('Cover').evaluate().isEmpty) {
        await tester.pumpAndSettle();
      } else {
        await tester.pump(const Duration(seconds: 1));
        Navigator.of(tester.element(find.text('Cover'))).pop();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
      }

      expect(find.byType(AdaptiveProgressIndicator), findsNothing);
      expect(find.byType(FolderPage, skipOffstage: false), findsOneWidget);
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
