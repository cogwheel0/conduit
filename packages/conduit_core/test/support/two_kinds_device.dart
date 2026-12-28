/// One device with an Open WebUI account and a LibreChat account, for
/// switches between the two: the core's own sign-in, storage, databases,
/// sync and routing rule, an Open WebUI on the loopback address and the fake
/// LibreChat. Its stores outlive a process.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/navigation/providers/sidebar_availability_provider.dart';
import 'package:conduit_core/features/notifications/services/active_view_tracker.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/route_redirect.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/persistence_providers.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show QueryExecutor, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'openwebui_session_tokens.dart';

const libreChatServer = LibreChatServer(baseUrl: 'https://chat.example.com');

/// The file of Open WebUI account [accountId]'s database, as
/// [DatabaseManager] names it.
String openWebUiDatabaseFileName(String accountId) =>
    'server_${base64Url.encode(utf8.encode(accountId)).replaceAll('=', '')}';

/// Someone signed in to the Open WebUI account, by a token still good, one
/// run out, or none left beside a saved password.
enum OpenWebUiSession { valid, expired, passwordOnly }

/// What a device's stores held at one moment.
typedef StoredState = ({
  Map<String, Object?> prefs,
  Map<String, String> secure,
});

final class TwoKindsDevice {
  TwoKindsDevice._(this._dir, this._boxes, this._openWebUi);

  final Directory _dir;
  final HiveBoxes _boxes;
  final HttpServer _openWebUi;
  late _Preferences _prefs = _Preferences(this);
  late _Secure _secure = _Secure(this);

  /// Called before each write to the stores, with the key written. Throwing
  /// fails the write.
  void Function(String key)? beforeWrite;
  final libreChat = FakeLibreChatServer()
    ..addUser()
    ..on(
      'GET',
      '/api/endpoints',
      (_, _) => FakeLibreChatResponse.json(<String, Object?>{}),
    )
    ..on(
      'GET',
      '/api/models',
      (_, _) => FakeLibreChatResponse.json(<String, Object?>{}),
    );

  /// What happened, in order: every request that reached Open WebUI, every
  /// opening of a database file, every change of who is in charge.
  final events = <String>[];
  final _processes = <ProviderContainer>[];
  Completer<void>? _eventAdded;

  /// While set, [activeServerProvider] waits for it before it reads the
  /// active account again.
  Completer<void>? serverReadHeld;

  /// While set, Open WebUI takes a request and answers once it completes.
  Completer<void>? openWebUiHeld;

  static Future<TwoKindsDevice> open() async {
    final dir = await Directory.systemTemp.createTemp('two-kinds-test');
    Hive.init(dir.path);
    Future<Box<dynamic>> box(String name) =>
        Hive.openBox<dynamic>(name, bytes: Uint8List(0));
    final boxes = HiveBoxes(
      preferences: await box(HiveBoxNames.preferences),
      caches: await box(HiveBoxNames.caches),
      attachmentQueue: await box(HiveBoxNames.attachmentQueue),
      metadata: await box(HiveBoxNames.metadata),
    );
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final device = TwoKindsDevice._(dir, boxes, http);
    PreferencesStore.debugOverride(device._prefs);
    http.listen(device._answer);
    return device;
  }

  Future<void> _answer(HttpRequest request) async {
    event('request ${request.method} ${request.uri.path}');
    await openWebUiHeld?.future;
    final path = request.uri.path;
    final body = switch (path) {
      '/api/v1/auths/' || '/api/v1/auths/signin' => {
        'token': legacyToken(user: 'ada'),
        'id': 'ada',
        'name': 'Ada',
        'email': 'ada@example.com',
        'role': 'user',
        'profile_image_url': '',
      },
      '/api/config' => {'status': true, 'version': '0.14.2', 'features': {}},
      '/api/models' => {'data': <Object>[]},
      _ when request.method == 'DELETE' => true,
      _ when path.contains('settings') => <String, Object?>{},
      _ => <Object>[],
    };
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    try {
      await request.response.close();
    } catch (_) {
      // The client left.
    }
  }

  /// The stores as they are now: what a crash at this moment leaves.
  StoredState get stored => (
    prefs: {for (final key in _prefs.keys) key: _prefs.get(key)},
    secure: Map.of(_secure.values),
  );

  /// Ends every process and puts the stores back to [state], for the next
  /// [start] to find.
  void crashedAt(StoredState state) {
    _end();
    PreferencesStore.debugReset();
    _prefs = _Preferences(this, state.prefs);
    _secure = _Secure(this, state.secure);
    PreferencesStore.debugOverride(_prefs);
  }

  void _end() {
    for (final container in _processes) {
      container.dispose();
    }
    _processes.clear();
  }

  /// Puts a deletion of chat [id] in the outbox of account [accountId], to
  /// be sent once the account is in use.
  Future<void> holdDeletion(String accountId, String id) async {
    final database = AppDatabase(
      NativeDatabase(_file(openWebUiDatabaseFileName(accountId))),
    );
    await database.customStatement(
      "INSERT INTO outbox_ops(kind, chat_id) VALUES('deleteChat', ?)",
      [id],
    );
    await database.close();
  }

  /// Stores chat [id] in database file [file], as an earlier sync did.
  Future<void> storeChat(String file, String id) async {
    final database = AppDatabase(NativeDatabase(_file(file)));
    await database.customStatement(
      'INSERT INTO chats(id, title, created_at, updated_at) VALUES(?, ?, 1, 1)',
      [id, id],
    );
    await database.close();
  }

  File _file(String name) => File('${_dir.path}/$name.sqlite');

  void event(String event) {
    events.add(event);
    _eventAdded?.complete();
    _eventAdded = null;
  }

  /// Completes once [events], from [from] on, hold one starting [prefix].
  Future<void> happened(String prefix, {int from = 0}) async {
    while (!events.skip(from).any((event) => event.startsWith(prefix))) {
      await (_eventAdded ??= Completer<void>()).future;
    }
  }

  ServerConfig account(String id) => ServerConfig(
    id: id,
    name: id,
    url: 'http://127.0.0.1:${_openWebUi.port}',
  );

  /// A process of the app over this device's stores.
  /// [hermes] sets up a usable Hermes agent beside the accounts.
  Future<TwoKindsProcess> start({
    List<String> save = const [],
    bool route = true,
    bool hermes = false,
  }) async {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(_secure),
        hiveBoxesProvider.overrideWithValue(_boxes),
        serverConfigsProvider.overrideWith((ref) async {
          final storage = ref.watch(optimizedStorageServiceProvider);
          await serverReadHeld?.future;
          return storage.getServerConfigsStrict();
        }),
        databaseOpenerProvider.overrideWithValue(_Opener(this)),
        libreChatHttpAdapterProvider.overrideWithValue(libreChat),
        hermesConfigProvider.overrideWith(() => _Hermes(hermes)),
        accountChangeReplyGuardProvider.overrideWithValue(() => false),
        accountChangeStopRepliesProvider.overrideWithValue(() {}),
      ],
    );
    _processes.add(container);
    final process = TwoKindsProcess._(this, container);
    if (save.isNotEmpty) {
      await process.storage.saveServerConfigs([
        for (final id in save) account(id),
      ]);
      await process.storage.setActiveServerId(save.first);
      await process.storage.saveAuthToken(legacyToken(user: 'ada'));
      await PreferencesStore.put(
        PreferenceKeys.preferredBackend,
        PreferredBackend.owui.name,
      );
    }
    process._mount(route: route);
    await container.read(authStateManagerProvider.future);
    return process;
  }

  /// Signs in to LibreChat and saves the account, without using it.
  Future<LibreChatAccount> addLibreChat(TwoKindsProcess process) async {
    final auth = LibreChatAuthService(libreChatServer, adapter: libreChat);
    try {
      final signedIn = await auth.signIn(
        email: 'dev@example.com',
        password: 'devpassword',
      );
      return await process.container
          .read(libreChatAccountsProvider)
          .saveSignedIn(
            server: libreChatServer,
            session: (signedIn as LibreChatSignedIn).session,
            activate: false,
          );
    } finally {
      auth.close();
    }
  }

  Future<void> close() async {
    _end();
    await _openWebUi.close(force: true);
    PreferencesStore.debugReset();
    await Hive.close();
    if (_dir.existsSync()) _dir.deleteSync(recursive: true);
  }
}

final class TwoKindsProcess {
  TwoKindsProcess._(this.device, this.container);

  final TwoKindsDevice device;
  final ProviderContainer container;

  /// Every page the routing rule sent the app to.
  final visited = <String>[];

  /// Every account that was in charge, in order.
  final inCharge = <PrimaryAccountRef>[];

  /// Moments with nobody in charge, or somebody the app takes for signed out
  /// or still loading: what the Mac's window and the account list show.
  final gaps = <String>[];

  /// What the sidebar drew at each change of the chat list: its chats, or
  /// null for its loading state.
  final chatLists = <List<String>?>[];

  List<String>? get drawnChats => container
      .read(conversationsProvider)
      .when(
        skipLoadingOnReload: true,
        data: (chats) => [for (final chat in chats) chat.id],
        loading: () => null,
        error: (error, stackTrace) =>
            Error.throwWithStackTrace(error, stackTrace),
      );
  String location = Routes.chat;

  OptimizedStorageService get storage =>
      container.read(optimizedStorageServiceProvider);
  PrimaryAccountSwitcher get switcher =>
      container.read(primaryAccountSwitcherProvider);
  AuthState? get auth => container.read(authStateManagerProvider).asData?.value;
  PrimaryAccountRef get primary => container.read(primaryAccountProvider);
  AppDatabase? get openWebUiDatabase => container.read(appDatabaseProvider);

  /// The router: asked again at each change of what its rule reads, with no
  /// delay, so a page that is right for a moment only is seen too.
  void _follow() {
    final owner = primary;
    final signedIn = container.read(primaryAuthNavigationStateProvider);
    if (owner.id == null || signedIn != AuthNavigationState.authenticated) {
      gaps.add('$owner ${signedIn.name}');
    }
    for (var step = 0; step < 5; step++) {
      final next = resolveRouteRedirect(location, container.read);
      if (next == null) return;
      location = next;
      visited.add(next);
    }
  }

  void _lookAtTabs() {
    if (!isSidebarTabVisible(
      SidebarTabId.chats,
      container.read(sidebarTabAvailabilityProvider),
    )) {
      gaps.add('no Chats tab');
    }
  }

  /// What the app keeps alive over a switch.
  void _mount({required bool route}) {
    container.read(openWebUiAccountStorageIsolationProvider);
    container.listen(
      preferredBackendProvider,
      (_, next) => device.event('in charge ${next.name}'),
    );
    container.listen(primaryAccountProvider, (_, next) => inCharge.add(next));
    container.listen(syncTriggersProvider, (_, _) {});
    if (route) {
      for (final dependency in routeRedirectDependencies) {
        container.listen<Object?>(dependency, (_, _) {
          _follow();
          // What is derived from it has followed by then, as in a frame.
          scheduleMicrotask(_lookAtTabs);
        });
      }
    }
    container.listen(
      conversationsProvider,
      (_, _) => chatLists.add(drawnChats),
    );
    void watch<T>(String name, ProviderListenable<T> provider) =>
        container.listen<T>(provider, (_, _) => device.event('changed $name'));
    watch('api client', apiServiceProvider);
    watch('chat database', appDatabaseProvider);
    watch('socket', socketServiceProvider);
    watch('signed-in user', currentUserProvider2);
    watch('chats', conversationsProvider);
    watch('folders', foldersProvider);
    watch('running chats', activeChatIdsProvider);
    watch('open chat', activeConversationProvider);
    watch('messages', chatMessagesProvider);
    watch('notification scope', activeViewProvider);
    watch('model', selectedModelProvider);
  }

  /// Waits until Open WebUI's chats are open and its first sync has run dry.
  Future<void> settled() async {
    while (container.read(openWebUiDatabaseAccessProvider) !=
        OpenWebUiDatabaseAccessPhase.open) {
      await Future<void>.delayed(Duration.zero);
    }
    await quiet();
  }

  /// Waits until nothing has happened for a while of event turns.
  Future<void> quiet() async {
    var seen = -1;
    while (seen != device.events.length) {
      seen = device.events.length;
      await pumpTurns();
    }
  }

  /// Leaves the Open WebUI account parked with [session].
  Future<void> parkWith(OpenWebUiSession session) async {
    final auth = container.read(authStateManagerProvider.notifier);
    if (session != OpenWebUiSession.valid) {
      await storage.saveAuthToken(legacyToken(user: 'ada', exp: 1600000000));
    }
    if (session == OpenWebUiSession.passwordOnly) {
      await storage.saveCredentials(
        serverId: 'owui',
        username: 'ada@example.com',
        password: 'pw',
      );
      await storage.deleteAuthToken();
    }
    await auth.parkActiveAccount();
  }

  void forget() {
    visited.clear();
    inCharge.clear();
    gaps.clear();
    chatLists.clear();
    device.events.clear();
  }
}

Future<void> pumpTurns([int turns = 200]) async {
  for (var turn = 0; turn < turns; turn++) {
    await Future<void>.delayed(Duration.zero);
  }
}

final class _Opener implements DatabaseOpenerPort {
  _Opener(this.device);

  final TwoKindsDevice device;

  @override
  QueryExecutor open(String name) {
    device.event('open $name');
    return NativeDatabase(device._file(name));
  }

  @override
  Future<Directory> databaseDirectory() async => device._dir;
}

final class _Hermes extends HermesConfigController {
  _Hermes(this.usable);

  final bool usable;

  @override
  HermesConfig build() => usable
      ? const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example.com/v1',
          apiKey: 'test-key',
        )
      : const HermesConfig();
}

final class _Preferences extends InMemoryKeyValueStore {
  _Preferences(this._device, [super.seed]);

  final TwoKindsDevice _device;

  @override
  Future<bool> setBool(String key, bool value) {
    _device.beforeWrite?.call(key);
    return super.setBool(key, value);
  }

  @override
  Future<bool> setString(String key, String value) {
    _device.beforeWrite?.call(key);
    return super.setString(key, value);
  }

  @override
  Future<bool> remove(String key) {
    _device.beforeWrite?.call(key);
    return super.remove(key);
  }
}

final class _Secure extends InMemorySecureKeyValueStore {
  _Secure(this._device, [Map<String, String>? seed])
    : values = {...?seed},
      super(seed);

  final TwoKindsDevice _device;

  /// What the store holds, to be read in one go.
  final Map<String, String> values;

  @override
  Future<void> write({required String key, required String? value}) {
    _device.beforeWrite?.call(key);
    value == null ? values.remove(key) : values[key] = value;
    return super.write(key: key, value: value);
  }

  @override
  Future<void> delete({required String key}) {
    _device.beforeWrite?.call(key);
    values.remove(key);
    return super.delete(key: key);
  }
}
