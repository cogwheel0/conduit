import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:checks/checks.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit/core/providers/app_startup_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit/features/channels/widgets/channel_list_tab.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit/features/navigation/widgets/chats_drawer.dart';
import 'package:conduit/features/navigation/widgets/drawer_shell_page.dart';
import 'package:conduit/features/navigation/widgets/responsive_drawer_layout.dart';
import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart';
import 'package:conduit/features/navigation/widgets/sidebar_page.dart';
import 'package:conduit/features/navigation/widgets/sidebar_user_pill.dart';
import 'package:conduit/features/navigation/widgets/sidebar_destination_page.dart';
import 'package:conduit/features/navigation/widgets/sidebar_tab_registry.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit/features/notes/widgets/notes_list_tab.dart';
import 'package:conduit/features/notes/providers/notes_providers.dart';
import 'package:conduit/features/terminal/models/terminal_models.dart';
import 'package:conduit/features/terminal/providers/terminal_providers.dart';
import 'package:conduit/features/terminal/widgets/terminal_tab.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/legacy_design_compatibility.dart';
import 'package:conduit/shared/widgets/sidebar_layout_contract.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';

import 'package:conduit_core/testing.dart';

import '../../../support/attached_router.dart';

/// Label in the sidebar destination list, or a backend's icon-only tab.
Finder sidebarTestDestinationLabel(String label) =>
    label == 'Hermes' || label == 'Open WebUI'
    ? sidebarTestBackendTab(label)
    : find.descendant(
        of: find.byKey(const ValueKey<String>('sidebar-destinations')),
        matching: find.text(label),
      );

/// A backend's icon-only tab in the sliding sidebar's bottom bar.
Finder sidebarTestBackendTab(String label) => find.descendant(
  of: find.byKey(const ValueKey<String>('sidebar-backend-tabs')),
  matching: sidebarTestTooltip(label),
);

/// A Material control's tooltip, which also labels icon-only controls.
Finder sidebarTestTooltip(String message) => find.byWidgetPredicate(
  (widget) => widget is Tooltip && widget.message == message,
);

/// The tabbed layout's destination bar, as opposed to the sliding sidebar's
/// backend tabs.
Finder sidebarTestTabbedNavigationBar() => find.byElementPredicate((element) {
  if (element.widget is! NavigationBar) return false;
  var inBackendTabs = false;
  element.visitAncestorElements((ancestor) {
    inBackendTabs =
        ancestor.widget.key == const ValueKey<String>('sidebar-backend-tabs');
    return !inBackendTabs;
  });
  return !inBackendTabs;
});

enum SidebarTestSidebarTabLayer { chats, terminal, notes, channels }

Finder sidebarTestLayerRootFinder(SidebarTestSidebarTabLayer layer) =>
    switch (layer) {
      SidebarTestSidebarTabLayer.chats => find.byType(ChatsDrawer),
      SidebarTestSidebarTabLayer.notes => find.byType(NotesListTab),
      SidebarTestSidebarTabLayer.channels => find.byType(ChannelListTab),
      SidebarTestSidebarTabLayer.terminal => find.byType(TerminalTab),
    };

Finder sidebarTestCheckEmptyStateRefreshButtonBelow(
  WidgetTester tester, {
  required SidebarTestSidebarTabLayer layer,
  required String message,
  required String refreshLabel,
}) {
  final layerRoot = sidebarTestLayerRootFinder(layer);
  final messageFinder = find.descendant(
    of: layerRoot,
    matching: find.text(message),
  );
  final refreshTextFinder = find.descendant(
    of: layerRoot,
    matching: find.text(refreshLabel),
  );
  final refreshSemanticsFinder = find.descendant(
    of: layerRoot,
    matching: find.bySemanticsLabel(refreshLabel),
  );

  check(messageFinder.evaluate()).length.equals(1);
  check(refreshTextFinder.evaluate()).length.equals(1);
  final refreshSemanticsCount = refreshSemanticsFinder.evaluate().length;
  check(refreshSemanticsCount > 0).isTrue();
  final hasEnabledButtonSemantics =
      Iterable<int>.generate(refreshSemanticsCount).any((index) {
        final semantics = tester
            .getSemantics(refreshSemanticsFinder.at(index))
            .getSemanticsData();
        return semantics.label == refreshLabel &&
            semantics.flagsCollection.isButton &&
            semantics.flagsCollection.isEnabled == Tristate.isTrue;
      });
  check(hasEnabledButtonSemantics).isTrue();

  final messageBottom = tester.getBottomLeft(messageFinder).dy;
  final refreshTop = tester.getTopLeft(refreshTextFinder).dy;
  check(refreshTop > messageBottom).isTrue();

  return refreshTextFinder;
}

Widget sidebarTestBuildHarness({
  required SidebarTestSidebarHarnessControllers controllers,
  User? currentUser,
  List<Conversation> conversations = const [],
  List<Note> notes = const [],
  List<Channel> channels = const [],
  SidebarTestTestConversationPagination? pagination,
  SidebarTestTestArchivedConversationPagination? archivedPagination,
  bool showPinned = true,
  bool showArchived = false,
  List<Folder> folders = const [],
  List<TerminalServerInfo>? terminalServers,
  Future<List<TerminalServerInfo>> Function()? loadTerminalServers,
  Object? terminalServersError,
  AppSettings settings = const AppSettings(),
  List<Model> models = const [],
  Future<List<Model>>? pendingModels,
  Object? modelsError,
  Model? cachedDefaultModel,
  Future<String?> Function()? loadServerDefaultModel,
  ServerConfig? apiServerConfig,
  AppSettingsNotifier? settingsNotifier,
  bool slidingSidebarEnabled = true,
  bool hermesOnly = false,
  bool hermesEnabled = false,
  bool directPreferred = false,
  List<HermesJob> hermesJobs = const [],
  Map<String, Conversation> loadedConversations = const {},
  Map<String, Future<Conversation>> pendingLoadedConversations = const {},
  bool isAuthenticated = true,
  bool hasApiService = true,
  ApiService? apiService,
  String? openWebUiServerId,
  bool openWebUiStorageOpen = true,
  Conversation? activeConversation,
  ThemeData? theme,
  SyncStatus? syncStatus,
  bool persistentTabletSidebar = false,
  double textScale = 1,
  bool disableAnimations = false,
  // Builds the app's shell around [shellChat] instead, with the sidebar as
  // its drawer.
  Widget? shellChat,
  Widget? appearancePage,
  Widget? profilePage,
  SidebarNativeProfilePresenter? profilePresenter,
  // Settings opens as in the app: through the opener its root registers,
  // over the app's navigator.
  bool appSettingsOpener = false,
  Widget? noteEditor,
  String? initialLocation,
  // Applied after the rig's own, for what a test needs beyond them.
  List<Override> extraOverrides = const [],
}) {
  final availableTerminalServers =
      terminalServers ?? sidebarTestDefaultTerminalServers();
  final router = GoRouter(
    navigatorKey: appSettingsOpener ? NavigationService.navigatorKey : null,
    initialLocation:
        initialLocation ??
        sidebarTabDescriptor(controllers.activeTabNotifier.initialValue)
            .location,
    routes: [
      if (profilePage != null)
        GoRoute(
          path: Routes.profile,
          name: RouteNames.profile,
          builder: (_, _) => profilePage,
        ),
      if (appearancePage != null)
        GoRoute(
          path: Routes.appearanceSettings,
          builder: (_, _) => appearancePage,
        ),
      StatefulShellRoute.indexedStack(
        builder: (context, state, navigationShell) {
          final content = SidebarDestinationScope(
            destination: sidebarTabRegistry[navigationShell.currentIndex].id,
            child: navigationShell,
          );
          return shellChat != null || navigationShell.currentIndex != 0
              ? DrawerShellPage(child: content)
              : content;
        },
        branches: [
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/chat',
                name: RouteNames.chat,
                builder: (context, state) =>
                    shellChat ?? const Scaffold(body: SidebarPage()),
              ),
              GoRoute(
                path: Routes.folder,
                name: RouteNames.folder,
                builder: (context, state) =>
                    const Scaffold(body: SidebarPage()),
              ),
              GoRoute(
                path: Routes.noteEditor,
                name: RouteNames.noteEditor,
                builder: (context, state) =>
                    noteEditor ?? const Scaffold(body: SidebarPage()),
              ),
              GoRoute(
                path: Routes.channel,
                name: RouteNames.channel,
                builder: (context, state) =>
                    const Scaffold(body: SidebarPage()),
              ),
            ],
          ),
          for (final tab in sidebarTabRegistry.where(
            (tab) => tab.id != SidebarTabId.chats,
          ))
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: tab.location,
                  name: tab.id == SidebarTabId.hermes
                      ? RouteNames.hermesSessions
                      : tab.id.name,
                  builder: (context, state) =>
                      SidebarDestinationPage(destination: tab.id),
                ),
              ],
            ),
        ],
      ),
    ],
  );
  attachRouterForTest(router);

  return ProviderScope(
    overrides: [
      if (profilePage != null)
        sidebarNativeProfilePresenterProvider.overrideWithValue(
          profilePresenter,
        ),
      ...openWebUiStorageOpenOverrides(open: openWebUiStorageOpen),
      // Every chat's menu asks whether the app is online, which the rig's
      // API cannot answer. A test about being offline overrides
      // isOnlineProvider in [extraOverrides].
      connectivityStatusProvider.overrideWithValue(ConnectivityStatus.online),
      if (syncStatus != null)
        syncEngineProvider.overrideWith(
          () => SidebarTestFixedSyncEngine(syncStatus),
        ),
      // The sidebar harness owns its in-memory OpenWebUI database explicitly;
      // unrelated auth bootstrap must not close that test seam underneath it.
      openWebUiAccountStorageIsolationProvider.overrideWith(
        SidebarTestNoopOpenWebUiAccountStorageIsolation.new,
      ),
      // ignore: scoped_providers_should_specify_dependencies
      if (settingsNotifier != null)
        appSettingsProvider.overrideWith(() => settingsNotifier)
      else
        appSettingsProvider.overrideWithValue(
          settings.copyWith(slidingSidebarEnabled: slidingSidebarEnabled),
        ),
      // ignore: scoped_providers_should_specify_dependencies
      apiServiceProvider.overrideWithValue(
        hasApiService
            ? apiService ??
                  SidebarTestSidebarApiService(
                    loadServerDefaultModel: loadServerDefaultModel,
                    models: () => modelsError == null
                        ? pendingModels ?? Future.value(models)
                        : Future.error(modelsError),
                    serverConfig:
                        apiServerConfig ??
                        ServerConfig(
                          id: openWebUiServerId ?? 'server',
                          name: 'Server',
                          url: 'https://chat.example',
                        ),
                  )
            : null,
      ),
      // The production auth provider is deliberately incomplete in this
      // narrow harness; keep its account-generation boundary deterministic.
      // ignore: scoped_providers_should_specify_dependencies
      openWebUiAuthSessionEpochProvider.overrideWith((ref) => Object()),
      // ignore: scoped_providers_should_specify_dependencies
      isAuthenticatedProvider2.overrideWithValue(isAuthenticated),
      if (isAuthenticated)
        // ignore: scoped_providers_should_specify_dependencies
        authTokenProvider3.overrideWith(
          (ref) => ref.watch(sidebarTestAuthTokenProvider),
        ),
      if (openWebUiServerId != null)
        openWebUiCertifiedDatabaseServerProvider.overrideWith(
          () => SidebarTestSeededCertifiedDatabaseServer(openWebUiServerId),
        ),
      // ignore: scoped_providers_should_specify_dependencies
      currentUserProvider2.overrideWithValue(currentUser),
      // ignore: scoped_providers_should_specify_dependencies
      currentUserProvider.overrideWith((ref) async => currentUser),
      if (activeConversation != null)
        activeConversationProvider.overrideWith(
          () => SidebarTestSeededActiveConversation(activeConversation),
        ),
      // ignore: scoped_providers_should_specify_dependencies
      conversationsProvider.overrideWith(
        () => SidebarTestTestConversations(
          conversations,
          onRefresh: controllers.recordChatRefresh,
          pagination: pagination,
          archivedPagination: archivedPagination,
        ),
      ),
      for (final entry in loadedConversations.entries)
        loadConversationProvider(entry.key)
            .overrideWith((ref) async => entry.value),
      for (final entry in pendingLoadedConversations.entries)
        loadConversationProvider(entry.key).overrideWith((ref) => entry.value),
      // ignore: scoped_providers_should_specify_dependencies
      modelsProvider.overrideWith(
        () => SidebarTestTestModels(models, pendingModels, modelsError),
      ),
      // ignore: scoped_providers_should_specify_dependencies
      foldersProvider.overrideWith(
        () => SidebarTestTestFolders(
          folders,
          savedExpansions: controllers.savedFolderExpansions,
          changeFails: () => controllers.folderChangeFails,
        ),
      ),
      // ignore: scoped_providers_should_specify_dependencies
      notesListProvider.overrideWith(
        () => SidebarTestTestNotesList(
          notes,
          onRefresh: controllers.recordNoteRefresh,
        ),
      ),
      // ignore: scoped_providers_should_specify_dependencies
      channelsListProvider.overrideWith(
        () => SidebarTestTestChannelsList(channels),
      ),
      // ignore: scoped_providers_should_specify_dependencies
      optimizedStorageServiceProvider.overrideWithValue(
        SidebarTestFakeOptimizedStorageService(cachedDefaultModel, models),
      ),
      // ignore: scoped_providers_should_specify_dependencies
      showPinnedProvider.overrideWith(
        () => SidebarTestTestShowPinnedNotifier(showPinned),
      ),
      // ignore: scoped_providers_should_specify_dependencies
      showFoldersProvider.overrideWith(SidebarTestTestShowFoldersNotifier.new),
      showArchivedProvider.overrideWith(
        () => SidebarTestTestShowArchivedNotifier(showArchived),
      ),
      notesShowPinnedProvider.overrideWith(
        SidebarTestTestNotesShowPinnedNotifier.new,
      ),
      notesShowRecentProvider.overrideWith(
        SidebarTestTestNotesShowRecentNotifier.new,
      ),
      // ignore: scoped_providers_should_specify_dependencies
      reviewerModeProvider.overrideWithValue(false),
      hermesOnlyModeProvider.overrideWithValue(hermesOnly),
      if (directPreferred)
        preferredBackendProvider.overrideWith(
          SidebarTestDirectPreferredBackendController.new,
        ),
      hermesEnabledProvider.overrideWithValue(hermesEnabled),
      hermesApiServiceProvider.overrideWithValue(null),
      terminalServiceProvider.overrideWithValue(null),
      hermesJobsProvider.overrideWith(
        () => SidebarTestTestHermesJobsController(hermesJobs),
      ),
      // ignore: scoped_providers_should_specify_dependencies
      notesFeatureEnabledProvider.overrideWith(() => controllers.notesNotifier),
      // ignore: scoped_providers_should_specify_dependencies
      sidebarActiveTabProvider.overrideWith(
        () => controllers.activeTabNotifier,
      ),
      // ignore: scoped_providers_should_specify_dependencies
      terminalAvailableServersProvider.overrideWith((ref) async {
        ref.watch(terminalSessionScopeIdProvider);
        final error = terminalServersError;
        if (error != null) {
          throw error;
        }
        return loadTerminalServers?.call() ?? availableTerminalServers;
      }),
      ...extraOverrides,
    ],
    child: MaterialApp.router(
      theme: theme,
      localizationsDelegates: conduitLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      routerConfig: router,
      builder: (context, child) => LegacyDesignCompatibility(
        child: MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: disableAnimations,
          ),
          child: PersistentTabletSidebarScope(
            active: persistentTabletSidebar,
            child: _SidebarTestAppRoot(
              registersSettingsOpener: appSettingsOpener,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    ),
  );
}

class SidebarTestSidebarApiService extends Mock implements ApiService {
  SidebarTestSidebarApiService({
    this.loadServerDefaultModel,
    this.models,
    ServerConfig? serverConfig,
  }) : serverConfig =
           serverConfig ??
           const ServerConfig(
             id: 'server',
             name: 'Server',
             url: 'https://chat.example',
           );

  final Future<String?> Function()? loadServerDefaultModel;
  final Future<List<Model>> Function()? models;

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async => await models?.call() ?? const [];

  @override
  final ServerConfig serverConfig;

  static final _snapshots = ApiService(
    serverConfig: const ServerConfig(id: 's', name: 'S', url: 'http://s'),
    workerManager: WorkerManager(),
  );

  @override
  ApiAuthSnapshot captureAuthSnapshot() => _snapshots.captureAuthSnapshot();

  @override
  Iterable<String> get sentSecrets => const [];

  @override
  Future<String?> getDefaultModel({List<Model>? listed}) async =>
      loadServerDefaultModel?.call();

  @override
  Future<List<Conversation>> searchChats({
    String? query,
    String? userId,
    String? model,
    String? tag,
    String? folderId,
    DateTime? fromDate,
    DateTime? toDate,
    bool? pinned,
    bool? archived,
    int? limit,
    int? offset,
    String? sortBy,
    String? sortOrder,
  }) async => const <Conversation>[];
}

final class SidebarTestFixedSyncEngine extends SyncEngine {
  SidebarTestFixedSyncEngine(this.initial);

  final SyncStatus initial;

  @override
  SyncStatus build() => initial;
}

final class SidebarTestNoopOpenWebUiAccountStorageIsolation
    extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

final sidebarTestAuthTokenProvider =
    NotifierProvider<SidebarTestSidebarAuthToken, String?>(
      SidebarTestSidebarAuthToken.new,
    );

final class SidebarTestSidebarAuthToken extends Notifier<String?> {
  @override
  String? build() => 'test-token';

  void set(String? token) => state = token;
}

final class SidebarTestSeededCertifiedDatabaseServer
    extends OpenWebUiCertifiedDatabaseServerNotifier {
  SidebarTestSeededCertifiedDatabaseServer(this.serverId);

  final String serverId;

  @override
  String? build() => serverId;
}

final class SidebarTestSeededActiveConversation
    extends ActiveConversationNotifier {
  SidebarTestSeededActiveConversation(this.conversation);

  final Conversation conversation;

  @override
  Conversation? build() => conversation;
}

List<TerminalServerInfo> sidebarTestDefaultTerminalServers() {
  return <TerminalServerInfo>[
    TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: 'test-terminal',
      systemServerId: 'test-terminal',
      baseUrl: Uri.parse('https://example.com/api/v1/terminals/test-terminal'),
      name: 'Test Terminal',
    ),
    TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: 'test-terminal-2',
      systemServerId: 'test-terminal-2',
      baseUrl: Uri.parse(
        'https://example.com/api/v1/terminals/test-terminal-2',
      ),
      name: 'Test Terminal 2',
    ),
  ];
}

final class SidebarTestDirectPreferredBackendController
    extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.direct;
}

class SidebarTestTestHermesJobsController extends HermesJobsController {
  SidebarTestTestHermesJobsController(this.jobs);

  final List<HermesJob> jobs;

  @override
  Future<List<HermesJob>> build() async => jobs;
}

class SidebarTestSidebarHarnessControllers {
  SidebarTestSidebarHarnessControllers({
    bool notesEnabled = true,
    SidebarTabId initialTab = SidebarTabId.chats,
    int? legacyIndex,
  }) : notesNotifier = SidebarTestTestNotesFeatureEnabledNotifier(notesEnabled),
       activeTabNotifier = SidebarTestTestSidebarActiveTab(
         initialTab,
         legacyIndex: legacyIndex,
       );

  final SidebarTestTestNotesFeatureEnabledNotifier notesNotifier;
  final SidebarTestTestSidebarActiveTab activeTabNotifier;
  int chatRefreshCalls = 0;
  int noteRefreshCalls = 0;

  /// Folders the user opened or closed, with the choice, in the order the
  /// sidebar asked for them to be kept on the server.
  final savedFolderExpansions = <(String, bool)>[];

  /// What a change of a folder fails with, when it does.
  Object? folderChangeFails;
  Completer<void>? _pendingChatRefresh;
  Completer<void>? _pendingNoteRefresh;

  Completer<void> keepChatRefreshPending() {
    return _pendingChatRefresh = Completer<void>();
  }

  Completer<void> keepNoteRefreshPending() {
    return _pendingNoteRefresh = Completer<void>();
  }

  Future<void> recordChatRefresh() {
    chatRefreshCalls++;
    return _pendingChatRefresh?.future ?? Future<void>.value();
  }

  Future<void> recordNoteRefresh() {
    noteRefreshCalls++;
    return _pendingNoteRefresh?.future ?? Future<void>.value();
  }
}

class SidebarTestTestNotesFeatureEnabledNotifier
    extends NotesFeatureEnabledNotifier {
  SidebarTestTestNotesFeatureEnabledNotifier(this.initialValue);

  final bool initialValue;

  @override
  bool build() => initialValue;

  @override
  void setEnabled(bool enabled) {
    state = enabled;
  }
}

class SidebarTestTestSidebarActiveTab extends SidebarActiveTab {
  SidebarTestTestSidebarActiveTab(this.initialValue, {int? legacyIndex})
    : _legacyIndex = legacyIndex;

  final SidebarTabId initialValue;
  int? _legacyIndex;

  @override
  SidebarTabId build() => initialValue;

  @override
  int? pendingLegacyIndex() => _legacyIndex;

  @override
  void set(SidebarTabId tab) {
    _legacyIndex = null;
    state = tab;
  }

  // ignore: avoid_public_notifier_properties
  SidebarTabId get currentValue => state;
}

/// Dependency bumped by gated pagination, mirroring the production notifier's
/// private page tick: bumping it re-runs [SidebarTestTestConversations.build], which
/// Riverpod reports as a loading-with-previous-value reload until it resolves.
final sidebarTestConversationReloadTickProvider =
    NotifierProvider<SidebarTestTestConversationReloadTick, int>(
      SidebarTestTestConversationReloadTick.new,
    );

class SidebarTestTestConversationReloadTick extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

class SidebarTestTestConversations extends Conversations {
  SidebarTestTestConversations(
    this.conversations, {
    this.onRefresh,
    this.pagination,
    this.archivedPagination,
  });

  final List<Conversation> conversations;
  final Future<void> Function()? onRefresh;
  final SidebarTestTestConversationPagination? pagination;
  final SidebarTestTestArchivedConversationPagination? archivedPagination;
  final List<Conversation> _gateLoadedPages = <Conversation>[];

  @override
  Future<List<Conversation>> build() async {
    final reloadGate = pagination?.reloadGate;
    if (reloadGate != null) {
      final tick = ref.watch(sidebarTestConversationReloadTickProvider);
      if (tick > 0) {
        await reloadGate.future;
        final nextConversation = pagination!.takeNextConversation();
        if (nextConversation != null) {
          _gateLoadedPages.add(nextConversation);
        }
      }
      return [...conversations, ..._gateLoadedPages];
    }
    return conversations;
  }

  @override
  Future<PullResult?> refresh({
    bool includeFolders = false,
    bool forceFresh = false,
  }) async {
    await onRefresh?.call();
    return null;
  }

  @override
  bool hasMoreRegularChats() {
    return pagination?.hasMore ?? super.hasMoreRegularChats();
  }

  @override
  bool isLoadingMoreRegularChats() => false;

  @override
  Future<void> loadMore() async {
    final pagination = this.pagination;
    if (pagination == null) {
      return super.loadMore();
    }
    pagination.loadMoreCalls++;
    if (pagination.reloadGate != null) {
      // Mirror the production notifier: pagination bumps a tick dependency,
      // which re-runs build and reports a loading-with-previous-value reload
      // until the widened window emits after the gate completes.
      ref.read(sidebarTestConversationReloadTickProvider.notifier).bump();
      await Future<void>.delayed(Duration.zero);
      return;
    }
    final nextConversation = pagination.takeNextConversation();
    if (nextConversation == null) return;
    state = AsyncData<List<Conversation>>([
      ...state.value ?? conversations,
      nextConversation,
    ]);
  }

  @override
  int archivedChatCount() {
    return archivedPagination?.totalCount ?? super.archivedChatCount();
  }

  @override
  bool archivedChatsVisible() {
    return archivedPagination?.visible ?? super.archivedChatsVisible();
  }

  @override
  bool hasMoreArchivedChats() {
    final pagination = archivedPagination;
    return pagination == null
        ? super.hasMoreArchivedChats()
        : pagination.loadedCount < pagination.totalCount;
  }

  @override
  bool isLoadingMoreArchivedChats() => false;

  @override
  Future<void> setArchivedChatsVisible(bool visible) async {
    final pagination = archivedPagination;
    if (pagination == null) {
      return super.setArchivedChatsVisible(visible);
    }
    pagination.setVisible(visible);
    _publishArchivedPage(pagination);
  }

  @override
  Future<void> loadMoreArchived() async {
    final pagination = archivedPagination;
    if (pagination == null) {
      return super.loadMoreArchived();
    }
    pagination.loadMore();
    _publishArchivedPage(pagination);
  }

  void _publishArchivedPage(
    SidebarTestTestArchivedConversationPagination pagination,
  ) {
    final active = (state.asData?.value ?? conversations)
        .where((conversation) => !conversation.archived)
        .toList(growable: false);
    state = AsyncData<List<Conversation>>([
      ...active,
      ...pagination.loadedConversations,
    ]);
  }
}

class SidebarTestTestConversationPagination {
  SidebarTestTestConversationPagination({
    required this.remainingPages,
    this.reloadGate,
  });

  int remainingPages;
  int loadMoreCalls = 0;
  int pagesConsumed = 0;

  /// When set, `loadMore` first publishes a reload (loading-with-previous)
  /// state and holds it until the gate completes, exposing the intermediate
  /// provider state the production tick-based pagination goes through.
  final Completer<void>? reloadGate;

  bool get hasMore => remainingPages > 0;

  Conversation? takeNextConversation() {
    if (!hasMore) return null;
    remainingPages--;
    pagesConsumed++;
    final timestamp = DateTime(
      2026,
      1,
      1,
    ).add(Duration(minutes: pagesConsumed));
    return Conversation(
      id: 'paged-$pagesConsumed',
      title: 'Paged $pagesConsumed',
      createdAt: timestamp,
      updatedAt: timestamp,
    );
  }
}

class SidebarTestTestArchivedConversationPagination {
  SidebarTestTestArchivedConversationPagination({
    required this.totalCount,
    required this.pageSize,
  });

  final int totalCount;
  final int pageSize;
  bool visible = false;
  int loadedCount = 0;
  int loadMoreCalls = 0;

  void setVisible(bool value) {
    visible = value;
    loadedCount = value ? pageSize.clamp(0, totalCount).toInt() : 0;
  }

  void loadMore() {
    if (!visible || loadedCount >= totalCount) return;
    loadMoreCalls++;
    loadedCount = (loadedCount + pageSize).clamp(0, totalCount).toInt();
  }

  List<Conversation> get loadedConversations {
    final timestamp = DateTime(2026, 1, 1);
    return List<Conversation>.generate(
      loadedCount,
      (index) => Conversation(
        id: 'archived-page-$index',
        title: 'Archived page $index',
        createdAt: timestamp,
        updatedAt: timestamp.add(Duration(minutes: index)),
        archived: true,
      ),
    );
  }
}

class SidebarTestTestModels extends Models {
  SidebarTestTestModels([this.models = const [], this.pending, this.error]);

  final List<Model> models;
  final Future<List<Model>>? pending;

  /// Fails the load with this error.
  final Object? error;

  @override
  Future<List<Model>> build() =>
      error == null ? pending ?? Future.value(models) : Future.error(error!);
}

class SidebarTestTestFolders extends Folders {
  SidebarTestTestFolders(
    this.folders, {
    required this.savedExpansions,
    this.changeFails,
  });

  final List<Folder> folders;
  final List<(String, bool)> savedExpansions;

  final Object? Function()? changeFails;

  Future<T> _change<T>(Future<T> Function() change) async {
    if (changeFails?.call() case final error?) throw error;
    return change();
  }

  @override
  Future<List<Folder>> build() async => folders;

  @override
  Future<bool> renameFolder(String id, String name) =>
      _change(() => super.renameFolder(id, name));

  @override
  Future<bool> moveFolder(String id, String? parentId) =>
      _change(() => super.moveFolder(id, parentId));

  @override
  Future<void> deleteFolder(String id) =>
      _change(() => super.deleteFolder(id));

  @override
  Future<void> saveFolderExpanded(String folderId, bool isExpanded) async {
    savedExpansions.add((folderId, isExpanded));
  }
}

class SidebarTestTestNotesList extends NotesList {
  SidebarTestTestNotesList(this.notes, {this.onRefresh});

  final List<Note> notes;
  final Future<void> Function()? onRefresh;

  @override
  Future<List<Note>> build() async => notes;

  @override
  Future<void> refresh() async {
    await onRefresh?.call();
  }
}

class SidebarTestTestChannelsList extends ChannelsList {
  SidebarTestTestChannelsList(this.channels);

  final List<Channel> channels;

  @override
  Future<List<Channel>> build() async => channels;
}

class SidebarTestFakeOptimizedStorageService extends Fake
    implements OptimizedStorageService {
  SidebarTestFakeOptimizedStorageService([
    this.defaultModel,
    this.models = const [],
  ]);

  final Model? defaultModel;
  final List<Model> models;

  @override
  Future<List<Model>> getLocalModels() async => models;

  @override
  Future<Model?> getLocalDefaultModel() async => defaultModel;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}

  // The native Settings root names the app's language in its App Language
  // row: none saved follows the system.
  @override
  String? getLocaleCode() => null;
}

class SidebarTestTestShowPinnedNotifier extends ShowPinnedNotifier {
  SidebarTestTestShowPinnedNotifier(this.initialValue);

  final bool initialValue;

  @override
  bool build() => initialValue;
}

class SidebarTestTestShowFoldersNotifier extends ShowFoldersNotifier {
  @override
  bool build() => true;
}

class SidebarTestTestNotesShowPinnedNotifier extends NotesShowPinnedNotifier {
  @override
  bool build() => true;
}

class SidebarTestTestNotesShowRecentNotifier extends NotesShowRecentNotifier {
  @override
  bool build() => true;
}

class SidebarTestTestShowArchivedNotifier extends ShowArchivedNotifier {
  SidebarTestTestShowArchivedNotifier(this.initialValue);

  final bool initialValue;

  @override
  bool build() => initialValue;
}

Future<void> sidebarTestSelectDestination(
  WidgetTester tester,
  String label,
) async {
  if (label == 'Hermes' || label == 'Open WebUI') {
    await tester.tap(sidebarTestBackendTab(label));
    await tester.pumpAndSettle();
    return;
  }
  if (sidebarTestDestinationLabel(label).hitTestable().evaluate().isEmpty) {
    await sidebarTestOpenSidebar(tester);
  }
  await tester.ensureVisible(sidebarTestDestinationLabel(label));
  await tester.tap(sidebarTestDestinationLabel(label));
  await tester.pumpAndSettle();
}

/// Opens the sidebar the way an edge swipe does. Pages the sliding sidebar
/// opens lead with back instead of a menu button. A harness without the
/// drawer shows the sidebar throughout.
Future<void> sidebarTestOpenSidebar(WidgetTester tester) async {
  final layout = find.byType(ResponsiveDrawerLayout);
  if (layout.evaluate().isEmpty) return;
  final drawer = tester.state<ResponsiveDrawerLayoutState>(layout);
  if (drawer.isOpen) return;
  drawer.open();
  await tester.pumpAndSettle();
}

/// Taps the back button of a page the sliding sidebar opened.
Future<void> sidebarTestGoBack(WidgetTester tester) async {
  await tester.tap(
    find.byKey(const ValueKey<String>('sidebar-page-back-button')).hitTestable(),
  );
  await tester.pumpAndSettle();
}

/// The app's root, which registers how Settings opens when
/// [registersSettingsOpener].
class _SidebarTestAppRoot extends ConsumerStatefulWidget {
  const _SidebarTestAppRoot({
    required this.registersSettingsOpener,
    required this.child,
  });

  final bool registersSettingsOpener;
  final Widget child;

  @override
  ConsumerState<_SidebarTestAppRoot> createState() =>
      _SidebarTestAppRootState();
}

class _SidebarTestAppRootState extends ConsumerState<_SidebarTestAppRoot> {
  VoidCallback? _unregister;

  @override
  void initState() {
    super.initState();
    if (widget.registersSettingsOpener) {
      _unregister = registerAppSettingsOpener(ref);
    }
  }

  @override
  void dispose() {
    _unregister?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
