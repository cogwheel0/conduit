import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/utility_components.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:conduit/features/chat/widgets/chat_export_sheet.dart';
import 'package:conduit/features/chat/services/chat_backup_files.dart';
import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart'
    show DatabaseConnection, Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

final _en = AppLocalizationsEn();

class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const <Conversation>[];
}

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'model-1', name: 'Model 1'),
  ];
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const <Folder>[];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const <Tool>[];
}

class _SelectedModel extends SelectedModel {
  @override
  Model? build() => const Model(id: 'model-1', name: 'Model 1');
}

class _Active extends ActiveConversationNotifier {
  _Active(this.initial);

  final Conversation? initial;

  @override
  Conversation? build() => initial;
}

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const <ChatMessage>[];
}

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

class _Settings extends AppSettingsNotifier {
  _Settings(this.advanced);

  final bool advanced;

  @override
  AppSettings build() => AppSettings(advancedFeaturesEnabled: advanced);
}

final class _Files implements ChatBackupFiles {
  final texts = <({String name, String text, String mimeType})>[];

  @override
  Future<ChatBackupFile> create(String filename) => throw UnimplementedError();

  @override
  Future<void> deliver(ChatBackupFile file, {Rect? origin}) =>
      throw UnimplementedError();

  @override
  Future<void> deliverText(
    String filename,
    String text, {
    required String mimeType,
    Rect? origin,
    void Function()? checkpoint,
  }) async => texts.add((name: filename, text: text, mimeType: mimeType));

  @override
  Future<PickedChatFile?> pickImportFile() => throw UnimplementedError();
}

/// The real file adapter, noting when the export hands it a file and when it
/// is done with it: shared, or refused and removed.
final class _Watched implements ChatBackupFiles {
  _Watched(this._files);

  final ChatBackupFiles _files;
  var started = false;
  var finished = false;

  @override
  Future<ChatBackupFile> create(String filename) => _files.create(filename);

  @override
  Future<void> deliver(ChatBackupFile file, {Rect? origin}) =>
      _files.deliver(file, origin: origin);

  @override
  Future<void> deliverText(
    String filename,
    String text, {
    required String mimeType,
    Rect? origin,
    void Function()? checkpoint,
  }) {
    started = true;
    return _files
        .deliverText(
          filename,
          text,
          mimeType: mimeType,
          origin: origin,
          checkpoint: checkpoint,
        )
        .whenComplete(() => finished = true);
  }

  @override
  Future<PickedChatFile?> pickImportFile() => _files.pickImportFile();
}

ApiService _api() => ApiService(
  serverConfig: const ServerConfig(
    id: 'page',
    name: 'page',
    url: 'https://page.example.test',
  ),
  workerManager: WorkerManager(),
);

Conversation _chat({
  ChatStorageKind storage = ChatStorageKind.openWebUi,
  String id = 'stored-chat',
}) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'A chat',
    createdAt: DateTime.utc(2026, 7, 13),
    updatedAt: DateTime.utc(2026, 7, 13),
  ),
  storage,
);

Map<String, dynamic> _message(
  String id, {
  String? parent,
  List<String> children = const [],
  String role = 'user',
}) => {
  'id': id,
  'parentId': parent,
  'childrenIds': children,
  'role': role,
  'content': 'text of $id',
  'timestamp': 1,
};

/// An in-memory database whose watches close at once. The core watches the
/// stored chat on screen, and drift otherwise closes that watch on a timer the
/// fake clock never runs. Closing the database waits for that timer.
AppDatabase _memoryDatabase() => AppDatabase(
  DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true),
);

void main() {
  late bool previousWarning;
  setUpAll(() {
    previousWarning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarning;
  });

  late AppDatabase db;
  late _Files files;
  late ProviderContainer pageContainer;
  Object epoch = Object();

  setUp(() async {
    db = _memoryDatabase();
    files = _Files();
    epoch = Object();
    // A chat with two answers to its first message and an edit the server has
    // not received, so the export has to come from the device and carry both
    // branches.
    await db.chatsDao.upsertServerChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: 'stored-chat',
        title: 'Original title',
        createdAt: 1,
        updatedAt: 2,
        blob: <String, dynamic>{
          'title': 'Original title',
          'history': <String, dynamic>{
            'currentId': 'a2',
            'messages': <String, dynamic>{
              'u1': _message('u1', children: ['a1', 'a2']),
              'a1': _message('a1', parent: 'u1', role: 'assistant'),
              'a2': _message('a2', parent: 'u1', role: 'assistant'),
            },
          },
        },
      ),
      userId: 'me',
    );
    await db.chatsDao.updateEnvelopeWithOutbox(
      'stored-chat',
      title: const Value('A chat'),
      enqueue: true,
    );
  });
  tearDown(() => db.close());

  Future<void> mountPage(
    WidgetTester tester, {
    bool advanced = false,
    Conversation? active,
    Map<String, dynamic> permissions = const {},
    ChatBackupFiles? backupFiles,
  }) async {
    final originalErrorWidgetBuilder = ErrorWidget.builder;
    final originalFlutterErrorOnError = FlutterError.onError;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ErrorWidget.builder = originalErrorWidgetBuilder;
      FlutterError.onError = originalFlutterErrorOnError;
    });
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        directLocalDatabaseProvider.overrideWith((ref) {
          final onDevice = _memoryDatabase();
          ref.onDispose(() => unawaited(onDevice.close()));
          return onDevice;
        }),
        appSettingsProvider.overrideWith(() => _Settings(advanced)),
        apiServiceProvider.overrideWithValue(_api()),
        isAuthenticatedProvider2.overrideWithValue(false),
        reviewerModeProvider.overrideWithValue(false),
        selectedModelProvider.overrideWith(_SelectedModel.new),
        activeConversationProvider.overrideWith(() => _Active(active)),
        chatMessagesProvider.overrideWith(_Messages.new),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        isChatStreamingProvider.overrideWith((ref) => false),
        conversationsProvider.overrideWith(_Conversations.new),
        modelsProvider.overrideWith(_Models.new),
        foldersProvider.overrideWith(_Folders.new),
        foldersAvailableProvider.overrideWithValue(true),
        toolsListProvider.overrideWith(_Tools.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'me',
            email: 'me@example.test',
            role: 'user',
          ),
        ),
        openWebUiChatSettingsAccessProvider.overrideWith(
          (ref) async => OpenWebUiChatSettingsAccess.all,
        ),
        userPermissionsProvider.overrideWith((ref) async => permissions),
        chatBackupFilesProvider.overrideWithValue(backupFiles ?? files),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
      ],
    );
    pageContainer = container;
    addTearDown(container.dispose);
    container.listen(openWebUiChatSettingsAccessProvider, (_, _) {});
    await container.read(openWebUiChatSettingsAccessProvider.future);
    await container.read(userPermissionsProvider.future);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: NavigationService.navigatorKey,
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChatPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openOverflow(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
  }

  /// The file the export hands over. It reads the database on the real event
  /// loop and goes on with a frame, so the two take turns until it is there;
  /// the bound only ends a broken export.
  Future<({String name, String text, String mimeType})> handedOver(
    WidgetTester tester,
  ) async {
    for (var turn = 0; turn < 5000 && files.texts.isEmpty; turn++) {
      await tester.runAsync(() => Future<void>(() {}));
      await tester.pump(const Duration(milliseconds: 25));
    }
    await tester.pump(const Duration(seconds: 1));
    return files.texts.single;
  }

  testWidgets('Export is in the overflow without Advanced, and offers a '
      'backup or a transcript', (tester) async {
    await mountPage(tester, active: _chat());

    await openOverflow(tester);
    expect(find.text(_en.chatExportAction), findsOneWidget);
    await tester.tap(find.text(_en.chatExportAction));
    await tester.pumpAndSettle();

    expect(find.text(_en.chatExportJson), findsOneWidget);
    expect(find.text(_en.chatExportJsonDescription), findsOneWidget);
    expect(find.text(_en.chatExportMarkdown), findsOneWidget);
    // The transcript says what it is, so it cannot be mistaken for a backup.
    expect(find.text(_en.chatExportMarkdownDescription), findsOneWidget);
  });

  for (final (name, stored) in [
    (
      'a chat its server does not have yet offers what can be done with it here',
      true,
    ),
    ('a temporary chat offers none of a chat\'s own actions', false),
  ]) {
    testWidgets(name, (tester) async {
      final chat = _chat(id: 'local:draft');
      await mountPage(
        tester,
        active: stored ? chat : chat.copyWith(metadata: const {}),
      );

      final more = find.byIcon(Icons.more_vert);
      if (more.evaluate().isNotEmpty) await openOverflow(tester);
      final own = [
        _en.pin,
        _en.archive,
        _en.shareChat,
        _en.rename,
        _en.move,
        _en.delete,
      ];
      expect([
        for (final label in own)
          if (find.text(label).evaluate().isNotEmpty) label,
      ], stored ? own : isEmpty);
      for (final label in [
        _en.generateTitle,
        _en.libreChatDuplicateChat,
        _en.markAsUnread,
        _en.chatExportAction,
      ]) {
        expect(find.text(label), findsNothing);
      }
    });
  }

  testWidgets('the backup is the whole chat with every branch and the unsent '
      'edit, as a JSON file', (tester) async {
    await mountPage(tester, active: _chat());

    await openOverflow(tester);
    await tester.tap(find.text(_en.chatExportAction));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chat-export-backup')));
    await tester.pump();
    // The sheet stays up and says the export is being read.
    expect(find.text(_en.chatExportPreparing), findsOneWidget);
    final file = await handedOver(tester);
    expect(find.text(_en.chatExportPreparing), findsNothing);
    expect(find.text(_en.chatExportJson), findsNothing);

    expect(file.name, matches(RegExp(r'^A chat-\d+\.json$')));
    expect(file.mimeType, 'application/json');
    final exported = jsonDecode(file.text) as List<dynamic>;
    final chat = exported.single as Map<String, dynamic>;
    expect(chat['id'], 'stored-chat');
    final messages =
        ((chat['chat'] as Map)['history'] as Map)['messages'] as Map;
    // The branch the chat is not on is still in the file.
    expect(messages.keys, containsAll(['u1', 'a1', 'a2']));
    // The edit the server never received is the one exported.
    expect(chat['title'], 'A chat');
    expect(
      find.text(_en.chatExportUnsentNote),
      findsOneWidget,
      reason: 'the user is told the file holds unsent changes',
    );
  });

  testWidgets('the transcript is Markdown of the active branch only', (
    tester,
  ) async {
    await mountPage(tester, active: _chat());

    await openOverflow(tester);
    await tester.tap(find.text(_en.chatExportAction));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chat-export-transcript')));
    final file = await handedOver(tester);
    expect(file.name, matches(RegExp(r'^A chat-\d+\.md$')));
    expect(file.mimeType, 'text/markdown');
    expect(file.text, startsWith('# A chat\n'));
    expect(file.text, contains('text of u1'));
    expect(file.text, contains('text of a2'));
    expect(file.text, isNot(contains('text of a1')));
  });

  testWidgets('the sheet closes for a tapped notification, but not while it '
      'reads an export, which is still handed over', (tester) async {
    await mountPage(tester, active: _chat());
    final transcript = find.byKey(const Key('chat-export-transcript'));
    Future<void> open() async {
      await openOverflow(tester);
      await tester.tap(find.text(_en.chatExportAction));
      await tester.pumpAndSettle();
      expect(transcript, findsOneWidget);
    }

    await open();
    expect(NavigationService.closeOverChat(), isTrue);
    await tester.pumpAndSettle();
    expect(transcript, findsNothing);

    await open();
    await tester.tap(transcript);
    await tester.pump();
    expect(NavigationService.closeOverChat(), isFalse);
    expect(await handedOver(tester), isNotNull);
    await tester.pumpAndSettle();
    expect(transcript, findsNothing);
  });

  testWidgets('the sheet scrolls where it does not fit: large text on a small '
      'screen on its side', (tester) async {
    tester.view
      ..physicalSize = const Size(568, 320)
      ..devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    late BuildContext context;
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [chatBackupFilesProvider.overrideWithValue(files)],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Consumer(
            builder: (c, r, _) {
              context = c;
              ref = r;
              return const Scaffold();
            },
          ),
        ),
      ),
    );
    unawaited(
      showChatExportSheet(
        context,
        ref,
        _chat(storage: ChatStorageKind.directLocal),
        offer: ChatExportOffer.readable,
      ),
    );
    await tester.pumpAndSettle();

    final thinking = find.byKey(const Key('chat-export-thinking'));
    await tester.ensureVisible(thinking);
    await tester.pumpAndSettle();
    await tester.tap(thinking);
    await tester.pumpAndSettle();
    expect(tester.widget<UtilityRow>(thinking).toggled, isFalse);
    // An overflow would have failed the test by now.
    await tester.tap(find.byType(SheetCloseButton));
    await tester.pumpAndSettle();
  });

  testWidgets('Export uses the download icon and comes before Delete, which '
      'ends the menu', (tester) async {
    await mountPage(tester, active: _chat());

    await openOverflow(tester);
    expect(find.byIcon(Icons.file_download_outlined), findsOneWidget);
    final export = tester.getTopLeft(find.text(_en.chatExportAction)).dy;
    final delete = tester.getTopLeft(find.text(_en.delete).last).dy;
    expect(export, lessThan(delete));
    for (final label in [_en.rename, _en.chatExportAction]) {
      final finder = find.text(label);
      if (finder.evaluate().isEmpty) continue;
      expect(tester.getTopLeft(finder.first).dy, lessThan(delete));
    }
  });

  testWidgets('an account that may not export is not offered it', (
    tester,
  ) async {
    await mountPage(
      tester,
      active: _chat(),
      permissions: const {
        'chat': {'export': false},
      },
    );

    await openOverflow(tester);
    expect(find.text(_en.chatExportAction), findsNothing);
  });

  testWidgets('a chat of a model on this device is saved as a transcript, '
      'without its thinking when that is off, and says why there is no '
      'backup', (tester) async {
    await mountPage(
      tester,
      active: _chat(storage: ChatStorageKind.directLocal),
    );
    await tester.runAsync(
      () => pageContainer
          .read(directLocalDatabaseProvider)
          .chatsDao
          .upsertServerChat(
            rows: ChatBlobMapper.blobToRows(
              chatId: 'stored-chat',
              title: 'A chat',
              createdAt: 1,
              updatedAt: 2,
              blob: {
                'title': 'A chat',
                'history': {
                  'currentId': 'a1',
                  'messages': {
                    'u1': _message('u1', children: ['a1']),
                    'a1': {
                      ..._message('a1', parent: 'u1', role: 'assistant'),
                      'content': '<think>Hm.</think>\nAt noon.',
                    },
                  },
                },
              },
            ),
            userId: null,
          ),
    );

    await openOverflow(tester);
    await tester.tap(find.text(_en.chatExportAction));
    await tester.pumpAndSettle();
    expect(find.text(_en.chatExportNoBackup), findsOneWidget);
    await tester.tap(find.byKey(const Key('chat-export-backup')));
    await tester.pump();
    expect(find.text(_en.chatExportPreparing), findsNothing);

    await tester.tap(find.byKey(const Key('chat-export-thinking')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('chat-export-transcript')));

    expect(
      (await handedOver(tester)).text,
      '# A chat\n\n## User\n\ntext of u1\n\n## Assistant\n\nAt noon.\n',
    );
  });

  // The real file adapter, with the temporary directory held back: the export
  // has read the chat and is staging the file when the user's state changes.
  group('a file being staged for the share sheet', () {
    for (final (format, key, extension) in [
      ('backup', 'chat-export-backup', 'json'),
      ('transcript', 'chat-export-transcript', 'md'),
    ]) {
      group(format, () {
        late Directory staged;
        late Completer<Directory> directory;
        late List<ShareParams> shared;
        late _Watched adapter;

        /// The export reaches the adapter, and the adapter stages the file,
        /// through real file I/O: each step completes on the real event loop,
        /// and the export only takes the next one when a frame is pumped. The
        /// two take turns until [done], however slow the disk is (the bound
        /// only stops a broken export from hanging the test), then the page
        /// shows where it got to.
        Future<void> pumpUntil(
          WidgetTester tester,
          bool Function() done, {
          required String reason,
        }) async {
          for (var i = 0; i < 1000 && !done(); i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 25));
          }
          expect(done(), isTrue, reason: reason);
          await tester.pumpAndSettle();
        }

        Future<void> startExport(WidgetTester tester) async {
          staged = (await tester.runAsync(
            () => Directory.systemTemp.createTemp('conduit-export-owner-'),
          ))!;
          addTearDown(() => staged.delete(recursive: true));
          directory = Completer<Directory>();
          shared = [];
          adapter = _Watched(
            PlatformChatBackupFiles(
              tempDirectory: () => directory.future,
              share: (params) async {
                shared.add(params);
                return const ShareResult('', ShareResultStatus.success);
              },
            ),
          );
          await mountPage(tester, active: _chat(), backupFiles: adapter);
          await openOverflow(tester);
          await tester.tap(find.text(_en.chatExportAction));
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(Key(key)));
          await pumpUntil(
            tester,
            () => adapter.started,
            reason: 'the export never reached staging',
          );
          expect(shared, isEmpty);
        }

        /// Lets the adapter share or refuse the file.
        Future<void> finishStaging(WidgetTester tester) => pumpUntil(
          tester,
          () => adapter.finished,
          reason: 'staging never finished',
        );

        Future<List<String>> stagedNames(WidgetTester tester) async =>
            (await tester.runAsync(() async {
              final root = Directory('${staged.path}/workspace_exports');
              if (!await root.exists()) return <String>[];
              return [
                for (final entity in root.listSync(recursive: true))
                  if (entity is File) entity.path.split('/').last,
              ];
            }))!;

        testWidgets('is not shared once the account session changed, and is '
            'not left behind', (tester) async {
          await startExport(tester);

          epoch = Object();
          pageContainer.invalidate(openWebUiAuthSessionEpochProvider);
          directory.complete(staged);
          await finishStaging(tester);

          expect(shared, isEmpty);
          expect(await stagedNames(tester), isEmpty);
          expect(find.text(_en.chatExportFailed), findsOneWidget);
        });

        testWidgets('is still shared when only the open chat changed', (
          tester,
        ) async {
          await startExport(tester);

          pageContainer.read(activeConversationProvider.notifier).set(null);
          directory.complete(staged);
          await finishStaging(tester);

          // The chat the user chose to export is the one that is exported,
          // wherever they navigated meanwhile.
          final handed = shared.single.files!.single;
          expect(handed.name, matches(RegExp('^A_chat-\\d+\\.$extension\$')));
          expect(await stagedNames(tester), [handed.name]);
          expect(find.text(_en.chatExportFailed), findsNothing);
        });
      });
    }
  });
}
