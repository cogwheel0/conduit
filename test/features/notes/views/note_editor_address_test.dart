/// The address of a note's editor names the note it shows, also when it goes on
/// in another one: the sidebar's list marks that note, and opens the one it came
/// from. Over the app's own route for a note.
library;

import 'dart:async';

import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/features/navigation/widgets/conversation_tile.dart';
import 'package:conduit/features/notes/utils/note_from_chat.dart';
import 'package:conduit/features/notes/views/note_editor_page.dart';
import 'package:conduit/features/notes/widgets/notes_list_tab.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/go_router_navigator.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/remap_route_sync_provider.dart';
import 'package:conduit_core/features/sharing/providers/principal_lookup.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:drift/native.dart';
import 'package:fleather/fleather.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/attached_router.dart';

const _ledger = 'quay-ledger';

final class _Sync extends SyncEngine {
  final remaps = StreamController<RemapEvent>.broadcast(sync: true);

  @override
  Stream<RemapEvent> get remapEvents => remaps.stream;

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

final class _Api extends ApiService {
  _Api(WorkerManager workers)
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://harbour.invalid',
        ),
        workerManager: workers,
      );

  bool write = true;

  @override
  Future<Map<String, dynamic>> getNoteById(String id) async => {
    'id': id,
    'user_id': 'rae',
    'title': 'Quay ledger',
    'write_access': write,
    'data': {
      'content': {'md': 'Two ropes', 'html': '', 'json': null},
    },
    'meta': <String, dynamic>{},
    'access_grants': <Map<String, dynamic>>[],
    'created_at': 1713786305000000000,
    'updated_at': 1713786305000000000,
  };
}

final class _NoRedirects extends Fake
    with ChangeNotifier
    implements RouterNotifier {
  @override
  String? redirect(BuildContext context, GoRouterState state) => null;
}

GoRoute _routeNamed(Iterable<RouteBase> routes, String name) {
  GoRoute? find(Iterable<RouteBase> routes) {
    for (final route in routes) {
      if (route is GoRoute && route.name == name) return route;
      if (find(route.routes) case final found?) return found;
    }
    return null;
  }

  return find(routes)!;
}

void main() {
  late AppDatabase db;
  late _Api api;
  late _Sync sync;
  late ProviderContainer container;
  late GoRouter router;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final workers = WorkerManager();
    addTearDown(workers.dispose);
    api = _Api(workers);
    sync = _Sync();
    // The app's own table, for its route to a note.
    final app = ProviderContainer(
      overrides: [routerNotifierProvider.overrideWithValue(_NoRedirects())],
    );
    addTearDown(app.dispose);
    final appRouter = app.read(goRouterProvider);
    addTearDown(appRouter.dispose);
    router = GoRouter(
      initialLocation: Routes.chat,
      routes: [
        GoRoute(path: '/over', builder: (_, _) => const Text('Over it')),
        // The note's branch stays as it is while another one is shown.
        StatefulShellRoute.indexedStack(
          builder: (_, _, page) => Row(
            children: [
              const SizedBox(width: 320, child: Material(child: NotesListTab())),
              Expanded(child: page),
            ],
          ),
          branches: [
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: Routes.chat,
                  name: RouteNames.chat,
                  builder: (_, _) => const Text('The chat'),
                  routes: [
                    chatNoteRoute(
                      (state, child) =>
                          MaterialPage(key: state.pageKey, child: child),
                    ),
                  ],
                ),
                _routeNamed(
                  appRouter.configuration.routes,
                  RouteNames.noteEditor,
                ),
              ],
            ),
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: Routes.terminal,
                  builder: (_, _) => const Text('A terminal'),
                ),
              ],
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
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
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        connectivityStatusProvider.overrideWithValue(ConnectivityStatus.online),
        isOnlineProvider.overrideWithValue(true),
        appSettingsProvider.overrideWithValue(
          const AppSettings(slidingSidebarEnabled: true),
        ),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => WorkspaceCapabilities.all,
        ),
        syncEngineProvider.overrideWith(() => sync),
        routeNavigatorProvider.overrideWithValue(const GoRouterNavigator()),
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
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  FleatherEditor editor(WidgetTester tester) =>
      tester.widget<FleatherEditor>(find.byType(FleatherEditor));
  String shown(WidgetTester tester) =>
      editor(tester).controller.document.toPlainText().trim();
  void type(WidgetTester tester, String text) =>
      editor(tester).controller.replaceText(0, 0, text);
  Finder row(String id) => find.byKey(ValueKey('note-sidebar-row-$id'));
  Iterable<String> marked(WidgetTester tester) => [
    for (final tile in tester.widgetList<ChatStyleSidebarTile>(
      find.byType(ChatStyleSidebarTile),
    ))
      if (tile.selected)
        (tile.key! as ValueKey<String>).value.split('sidebar-row-').last,
  ];

  /// The shared note open, with words written here and stored.
  Future<void> open(WidgetTester tester, {bool fromChat = false}) async {
    tester.view
      ..physicalSize = const Size(1200, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await db.notesDao.mergeServerNote(
      serverRaw: await api.getNoteById(_ledger),
      readerId: 'ada',
    );
    container.listen(remapRouteSyncProvider, (_, _) {});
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
    await settle(tester);
    if (fromChat) {
      openNoteFromChat(_ledger);
    } else {
      await tester.tap(row(_ledger));
    }
    await tester.pumpAndSettle();
    type(tester, 'Three hooks. ');
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
  }

  /// The right to edit goes, and the words are kept in a note of one's own.
  Future<String> keep(WidgetTester tester) async {
    api.write = false;
    await db.notesDao.storeNoteAccessProjection(_ledger, writeAccess: false);
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('note-save-as-own')));
    await settle(tester);
    return (await db.select(db.notes).get())
        .map((note) => note.id)
        .singleWhere((id) => id != _ledger);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  }

  testWidgets('after Save as My Own Note the list marks the copy, opens the '
      'shared note, and Back goes where it went before', (tester) async {
    await open(tester);
    expect(marked(tester), [_ledger]);
    final copy = await keep(tester);
    expect(shown(tester), 'Three hooks. Two ropes');
    expect(marked(tester), [copy]);
    expect(router.state.matchedLocation, '/notes/$copy');
    // The shared one stays in the list, with its server's words.
    expect(row(_ledger), findsOneWidget);
    expect((await db.notesDao.getNote(_ledger))!.data, isNot(contains('hooks')));

    // Still the same editor: nothing was read again, or lost.
    type(tester, 'One lamp. ');
    await settle(tester);
    expect(shown(tester), 'One lamp. Three hooks. Two ropes');
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);

    await tester.tap(row(_ledger));
    await tester.pumpAndSettle();
    expect(marked(tester), [_ledger]);
    expect(shown(tester), 'Two ropes');

    await tester.tap(row(copy));
    await tester.pumpAndSettle();
    expect(shown(tester), 'One lamp. Three hooks. Two ropes');
    await close(tester);
  });

  testWidgets('Back from the copy goes to the page before the shared note', (
    tester,
  ) async {
    await open(tester);
    await keep(tester);
    NavigationService.returnToPreviousPage(fallback: Routes.notes);
    await tester.pumpAndSettle();
    expect(router.state.matchedLocation, Routes.chat);
    await close(tester);
  });

  testWidgets('opened over the chat, the copy is over it too', (tester) async {
    await open(tester, fromChat: true);
    final copy = await keep(tester);
    expect(router.state.matchedLocation, '/chat/note/$copy');
    expect(shown(tester), 'Three hooks. Two ropes');
    router.pop();
    await tester.pumpAndSettle();
    expect(find.text('The chat'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a note deleted elsewhere while it is written in: the list marks '
      'the one it goes on in, and the typing goes on', (tester) async {
    await open(tester);
    type(tester, 'One lamp. ');
    final before = tester.state(find.byType(NoteEditorPage));
    await db.notesDao.letGoneNoteGo(_ledger, accountId: 'ada');
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    final copy = (await db.select(db.notes).getSingle()).id;
    expect(copy, isNot(_ledger));
    expect(marked(tester), [copy]);
    expect(shown(tester), 'One lamp. Three hooks. Two ropes');
    expect(tester.state(find.byType(NoteEditorPage)), same(before));
    await close(tester);
  });

  testWidgets('a page open over the editor stays there, and the address follows '
      'once it is closed', (tester) async {
    await open(tester);
    unawaited(router.push('/over'));
    await tester.pumpAndSettle();
    await db.notesDao.letGoneNoteGo(_ledger, accountId: 'ada');
    await settle(tester);
    expect(find.text('Over it'), findsOneWidget);
    router.pop();
    await tester.pumpAndSettle();
    expect(shown(tester), 'Three hooks. Two ropes');
    expect(marked(tester), [(await db.select(db.notes).getSingle()).id]);
    await close(tester);
  });

  /// The server's id for the note [from], as a sync brings it.
  Future<void> sent(WidgetTester tester, String from) async {
    await db.customStatement("UPDATE notes SET id = 'own-1' WHERE id = ?", [
      from,
    ]);
    sync.remaps.add(
      RemapEvent(fromId: from, toId: 'own-1', entityKind: 'note'),
    );
    db.markTablesUpdated([db.notes]);
    await settle(tester);
  }

  Future<String> goneElsewhere(WidgetTester tester) async {
    await db.notesDao.letGoneNoteGo(_ledger, accountId: 'ada');
    await settle(tester);
    return (await db.select(db.notes).getSingle()).id;
  }

  for (final isSent in [false, true]) {
    testWidgets('an editor out of sight as its note goes on in another one is '
        'come back to there${isSent ? ', sent meanwhile' : ''}', (
      tester,
    ) async {
      await open(tester);
      final before = tester.state(find.byType(NoteEditorPage));
      router.go(Routes.terminal);
      await tester.pumpAndSettle();
      var copy = await goneElsewhere(tester);
      if (isSent) {
        await sent(tester, copy);
        copy = 'own-1';
      }
      expect(find.text('A terminal'), findsOneWidget);
      NavigationService.returnToPreviousPage(fallback: Routes.notes);
      await tester.pumpAndSettle();
      expect(router.state.matchedLocation, '/notes/$copy');
      expect(marked(tester), [copy]);
      expect(shown(tester), 'Three hooks. Two ropes');
      expect(tester.state(find.byType(NoteEditorPage)), same(before));
      await close(tester);
    });
  }

  testWidgets('Back from a copy that was sent goes to the page before the '
      'shared note', (tester) async {
    await open(tester);
    await sent(tester, await keep(tester));
    expect(router.state.matchedLocation, '/notes/own-1');
    NavigationService.returnToPreviousPage(fallback: Routes.notes);
    await tester.pumpAndSettle();
    expect(router.state.matchedLocation, Routes.chat);
    await close(tester);
  });

  testWidgets('a note made here and opened by its route\'s name is found under '
      'its new id, too', (tester) async {
    await open(tester);
    final copy = await keep(tester);
    router.go(Routes.terminal);
    await tester.pumpAndSettle();
    router.goNamed(RouteNames.noteEditor, pathParameters: {'id': copy});
    await tester.pumpAndSettle();
    type(tester, 'One lamp. ');
    final before = tester.state(find.byType(NoteEditorPage));
    await sent(tester, copy);
    expect(router.state.matchedLocation, '/notes/own-1');
    expect(tester.state(find.byType(NoteEditorPage)), same(before));
    NavigationService.returnToPreviousPage(fallback: Routes.notes);
    await tester.pumpAndSettle();
    expect(router.state.matchedLocation, Routes.terminal);
    await close(tester);
  });

  testWidgets('a copy sent while a page is open over it is at its new address '
      'once that is closed', (tester) async {
    await open(tester);
    unawaited(router.push('/over'));
    await tester.pumpAndSettle();
    await sent(tester, await goneElsewhere(tester));
    expect(find.text('Over it'), findsOneWidget);
    router.pop();
    await tester.pumpAndSettle();
    expect(router.state.matchedLocation, '/notes/own-1');
    expect(marked(tester), ['own-1']);
    expect(shown(tester), 'Three hooks. Two ropes');
    await close(tester);
  });

  testWidgets('the copy gets its server\'s id while it is written in: the '
      'editor stays, and the list marks it', (tester) async {
    await open(tester);
    final copy = await keep(tester);
    type(tester, 'One lamp. ');
    final before = tester.state(find.byType(NoteEditorPage));
    await sent(tester, copy);
    expect(router.state.matchedLocation, '/notes/own-1');
    expect(marked(tester), ['own-1']);
    expect(tester.state(find.byType(NoteEditorPage)), same(before));
    expect(shown(tester), 'One lamp. Three hooks. Two ropes');
    await close(tester);
  });
}
