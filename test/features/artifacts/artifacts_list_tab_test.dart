import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/artifacts/providers/library_providers.dart';
import 'package:conduit/features/artifacts/widgets/artifacts_list_tab.dart';
import 'package:conduit/features/artifacts/widgets/library_tab.dart';
import 'package:conduit/features/chat/widgets/artifact_page_view.dart';
import 'package:conduit/features/navigation/widgets/sidebar_tab_registry.dart';
import 'package:conduit/features/notes/providers/notes_providers.dart';
import 'package:conduit/features/notes/widgets/notes_list_tab.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit_core/features/artifacts/artifact_opener.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifacts.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/attached_router.dart';

String _id(int n) =>
    '0b6f2c1e-6a53-4f0e-8f55-${n.toRadixString(16).padLeft(12, '0')}';

SavedArtifact _artifact(int n, String title, {bool own = true}) =>
    SavedArtifact(
      id: _id(n),
      title: title,
      ownerId: own ? 'wren' : 'heron',
      ownerName: own ? 'Wren' : 'Heron',
      updatedAt: DateTime(2026, 12, 20, 12),
    );

typedef _Asked = ({String query, SavedArtifactsShown shown, int page});

class _Server extends ApiService {
  _Server(WorkerManager workers)
    : super(
        serverConfig: const ServerConfig(
          id: 'pier',
          name: 'Pier',
          url: 'https://pier.example',
        ),
        workerManager: workers,
      );

  List<SavedArtifact> all = [];
  int pageSize = 60;
  ArtifactRefusal? refuses;
  ArtifactRefusal? refusesDelete;
  Completer<void>? holds;
  Completer<void>? answers;
  final asked = <_Asked>[];

  @override
  Future<({List<SavedArtifact> items, int total})> searchArtifacts({
    String query = '',
    SavedArtifactsShown shown = SavedArtifactsShown.all,
    int page = 1,
  }) async {
    asked.add((query: query, shown: shown, page: page));
    await answers?.future;
    if (refuses case final reason?) throw ArtifactRefusedException(reason);
    final found = [
      for (final item in all)
        if (item.title.toLowerCase().contains(query.toLowerCase()) &&
            switch (shown) {
              SavedArtifactsShown.all => true,
              SavedArtifactsShown.mine => item.ownerId == 'wren',
              SavedArtifactsShown.shared => item.ownerId != 'wren',
            })
          item,
    ];
    return (
      items: found.skip((page - 1) * pageSize).take(pageSize).toList(),
      total: found.length,
    );
  }

  @override
  Future<void> deleteArtifact(String id) async {
    await holds?.future;
    if (refusesDelete case final reason?) {
      throw ArtifactRefusedException(reason);
    }
    all = [
      for (final item in all)
        if (item.id != id) item,
    ];
  }
}

class _Notes extends NotesList {
  @override
  Future<List<Note>> build() async => const [];
}

/// Its web view is sure to run the scripts that hold a page in.
const _iPhone = TargetPlatformVariant({TargetPlatform.iOS});

void main() {
  late WorkerManager workers;
  late _Server server;
  late ProviderContainer container;
  late TextEditingController search;
  late List<String> opened;
  Completer<void>? opens;

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    workers = WorkerManager(maxConcurrentTasks: 1);
    addTearDown(workers.dispose);
    server = _Server(workers);
    addTearDown(server.dispose);
    search = TextEditingController();
    addTearDown(search.dispose);
    opened = [];
    opens = null;
  });

  Future<AppLocalizations> pump(
    WidgetTester tester, {
    bool notes = true,
    Widget? shows,
  }) async {
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWithValue(server),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        authTokenProvider3.overrideWithValue('token'),
        artifactsAccessProvider.overrideWithValue(true),
        notesFeatureEnabledProvider.overrideWithBuild((_, _) => notes),
        hermesOnlyModeProvider.overrideWithValue(false),
        notesListProvider.overrideWith(_Notes.new),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'wren',
            username: 'wren',
            email: 'wren@pier.example',
            name: 'Wren',
            role: 'user',
          ),
        ),
        openArtifactProvider.overrideWithValue((
          artifact, {
          required dark,
          required language,
          bridge,
        }) async {
          opened.add(artifact.id);
          await opens?.future;
          return ArtifactPage(
            document: '<p>Tides</p>',
            baseUrl: 'https://embed.conduit.local/',
            hosts: const [],
            anySite: true,
            loadsOtherSites: false,
            webAddress: Uri.parse('https://pier.example/artifacts/x'),
            opening: 'now',
            id: artifact.id,
          );
        }),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: shows ?? ArtifactsListTab(searchController: search),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
  }

  List<String> menu(WidgetTester tester, String title) => [
    for (final action
        in tester
            .widget<ConduitContextMenu>(
              find.ancestor(
                of: find.text(title),
                matching: find.byType(ConduitContextMenu),
              ),
            )
            .actions)
      action.label,
  ];

  Future<void> delete(
    WidgetTester tester,
    String title,
    AppLocalizations l10n,
  ) async {
    final actions = tester
        .widget<ConduitContextMenu>(
          find.ancestor(
            of: find.text(title),
            matching: find.byType(ConduitContextMenu),
          ),
        )
        .actions;
    unawaited(actions.singleWhere((a) => a.label == l10n.delete).onSelected());
    await tester.pumpAndSettle();
    check(find.text(l10n.artifactDeleteMessage).evaluate()).length.equals(1);
    await tester.tap(find.text(l10n.delete));
    await tester.pumpAndSettle();
  }

  testWidgets('a row opens the page, and says whose it is when it is '
      "somebody else's, who alone can delete it", (tester) async {
    server.all = [
      _artifact(1, 'Tide table'),
      _artifact(2, 'Ferry times', own: false),
    ];
    final l10n = await pump(tester);
    check(find.text('Dec 20, 2026').evaluate()).length.equals(1);
    check(
      find.text('${l10n.sharedFolderOwner('Heron')} · Dec 20, 2026').evaluate(),
    ).length.equals(1);
    check(menu(tester, 'Tide table'))
        .deepEquals([l10n.artifactOpen, l10n.delete]);
    check(menu(tester, 'Ferry times')).deepEquals([l10n.artifactOpen]);

    await tester.tap(find.text('Ferry times'));
    await tester.pumpAndSettle();
    check(opened).deepEquals([_id(2)]);
    check(find.byType(ArtifactPageView).evaluate()).length.equals(1);
  }, variant: _iPhone);

  testWidgets('a page that comes once another tab is shown does not open', (
    tester,
  ) async {
    server.all = [_artifact(1, 'Tide table')];
    opens = Completer<void>();
    final shown = ValueNotifier(true);
    addTearDown(shown.dispose);
    await pump(
      tester,
      shows: ValueListenableBuilder(
        valueListenable: shown,
        builder: (_, enabled, child) =>
            TickerMode(enabled: enabled, child: child!),
        child: ArtifactsListTab(searchController: search),
      ),
    );
    await tester.tap(find.text('Tide table'));
    await tester.pump();
    check(opened).deepEquals([_id(1)]);
    shown.value = false;
    await tester.pump();
    opens!.complete();
    await tester.pumpAndSettle();
    check(find.byType(ArtifactPageView).evaluate()).isEmpty();
  }, variant: _iPhone);

  testWidgets('shown again, the list is read again, with its rows standing '
      'meanwhile', (tester) async {
    server.all = [_artifact(1, 'Tide table')];
    final shown = ValueNotifier(true);
    addTearDown(shown.dispose);
    await pump(
      tester,
      shows: ValueListenableBuilder(
        valueListenable: shown,
        builder: (_, enabled, child) =>
            TickerMode(enabled: enabled, child: child!),
        child: ArtifactsListTab(searchController: search),
      ),
    );
    check(server.asked).length.equals(1);
    shown.value = false;
    await tester.pumpAndSettle();
    server.all = [_artifact(2, 'Ferry times'), ...server.all];
    check(server.asked).length.equals(1);

    final answers = server.answers = Completer<void>();
    shown.value = true;
    await tester.pump();
    await tester.pump();
    check(server.asked).length.equals(2);
    check(find.text('Tide table').evaluate()).length.equals(1);
    answers.complete();
    await tester.pumpAndSettle();
    check(find.text('Ferry times').evaluate()).length.equals(1);
    check(find.text('Tide table').evaluate()).length.equals(1);
    check(server.asked).length.equals(2);
  });

  testWidgets('a deleted one is gone with the press, and back in its place '
      'when the server refuses', (tester) async {
    server
      ..all = [_artifact(1, 'Tide table'), _artifact(2, 'Packing list')]
      ..holds = Completer<void>();
    final l10n = await pump(tester);
    await delete(tester, 'Tide table', l10n);
    check(find.text('Tide table').evaluate()).isEmpty();
    check(find.text('Packing list').evaluate()).length.equals(1);

    server.refusesDelete = ArtifactRefusal.offline;
    server.holds!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    check(find.text('Tide table').evaluate()).length.equals(1);
    check(tester.getTopLeft(find.text('Tide table')).dy)
        .isLessThan(tester.getTopLeft(find.text('Packing list')).dy);
    check(find.text(l10n.artifactDeleteOffline).evaluate()).length.equals(1);
  });

  testWidgets('the server searches once the typing rests, and among those '
      'chosen', (tester) async {
    server.all = [
      _artifact(1, 'Tide table'),
      _artifact(2, 'Ferry times', own: false),
    ];
    final l10n = await pump(tester);
    server.asked.clear();
    search.text = 'f';
    await tester.pump(const Duration(milliseconds: 100));
    search.text = 'ferry';
    await tester.pump(const Duration(milliseconds: 299));
    check(server.asked).isEmpty();
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpAndSettle();
    check(
      server.asked,
    ).deepEquals([(query: 'ferry', shown: SavedArtifactsShown.all, page: 1)]);
    check(find.text('Tide table').evaluate()).isEmpty();

    await tester.tap(find.text(l10n.artifactsMine));
    await tester.pumpAndSettle();
    check(server.asked.last)
        .equals((query: 'ferry', shown: SavedArtifactsShown.mine, page: 1));
    check(find.text(l10n.artifactsNoMatch).evaluate()).length.equals(1);

    await tester.tap(find.text(l10n.artifactsShowAll));
    await tester.pumpAndSettle();
    check(search.text).isEmpty();
    check(find.text('Tide table').evaluate()).length.equals(1);
    check(find.text('Ferry times').evaluate()).length.equals(1);
  });

  testWidgets('the next page is read as its place comes near, and not before', (
    tester,
  ) async {
    server
      ..pageSize = 30
      ..all = [for (var n = 1; n <= 70; n++) _artifact(n, 'Chart $n')];
    await pump(tester);
    check([for (final asked in server.asked) asked.page]).deepEquals([1]);
    await tester.scrollUntilVisible(
      find.text('Chart 31'),
      400,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    check([for (final asked in server.asked) asked.page].toSet()).contains(2);
    check(find.text('Chart 31').evaluate()).length.equals(1);
  });

  testWidgets('why there is no list is said, with Retry; an empty one says '
      'how one is made', (tester) async {
    server.refuses = ArtifactRefusal.offline;
    final l10n = await pump(tester);
    check(find.text(l10n.artifactsOffline).evaluate()).length.equals(1);

    server.refuses = null;
    await tester.tap(find.text(l10n.retry));
    await tester.pumpAndSettle();
    check(find.text(l10n.artifactsOffline).evaluate()).isEmpty();
    check(find.text(l10n.artifactsEmpty).evaluate()).length.equals(1);
    check(find.text(l10n.artifactsEmptyHint).evaluate()).length.equals(1);
    check(find.text(l10n.artifactsMine).evaluate()).isEmpty();
  });

  testWidgets('the Library shows one side at a time, and the tab goes by it', (
    tester,
  ) async {
    final router = GoRouter(
      routes: [GoRoute(path: '/', builder: (_, _) => const SizedBox())],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    server.all = [_artifact(1, 'Tide table')];
    final l10n = await pump(
      tester,
      shows: LibraryTab(searchController: search),
    );
    SidebarTabDescriptor tab() =>
        shownSidebarTab(container.read, SidebarTabId.notes);
    check(find.byType(NotesListTab).evaluate()).length.equals(1);
    check(tab().label(l10n)).equals(l10n.sidebarLibraryTab);
    check(tab().searchHint(l10n)).equals(l10n.searchNotes);
    check(tab().createAction).isNotNull();

    await tester.tap(find.text(l10n.artifacts));
    await tester.pumpAndSettle();
    check(find.byType(NotesListTab).evaluate()).isEmpty();
    check(find.text('Tide table').evaluate()).length.equals(1);
    check(tab().searchHint(l10n)).equals(l10n.artifactsSearch);
    // Only a model makes one.
    check(tab().createAction).isNull();

    // The side is the one chosen last, also at the next start.
    container.invalidate(libraryChoiceProvider);
    check(container.read(libraryShowsArtifactsProvider)).isTrue();
  });

  testWidgets('at a large text size the switch is a row, in reach while the '
      'side it chose is still loading', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(402, 874);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 3.1;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final router = GoRouter(
      routes: [GoRoute(path: '/', builder: (_, _) => const SizedBox())],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    server.answers = Completer();
    final l10n = await pump(
      tester,
      shows: LibraryTab(searchController: search),
    );
    // The list that loads moves for as long as it does.
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    //PIC library-notes
    final row = tester.getRect(find.text(l10n.sidebarNotesTab));
    await tester.tap(find.text(l10n.sidebarNotesTab));
    await settle();
    //PIC library-menu
    await tester.tap(find.text(l10n.artifacts));
    await settle();
    //PIC library-loading
    check(server.asked).isNotEmpty();
    check(find.byType(ArtifactsListTab).evaluate()).length.equals(1);
    check(tester.getRect(find.text(l10n.artifacts)).top).equals(row.top);
    await tester.tap(find.text(l10n.artifacts));
    await settle();
    await tester.tap(find.text(l10n.sidebarNotesTab));
    await settle();
    check(find.byType(NotesListTab).evaluate()).length.equals(1);
    server.answers!.complete();
    await tester.pumpAndSettle();
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('without notes, the tab is for artifacts alone', (tester) async {
    server.all = [_artifact(1, 'Tide table')];
    final l10n = await pump(
      tester,
      notes: false,
      shows: LibraryTab(searchController: search),
    );
    check(find.text('Tide table').evaluate()).length.equals(1);
    check(find.text(l10n.sidebarNotesTab).evaluate()).isEmpty();
    check(shownSidebarTab(container.read, SidebarTabId.notes).label(l10n))
        .equals(l10n.artifacts);

    const none = SidebarTabAvailability(
      hermesOnly: false,
      hasOpenWebUi: true,
      hermesEnabled: false,
      notesEnabled: false,
      terminalEnabled: false,
      channelsEnabled: false,
    );
    check(visibleSidebarTabIds(none)).deepEquals([SidebarTabId.chats]);
    check(visibleSidebarTabIds(none, artifacts: true))
        .deepEquals([SidebarTabId.chats, SidebarTabId.notes]);
  });
}
