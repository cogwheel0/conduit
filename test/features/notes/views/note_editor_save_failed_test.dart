import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/notes/views/note_editor_page.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/sharing/providers/principal_lookup.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/native.dart';
import 'package:fleather/fleather.dart';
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

  /// What a pull finds out.
  Future<void> Function()? finds;

  @override
  Future<void> reconcileNow() async => finds?.call();
}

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

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    return {
      'id': id,
      'user_id': 'ada',
      'title': 'Tide times',
      'write_access': true,
      'data': {
        'content': {'md': 'High at six', 'html': '', 'json': null},
      },
      'meta': <String, dynamic>{},
      'access_grants': <Map<String, dynamic>>[],
      'created_at': 1713786305000000000,
      'updated_at': 1713786305000000000,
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

  testWidgets('a save that failed says so in words, and the text stays', (
    tester,
  ) async {
    final l10n = await open(tester);
    await db.customStatement(
      'CREATE TRIGGER full BEFORE UPDATE ON notes '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    tester
        .widget<FleatherEditor>(find.byType(FleatherEditor))
        .controller
        .replaceText(0, 0, 'Low at noon. ');
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);

    expect(find.text(l10n.noteSaveFailed), findsOneWidget);
    expect(find.textContaining('disk full'), findsNothing);
    expect(shown(tester), 'Low at noon. High at six');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });

  for (final written in ['saved', 'being typed', 'typed after it']) {
    testWidgets('a note deleted elsewhere while it is open goes on in the note '
        'that is left of it, which is said, its words $written', (
      tester,
    ) async {
      final l10n = await open(tester);
      void type(String text) => tester
          .widget<FleatherEditor>(find.byType(FleatherEditor))
          .controller
          .replaceText(0, 0, text);
      Future<void> save() async {
        await tester.pump(const Duration(seconds: 1));
        await settle(tester);
      }

      if (written != 'typed after it') {
        type('Low at noon. ');
        await save();
      }
      if (written == 'being typed') type('Wind. ');
      await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
      final gone = find.text(
        '${l10n.noteNotFound}\n${l10n.noteMissingMessage}',
      );
      if (written == 'typed after it') {
        await settle(tester);
        expect(gone, findsOneWidget);
        expect(shown(tester), 'High at six');
        type('Low at noon. ');
      }
      await save();

      expect(find.text(l10n.noteRecovered), findsOneWidget);
      expect(gone, findsNothing);
      type('Fog. ');
      await save();
      final row = await db.select(db.notes).getSingle();
      expect(row.id, startsWith('local:'));
      expect(
        shown(tester),
        'Fog. ${written == 'being typed' ? 'Wind. ' : ''}'
        'Low at noon. High at six',
      );
      expect(
        Note.fromJson(noteRowToServer(row)).markdownContent.trim(),
        shown(tester),
      );
      expect(find.text(row.title), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });
  }

  Future<void> pull(WidgetTester tester) async {
    unawaited(
      tester
          .widget<RefreshIndicator>(find.byType(RefreshIndicator))
          .onRefresh(),
    );
    await settle(tester);
  }

  testWidgets('a note that is listed again under its id is gone no more', (
    tester,
  ) async {
    final l10n = await open(tester);
    await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
    await settle(tester);
    expect(find.textContaining(l10n.noteMissingMessage), findsOneWidget);

    await db.notesDao.mergeServerNote(
      serverRaw: await api.getNoteById(_tides),
      readerId: 'ada',
    );
    await pull(tester);
    expect(find.textContaining(l10n.noteMissingMessage), findsNothing);
    expect(shown(tester), 'High at six');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a pull that finds the open note gone shows that in its place, '
      'also when the page is told first', (tester) async {
    final l10n = await open(tester);
    final engine =
        container.read(syncEngineProvider.notifier) as _QuietSyncEngine;
    engine.finds = () async {
      await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    };
    await pull(tester);
    expect(find.text(l10n.noteNotFound), findsOneWidget);
    expect(find.byType(FleatherEditor), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });

  for (final left in [false, true])
    testWidgets('that a note was deleted elsewhere is said on the iPhone once '
        'Settings has closed${left ? ', but not to the next account' : ''}', (
      tester,
    ) async {
      final l10n = await open(tester);
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
      PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final bridge = NativeSheetBridge.instance..debugSettingsSheetOpen = true;
      addTearDown(() => bridge.debugSettingsSheetOpen = false);
      await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
      tester
          .widget<FleatherEditor>(find.byType(FleatherEditor))
          .controller
          .replaceText(0, 0, 'Low at noon. ');
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(shown(tester), 'Low at noon. High at six');
      expect(find.text(l10n.noteRecovered), findsNothing);

      if (left) container.invalidate(openWebUiAuthSessionEpochProvider);
      bridge.onDismissed();
      await tester.pump();
      expect(
        find.text(l10n.noteRecovered),
        left ? findsNothing : findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });

  testWidgets('a new title alone brings no note back that was deleted '
      'elsewhere, and goes with what is written in it after', (tester) async {
    final l10n = await open(tester);
    await db.notesDao.letGoneNoteGo(_tides, accountId: 'ada');
    await tester.enterText(find.byType(TextField).first, 'Tide table');
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);

    expect(await db.select(db.notes).get(), isEmpty);
    expect(find.text('Tide table'), findsOneWidget);
    expect(shown(tester), 'High at six');
    expect(find.textContaining(l10n.noteMissingMessage), findsOneWidget);
    // Pulled down once more, it is still there to read.
    await pull(tester);
    expect(find.text('Tide table'), findsOneWidget);
    expect(shown(tester), 'High at six');
    expect(find.textContaining(l10n.noteMissingMessage), findsOneWidget);
    // Nothing is left to save, which would hold the page open.
    expect(
      tester.widgetList<PopScope>(find.byType(PopScope)).map((it) => it.canPop),
      isNot(contains(false)),
    );

    tester
        .widget<FleatherEditor>(find.byType(FleatherEditor))
        .controller
        .replaceText(0, 0, 'Low at noon. ');
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    expect(find.text(l10n.noteRecovered), findsOneWidget);
    final row = await db.select(db.notes).getSingle();
    expect(row.title, 'Tide table');
    expect(
      Note.fromJson(noteRowToServer(row)).markdownContent.trim(),
      'Low at noon. High at six',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });
}
