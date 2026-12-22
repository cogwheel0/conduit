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
    await tester.pumpWidget(_buildHarnessFromContainer(container));
    await tester.pumpAndSettle();
    // Attached once the folder's fresh draft is open, as a pick would be.
    (container.read(attachedFilesProvider.notifier) as _Tray).put(file);
    await tester.pump();
    return container;
  }

  for (final (name, toHermes, file, reason) in [
    (
      'one taken for Hermes, to another model',
      false,
      markHermesFile(_file('chart.png', 'data:image/png;base64,AQID')),
      kHermesFilesOnlyForHermesModelsMessage,
    ),
    (
      'one on another server',
      true,
      _file('tides.txt', 'server-file'),
      const HermesAttachmentsUnsupportedException().message,
    ),
    (
      'a PDF this Hermes does not take',
      true,
      _file('tides.pdf', 'hermes-local:pdf'),
      "Hermes can't read PDF attachments over this connection. "
          'Attach text or DOCX files instead.',
    ),
    (
      'one gone from the device',
      true,
      _file('tides.txt', 'hermes-local:gone'),
      'tides.txt could not be read.',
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

  testWidgets('a file is read once, before the folder is left, and a second '
      'Send meanwhile does nothing', (tester) async {
    // A PDF's first bytes, under a name read on the device, so its reading
    // waits on [reading].
    final directory = Directory.systemTemp.createTempSync('folder-hermes-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final document = File('${directory.path}/tides.txt')
      ..writeAsBytesSync(const [0x25, 0x50, 0x44, 0x46, 0x2d]);
    // Made outside the test's clock, where the send they gate runs.
    late Completer<void> started;
    late Completer<HermesPdfExtraction> reading;
    await tester.runAsync(() async {
      started = Completer<void>();
      reading = Completer<HermesPdfExtraction>();
    });
    var reads = 0;
    var ended = false;
    final container = await open(
      tester,
      _file('tides.txt', 'hermes-local:tides', file: document),
      db: AppDatabase(NativeDatabase.memory()),
      documents: HermesLocalDocumentService(
        pdfExtractor: (_, {required maxPages, required maxCharacters}) {
          reads++;
          if (!started.isCompleted) started.complete();
          return reading.future;
        },
      ),
    );
    final composer = tester.widget<ModernChatInput>(
      find.byType(ModernChatInput),
    );
    final media = container.read(mediaUploadControllerProvider);
    Future<Object?> send() => composer.onSendDraft!(
      'When is high tide?',
      media.captureSentAttachments(),
      (_) {},
    );

    await tester.runAsync(() async {
      unawaited(send().whenComplete(() => ended = true));
      await started.future.timeout(const Duration(seconds: 5));
      expect(await send(), isNull);
    });
    await tester.pump();
    expect(reads, 1);
    expect(path(), '/folder/work');
    expect(
      tester.widget<ModernChatInput>(find.byType(ModernChatInput)).enabled,
      isFalse,
    );

    reading.complete(
      const HermesPdfExtraction(text: 'High tide is at noon.', pageCount: 1),
    );
    // The server refuses the turn, so the send ends.
    for (var i = 0; i < 200 && !ended; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(ended, isTrue);
    expect(path(), '/chat');
    expect(
      container.read(chatMessagesProvider).first.files?.single['hermes_extracted_text'],
      'High tide is at noon.',
    );
    expect(reads, 1);
  });
}
