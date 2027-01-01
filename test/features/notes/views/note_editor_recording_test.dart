import 'dart:async';
import 'dart:io';

import 'package:conduit/features/notes/views/note_editor_page.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';
import 'package:conduit_core/features/sharing/providers/principal_lookup.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:fleather/fleather.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _tides = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';

class _QuietSyncEngine extends SyncEngine {
  @override
  Future<void> sendRestingNotes() async {}

  @override
  Future<void> drainNow() async {}

  @override
  Future<void> drainOutbox() async {}

  @override
  Future<PullResult?> requestPull({required String reason}) async => null;

  @override
  Future<void> reconcileNow() async {}
}

/// Has the note as [text], and takes a recording once [takes] is done.
class _Notes extends ApiService {
  _Notes()
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://chat.example.com',
        ),
        workerManager: WorkerManager(),
      );

  String text = 'High at six';
  int updatedAt = 1713786305000000000;
  final takes = Completer<void>();
  var reads = 0;

  /// What the note lists as its files.
  List<Map<String, dynamic>> files = [];

  /// Somebody else writes [words] in it.
  void isWritten(String words) {
    text = words;
    updatedAt += 60000000000;
  }

  @override
  Future<String> uploadFile(
    String filePath,
    String fileName, {
    String? contentType,
    Map<String, dynamic>? metadata,
    CancelToken? cancelToken,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await takes.future;
    return 'take-1';
  }

  @override
  Future<List<FileInfo>?> searchFilesForSession({
    String? query,
    String? contentType,
    int? limit,
    int? offset,
    ApiAuthSnapshot? authSnapshot,
    CancelToken? cancelToken,
  }) async => const [];

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    reads++;
    return {
      'id': id,
      'user_id': 'ada',
      'title': 'Tide times',
      'write_access': true,
      'data': {
        'content': {'md': text, 'html': '', 'json': null},
        'files': files,
      },
      'meta': <String, dynamic>{},
      'access_grants': <Map<String, dynamic>>[],
      'created_at': 1713786305000000000,
      'updated_at': updatedAt,
    };
  }
}

void main() {
  late AppDatabase db;
  late _Notes api;
  late ProviderContainer container;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    api = _Notes();
    addTearDown(api.dispose);
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'ada',
            username: 'ada',
            email: 'ada@example.com',
            role: 'user',
          ),
        ),
        connectivityStatusProvider.overrideWithValue(ConnectivityStatus.online),
        isOnlineProvider.overrideWithValue(true),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => WorkspaceCapabilities.all,
        ),
        syncEngineProvider.overrideWith(_QuietSyncEngine.new),
        workspacePrincipalLookupProvider.overrideWithValue(
          WorkspacePrincipalLookup(
            fetchUser: (_) async => null,
            fetchGroups: () async => const [],
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<AppLocalizations> open(WidgetTester tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const NoteEditorPage(noteId: _tides),
        ),
      ),
    );
    await settle(tester);
    return AppLocalizations.of(tester.element(find.byType(NoteEditorPage)))!;
  }

  String shown(WidgetTester tester) => tester
      .widget<FleatherEditor>(find.byType(FleatherEditor))
      .controller
      .document
      .toPlainText()
      .trim();

  FleatherController editor(WidgetTester tester) =>
      tester.widget<FleatherEditor>(find.byType(FleatherEditor)).controller;

  /// What is stored here, each note's text.
  Future<List<String>> stored() async => [
    for (final row in await db.select(db.notes).get())
      notePageMarkdown(decodeNoteData(row.data), kNoteMainPageId),
  ];

  /// The open note has a recording that is on its way to the server.
  Future<void> records(WidgetTester tester) async {
    final folder = Directory.systemTemp.createTempSync('note-editor');
    addTearDown(() => folder.deleteSync(recursive: true));
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          ..setMockMethodCallHandler(paths, (_) async => folder.path);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    await tester.runAsync(() async {
      final file = await File('${folder.path}/take.m4a').writeAsBytes([1]);
      await NoteAudioUploadStore(
        applicationSupportDirectory: () async => folder,
        temporaryDirectory: () async => folder,
      ).stage(
        source: file,
        serverId: 'harbour',
        accountId: noteAudioAccountId('ada')!,
        noteId: _tides,
        fileName: 'take.m4a',
      );
    });
  }

  /// It is taken, and in the note.
  Future<void> isTaken(WidgetTester tester, {bool saves = true}) async {
    var taken = false;
    final row = db.select(db.notes)..where((note) => note.id.equals(_tides));
    final rows = row.watchSingleOrNull().listen(
      (note) => taken |= note?.data.contains('take-1') ?? false,
    );
    api.takes.complete();
    // Each file access ends outside of the test's own time.
    for (var i = 0; i < 400 && !taken; i++) {
      await tester.runAsync(pumpEventQueue);
      await tester.pump();
    }
    unawaited(rows.cancel());
    expect(taken, isTrue, reason: 'the recording never came into the note');
    if (saves) await settle(tester);
  }

  testWidgets(
    'a recording brings what somebody else wrote since onto the page, '
    'and what is typed next is no other edit',
    (tester) async {
      await records(tester);
      await open(tester);
      expect(shown(tester), 'High at six');
      editor(tester).updateSelection(const TextSelection.collapsed(offset: 4));
      api.isWritten('High at six\n\nLow at noon');
      await isTaken(tester);
      expect(await stored(), ['High at six\n\nLow at noon']);
      expect(shown(tester), 'High at six\nLow at noon');
      expect(editor(tester).selection.baseOffset, 4);

      editor(tester).replaceText(0, 0, 'Spring: ');
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      expect(await stored(), ['Spring: High at six\n\nLow at noon']);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets('words that are not stored yet stay on the page, and the note is '
      'not read anew below them', (tester) async {
    await records(tester);
    await open(tester);
    final reads = api.reads;
    api.isWritten('High at six\n\nLow at noon');
    editor(tester).replaceText(0, 0, 'Spring: ');
    await isTaken(tester, saves: false);
    expect(api.reads, reads);
    expect(shown(tester), 'Spring: High at six');
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    // The sender meets the other text, as with any words of both.
    expect(await stored(), ['Spring: High at six']);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a file taken off brings what somebody else wrote since, too', (
    tester,
  ) async {
    api.files = [
      {'id': 'chart', 'type': 'file', 'name': 'chart.pdf'},
    ];
    final l10n = await open(tester);
    api.isWritten('High at six\n\nLow at noon');
    await tester.tap(find.byIcon(Icons.cancel_rounded));
    await settle(tester);
    await tester.tap(find.text(l10n.delete).last);
    await settle(tester);
    expect(find.text('chart.pdf'), findsNothing);
    expect(shown(tester), 'High at six\nLow at noon');
    editor(tester).replaceText(0, 0, 'Spring: ');
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(await stored(), ['Spring: High at six\n\nLow at noon']);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  for (final ownWords in [false, true]) {
    testWidgets('a file taken off goes with the card that the open page gained '
        'of it${ownWords ? ', and words not stored yet stay' : ''}', (
      tester,
    ) async {
      api.files = [
        {'id': 'chart', 'type': 'file', 'name': 'chart.pdf'},
      ];
      await records(tester);
      final l10n = await open(tester);
      api.isWritten('High at six\n\n[chart.pdf](/api/v1/files/chart/content)');
      await isTaken(tester);
      final card = find.byKey(const ValueKey('note-file-card-chart'));
      expect(card, findsOneWidget);
      // The page looks whether there is something to save, as after any change.
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      if (ownWords) editor(tester).replaceText(0, 0, 'Spring: ');
      await tester.tap(find.byIcon(Icons.cancel_rounded).first);
      await settle(tester);
      await tester.tap(find.text(l10n.delete).last);
      await settle(tester);
      expect(card, findsNothing);
      expect(shown(tester), '${ownWords ? 'Spring: ' : ''}High at six');
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      expect(await stored(), ['${ownWords ? 'Spring: ' : ''}High at six']);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    });
  }
}
