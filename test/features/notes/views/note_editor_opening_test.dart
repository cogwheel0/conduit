import 'package:conduit/features/notes/utils/note_from_chat.dart';
import 'package:conduit/features/notes/views/note_editor_page.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/sharing/providers/principal_lookup.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_refused_reads.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:fleather/fleather.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

const _tides = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';

final _online = NotifierProvider<_Online, bool>(_Online.new);

class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  set now(bool online) => state = online;
}

class _QuietSyncEngine extends SyncEngine {
  @override
  Future<void> sendRestingNotes() async {}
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

  String text = 'High at six';
  int updatedAt = 1713786305000000000;
  DioException? fails;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async {
    if (fails case final error?) throw error;
    return {
      'id': id,
      'user_id': 'ada',
      'title': 'Tide times',
      'write_access': true,
      'data': {
        'content': {'md': text, 'html': '', 'json': null},
      },
      'meta': <String, dynamic>{},
      'access_grants': <Map<String, dynamic>>[],
      'created_at': 1713786305000000000,
      'updated_at': updatedAt,
    };
  }
}

DioException _failure({int? status, Object? body}) {
  final request = RequestOptions(path: '/api/v1/notes/$_tides');
  return DioException(
    requestOptions: request,
    type: status == null
        ? DioExceptionType.connectionError
        : DioExceptionType.badResponse,
    response: status == null
        ? null
        : Response(requestOptions: request, statusCode: status, data: body),
  );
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
      retry: retryUnlessTailscaleRefused,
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
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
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

  Future<void> close(WidgetTester tester) =>
      tester.pumpWidget(const SizedBox.shrink());

  String shown(WidgetTester tester) => tester
      .widget<FleatherEditor>(find.byType(FleatherEditor))
      .controller
      .document
      .toPlainText()
      .trim();

  testWidgets('a note changed elsewhere since it was last open shows the '
      'change', (tester) async {
    await open(tester);
    expect(shown(tester), 'High at six');
    await close(tester);

    api
      ..text = 'High at seven'
      ..updatedAt += 60000000000;
    await open(tester);
    expect(shown(tester), 'High at seven');
    await close(tester);
  });

  testWidgets('a note not on the device says so while its server is not '
      'reached, and opens once it is', (tester) async {
    container.read(_online.notifier).now = false;
    final l10n = await open(tester);
    expect(find.text(l10n.noteNotOnDevice), findsOneWidget);

    container.read(_online.notifier).now = true;
    await settle(tester);
    expect(shown(tester), 'High at six');
    await close(tester);
  });

  for (final (how, failure) in [
    ('offline', null),
    ('not reached', _failure(status: 502, body: 'Bad gateway')),
    ('failing', _failure(status: 500, body: const {'detail': 'Failed'})),
  ]) {
    testWidgets('a note deleted on this device is not found, its server '
        '$how', (tester) async {
      await db
          .into(db.notes)
          .insert(
            NotesCompanion.insert(
              id: _tides,
              title: 'Tide times',
              createdAt: 1,
              updatedAt: 1,
              deleted: const Value(true),
            ),
          );
      api.fails = failure;
      container.read(_online.notifier).now = failure != null;
      final l10n = await open(tester);
      expect(find.text(l10n.noteNotFound), findsOneWidget);
      await close(tester);
    });
  }

  testWidgets('only a server that was not reached leaves it open whether the '
      'note is there', (tester) async {
    for (final (failure, reached) in [
      (_failure(), false),
      (_failure(status: 502, body: 'Bad gateway'), false),
      (_failure(status: 404, body: '404 page not found'), false),
      (_failure(status: 404, body: const {'detail': 'Not found'}), true),
    ]) {
      api.fails = failure;
      final l10n = await open(tester);
      // A dropped connection is tried again first.
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 400));
      await settle(tester);
      expect(
        find.text(reached ? l10n.noteNotFound : l10n.noteNotOnDevice),
        findsOneWidget,
        reason: '$failure',
      );
      await close(tester);
      await tester.pump(const Duration(seconds: 10));
    }
  });

  group('a note opened from a chat', () {
    late GoRouter router;

    /// The chat with a draft in its message box, and the note over it.
    Future<void> openOver(WidgetTester tester) async {
      router = GoRouter(
        initialLocation: Routes.chat,
        routes: [
          GoRoute(
            path: Routes.chat,
            name: RouteNames.chat,
            builder: (_, _) => const Material(child: TextField()),
            routes: [
              chatNoteRoute(
                (state, child) =>
                    MaterialPage(key: state.pageKey, child: child),
              ),
            ],
          ),
          GoRoute(
            path: Routes.noteEditor,
            name: RouteNames.noteEditor,
            builder: (_, state) =>
                NoteEditorPage(noteId: state.pathParameters['id']!),
          ),
        ],
      );
      NavigationService.attachRouter(router);
      addTearDown(router.dispose);
      addTearDown(NavigationService.detachRouter);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: router,
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'And at noon?');
      openNoteFromChat(_tides);
      await tester.pumpAndSettle();
      expect(find.byType(NoteEditorPage), findsOneWidget);
    }

    void expectTheChat() {
      expect(find.byType(NoteEditorPage), findsNothing);
      expect(find.text('And at noon?'), findsOneWidget);
      expect(router.state.matchedLocation, Routes.chat);
    }

    testWidgets("leads back to it as it was, by the system's back and by the "
        "page's own", (tester) async {
      await openOver(tester);
      expect(shown(tester), 'High at six');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expectTheChat();

      openNoteFromChat(_tides);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('sidebar-page-back-button')),
      );
      await tester.pumpAndSettle();
      expectTheChat();
    });

    testWidgets('ends at the chat when there is no note to show', (
      tester,
    ) async {
      api.fails = _failure(status: 404, body: const {'detail': 'Not found'});
      await openOver(tester);
      await tester.tap(find.text('Go Back'));
      await tester.pumpAndSettle();
      expectTheChat();
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('ends at the chat when Notes is switched off', (tester) async {
      await openOver(tester);
      container.read(notesFeatureEnabledProvider.notifier).setEnabled(false);
      await tester.pumpAndSettle();
      expectTheChat();
    });
  });

  testWidgets('a note opened from the list keeps the sidebar button', (
    tester,
  ) async {
    await open(tester);
    expect(
      find.byKey(const ValueKey<String>('sidebar-page-back-button')),
      findsNothing,
    );
    await close(tester);
  });
}
