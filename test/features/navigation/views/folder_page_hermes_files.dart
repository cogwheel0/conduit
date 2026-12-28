part of 'folder_page_test.dart';

const _hermesConfig = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example.test',
);

class _HermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => _hermesConfig;
}

/// A Hermes API server that refuses every turn, so nothing leaves the test.
class _RefusingHermesApi extends HermesApiService {
  _RefusingHermesApi() : super(config: _hermesConfig, dio: Dio());

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'session';

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String sessionId, {
    CancelToken? cancelToken,
  }) async => const [];

  @override
  Future<HermesResponseStream> streamResponse(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) => throw StateError('turn refused');
}

/// A file in memory, so that reading it stays on the test's clock.
class _MemoryFile extends Fake implements File {
  _MemoryFile(this.path, this.bytes);

  @override
  final String path;
  final List<int> bytes;

  @override
  Future<int> length() async => bytes.length;

  @override
  Stream<List<int>> openRead([int? start, int? end]) => Stream.value(bytes);
}

/// Opening a chat, which is never done unless it fails.
class _Opening extends ConversationSelection {
  void begin() => state = const ConversationSelectionState(
    generation: 1,
    pendingConversationId: 'another',
    isLoading: true,
  );

  void fail() => state = const ConversationSelectionState(generation: 1);
}

FileUploadState _file(String name, String id, {File? file}) => FileUploadState(
  file: file ?? File('/folder-test/private/$name'),
  fileName: name,
  fileSize: 3,
  progress: 1,
  status: FileUploadStatus.completed,
  fileId: id,
  isImage: id.startsWith('data:image/'),
);

/// A message's files are checked before the folder's draft gives way to a new
/// chat: a refusal leaves the user in the folder with the words and files.
void hermesFileTests() {
  final l10n = lookupAppLocalizations(const Locale('en'));
  String path() =>
      NavigationService.router.routerDelegate.currentConfiguration.uri.path;

  /// Opens the folder with [file] in the composer's tray, on Hermes when
  /// [toHermes].
  Future<ProviderContainer> open(
    WidgetTester tester,
    FileUploadState file, {
    required AppDatabase db,
    bool toHermes = true,
    HermesLocalDocumentService? documents,
    bool branches = false,
  }) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });
    addTearDown(db.close);
    final container = _createContainer(
      folders: const [Folder(id: 'work', name: 'Work')],
      api: _ProjectApi(null, const {}),
      isAuthenticated: true,
      database: db,
      selectedModel: toHermes ? hermesSyntheticModel() : null,
      extraOverrides: [
        attachedFilesProvider.overrideWith(_Tray.new),
        conversationSelectionProvider.overrideWith(_Opening.new),
        if (toHermes) ...[
          hermesConfigProvider.overrideWith(_HermesConfig.new),
          hermesApiServiceProvider.overrideWithValue(_RefusingHermesApi()),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => const HermesCapabilities(),
          ),
        ],
        if (documents != null)
          hermesLocalDocumentServiceProvider.overrideWithValue(documents),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      _buildHarnessFromContainer(container, branches: branches),
    );
    await tester.pumpAndSettle();
    // Picked, and attached, once the folder's fresh draft is open, which
    // starts without the last chat's model.
    if (toHermes) {
      container
          .read(selectedModelProvider.notifier)
          .set(hermesSyntheticModel());
      container.read(isManualModelSelectionProvider.notifier).set(true);
    }
    (container.read(attachedFilesProvider.notifier) as _Tray).put(file);
    await tester.pump();
    return container;
  }

  testWidgets("a model picked in the folder's picker stays when the default is "
      'worked out again', (tester) async {
    final container = await open(
      tester,
      _file('tides.txt', 'server-file'),
      db: AppDatabase(NativeDatabase.memory()),
      toHermes: false,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('folder-page-model-selector')),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    tester
        .widget<ModelSelectorSheet>(find.byType(ModelSelectorSheet))
        .onPick!(hermesSyntheticModel());
    container.invalidate(defaultModelProvider);
    unawaited(container.read(defaultModelProvider.future));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      container.read(selectedModelProvider)?.id,
      hermesSyntheticModel().id,
    );
  });

  for (final (name, toHermes, file, reason) in [
    (
      'one taken for Hermes, to another model',
      false,
      markHermesFile(_file('chart.png', 'data:image/png;base64,AQID')),
      kHermesFilesOnlyForHermesModelsMessage,
    ),
    (
      'one this device keeps for a Direct model, to a server\'s model',
      false,
      _file('tides.txt', 'direct-local:tides'),
      l10n.fileRefusalAttachedForAnotherModel('tides.txt'),
    ),
    (
      'one on another server',
      true,
      _file('tides.txt', 'server-file'),
      l10n.fileRefusalAttachedElsewhere,
    ),
    (
      'a PDF this Hermes does not take',
      true,
      _file('tides.pdf', 'hermes-local:pdf'),
      l10n.fileRefusalPdfNotTaken,
    ),
    (
      'one gone from the device',
      true,
      _file('tides.txt', 'hermes-local:gone'),
      l10n.fileRefusalFileUnreadable('tides.txt'),
    ),
  ]) {
    testWidgets('a send refused for its file stays in the folder: $name', (
      tester,
    ) async {
      final db = AppDatabase(NativeDatabase.memory());
      final container = await open(tester, file, db: db, toHermes: toHermes);
      final composer = tester.widget<ModernChatInput>(
        find.byType(ModernChatInput),
      );
      await tester.runAsync(() async {
        final result = composer.onSendMessage('What does the chart show?');
        if (result is Future) await result;
      });
      await tester.pumpAndSettle();
      await pumpComposerIdle(tester, container);

      expect(path(), '/folder/work');
      expect(find.byType(ModernChatInput), findsOneWidget);
      expect(find.text(reason), findsOneWidget);
      expect(container.read(attachedFilesProvider), [same(file)]);
      final chats = await tester.runAsync(
        () => db.chatsDao.watchChatList().first,
      );
      expect(chats!.where((chat) => chat.id.startsWith('local:')), isEmpty);
    });
  }

  testWidgets('a comparison refused for its file says why in the folder', (
    tester,
  ) async {
    final file = _file('tides.txt', 'direct-local:tides');
    final container = await open(
      tester,
      file,
      db: AppDatabase(NativeDatabase.memory()),
      toHermes: false,
    );
    final composer = tester.widget<ModernChatInput>(
      find.byType(ModernChatInput),
    );
    final files = container
        .read(mediaUploadControllerProvider)
        .captureSentAttachments();
    await tester.runAsync(
      () async => composer.onCompareSend!('When is high tide?', const [
        Model(id: 'one', name: 'One'),
        Model(id: 'two', name: 'Two'),
      ], files, (_) {}),
    );
    await tester.pumpAndSettle();

    expect(path(), '/folder/work');
    expect(
      find.text(l10n.fileRefusalAttachedForAnotherModel('tides.txt')),
      findsOneWidget,
    );
    expect(container.read(attachedFilesProvider), [same(file)]);
  });

  /// Sends a file whose reading waits for the result's [finish].
  Future<
    ({
      ProviderContainer container,
      Future<Object?> Function() send,
      Future<Object?> sent,
      void Function() finish,
      int Function() reads,
    })
  >
  sendReading(
    WidgetTester tester, {
    bool branches = false,
    bool refused = false,
  }) async {
    var reads = 0;
    final reading = Completer<HermesPdfExtraction>();
    final container = await open(
      tester,
      // A PDF's first bytes under a text file's name go to the extractor.
      _file(
        'tides.txt',
        'hermes-local:tides',
        file: _MemoryFile('/folder-test/tides.txt', const [
          0x25, 0x50, 0x44, 0x46, 0x2d, //
        ]),
      ),
      db: AppDatabase(NativeDatabase.memory()),
      branches: branches,
      documents: HermesLocalDocumentService(
        pdfExtractor: (_, {required maxPages, required maxCharacters}) {
          reads++;
          return reading.future;
        },
      ),
    );
    await tester.enterText(find.byType(TextField).first, 'When is high tide?');
    final composer = tester.widget<ModernChatInput>(
      find.byType(ModernChatInput),
    );
    final media = container.read(mediaUploadControllerProvider);
    Future<Object?> send() => composer.onSendDraft!(
      'When is high tide?',
      media.captureSentAttachments(),
      (_) {},
    );
    final sent = send();
    await tester.pump();
    await tester.pump();
    expect(reads, 1);
    return (
      container: container,
      send: send,
      sent: sent,
      finish: () => reading.complete(
        HermesPdfExtraction(
          text: refused ? '' : 'High tide is at noon.',
          pageCount: 1,
        ),
      ),
      reads: () => reads,
    );
  }

  testWidgets('a file is read once, before the folder is left, and a second '
      'Send meanwhile does nothing', (tester) async {
    final reading = await sendReading(tester);
    expect(await reading.send(), isNull);
    expect(path(), '/folder/work');
    expect(
      tester.widget<ModernChatInput>(find.byType(ModernChatInput)).enabled,
      isFalse,
    );

    reading.finish();
    await tester.pumpAndSettle();
    await reading.sent;
    expect(path(), '/chat');
    expect(reading.reads(), 1);
    expect(
      reading.container
          .read(chatMessagesProvider)
          .first
          .files
          ?.single['hermes_extracted_text'],
      'High tide is at noon.',
    );
  });

  for (final (sheet, settings) in [
    ('the model picker', false),
    ('Project Settings', true),
  ]) {
    for (final refused in [false, true]) {
      testWidgets('a file ${refused ? 'refused' : 'read'} with $sheet open is '
          '${refused ? 'said to be' : 'sent'} once it closes', (tester) async {
        final reading = await sendReading(tester, refused: refused);
        if (settings) {
          await tester.tap(
            find.byKey(const ValueKey<String>('folder-page-overflow-button')),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Project Settings'));
        } else {
          await tester.tap(
            find.byKey(const ValueKey<String>('folder-page-model-selector')),
          );
        }
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        final open = find.byType(
          settings ? FolderProjectSettingsSheet : ModelSelectorSheet,
        );
        expect(open, findsOneWidget);
        final reason = find.text(l10n.fileRefusalFileEmpty('tides.txt'));

        // Longer than a notice stays.
        reading.finish();
        await tester.pump();
        await tester.pump(const Duration(seconds: 10));
        expect(open, findsOneWidget);
        expect(path(), '/folder/work');
        expect(reason, findsNothing);
        expect(reading.container.read(chatMessagesProvider), isEmpty);

        Navigator.of(tester.element(open)).pop();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(path(), refused ? '/folder/work' : '/chat');
        expect(reason, refused ? findsOneWidget : findsNothing);
        expect(
          reading.container.read(chatMessagesProvider),
          refused ? isEmpty : isNotEmpty,
        );
        await tester.pumpAndSettle();
        await reading.sent;
      });
    }
  }

  for (final (name, branches, leave, at) in [
    (
      'another tab is open',
      true,
      (ProviderContainer _) => NavigationService.router.go('/elsewhere'),
      '/elsewhere',
    ),
    (
      'another page is over the folder',
      false,
      (ProviderContainer _) =>
          unawaited(NavigationService.router.push<void>('/elsewhere')),
      '/folder/work',
    ),
    (
      'another chat is opening',
      false,
      (ProviderContainer container) =>
          (container.read(conversationSelectionProvider.notifier) as _Opening)
              .begin(),
      '/folder/work',
    ),
    (
      'another chat failed to open',
      false,
      (ProviderContainer container) =>
          (container.read(conversationSelectionProvider.notifier) as _Opening)
            ..begin()
            ..fail(),
      '/folder/work',
    ),
  ]) {
    // The folder still shows while a chat opens, and so does a refusal.
    for (final refused in [false, if (!name.startsWith('another chat')) true]) {
      testWidgets('a file ${refused ? 'refused' : 'read'} once $name takes '
          'nobody to a chat and says nothing', (tester) async {
        final reading = await sendReading(
          tester,
          branches: branches,
          refused: refused,
        );
        leave(reading.container);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        reading.finish();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(await reading.sent, isNull);
        expect(path(), at);
        expect(
          find.text(
            l10n.fileRefusalFileEmpty('tides.txt'),
            skipOffstage: false,
          ),
          findsNothing,
        );
        expect(reading.container.read(chatMessagesProvider), isEmpty);
        // The message stays where it was written, to be sent again.
        expect(reading.container.read(attachedFilesProvider), hasLength(1));
        expect(
          tester
              .widget<TextField>(
                find.byType(TextField, skipOffstage: false).first,
              )
              .controller!
              .text,
          'When is high tide?',
        );
      });
    }
  }
}
