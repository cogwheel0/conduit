/// One device with an Open WebUI account and a LibreChat account, for
/// switches between the two: the core's own sign-in, storage, databases,
/// sync and routing rule, an Open WebUI on the loopback address and the fake
/// LibreChat.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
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
import 'package:conduit_core/providers/kept_only_here.dart'
    show keptOnlyHereLimitProvider;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show QueryExecutor, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

import 'openwebui_session_tokens.dart';

const libreChatServer = LibreChatServer(baseUrl: 'https://chat.example.com');

final class TwoKindsDevice {
  TwoKindsDevice._(this._dir, this._boxes, this._openWebUi, this._warned);

  final Directory _dir;
  final HiveBoxes _boxes;
  final HttpServer _openWebUi;

  /// Drift's setting before the device was opened.
  final bool _warned;
  final _secure = _Secrets();

  /// Has the next clear of the device stop half-way for good, as when the app
  /// ends there. Completes once it does.
  Future<void> clearStops() => (_secure.stopped = Completer<void>()).future;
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

  final _processes = <ProviderContainer>[];
  var _signIns = 0;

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
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final device = TwoKindsDevice._(dir, boxes, http, warned);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    http.listen(device._answer);
    return device;
  }

  Future<void> _answer(HttpRequest request) async {
    await openWebUiHeld?.future;
    final path = request.uri.path;
    // Each sign-in has a session of its own.
    if (path == '/api/v1/auths/signin') _signIns++;
    final body = switch (path) {
      '/api/v1/auths/' || '/api/v1/auths/signin' => {
        'token': legacyToken(user: 'ada', exp: 4102444800 + _signIns),
        'id': 'ada',
        'name': 'Ada',
        'email': 'ada@example.com',
        'role': 'user',
        'profile_image_url': '',
      },
      '/api/config' => {'status': true, 'version': '0.14.2', 'features': {}},
      '/api/models' => {'data': <Object>[]},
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

  ServerConfig account(String id) => ServerConfig(
    id: id,
    name: id,
    url: 'http://127.0.0.1:${_openWebUi.port}',
  );

  /// A process of the app over this device's stores.
  /// [hermes] sets up a usable Hermes agent beside the accounts.
  Future<TwoKindsProcess> start({
    List<String> save = const [],
    bool hermes = false,
    List<Override> overrides = const [],
  }) async {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(_secure),
        hiveBoxesProvider.overrideWithValue(_boxes),
        serverConfigsProvider.overrideWith((ref) async {
          final storage = ref.watch(optimizedStorageServiceProvider);
          return storage.getServerConfigsStrict();
        }),
        databaseOpenerProvider.overrideWithValue(_Opener(this)),
        libreChatHttpAdapterProvider.overrideWithValue(libreChat),
        hermesConfigProvider.overrideWith(() => _Hermes(hermes)),
        accountChangeReplyGuardProvider.overrideWithValue(() => false),
        accountChangeStopRepliesProvider.overrideWithValue(() {}),
        // The databases are real, and a busy machine may take its time.
        keptOnlyHereLimitProvider.overrideWithValue(const Duration(days: 1)),
        ...overrides,
      ],
    );
    _processes.add(container);
    final process = TwoKindsProcess._(container);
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
    process._mount();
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
    for (final container in _processes) {
      container.dispose();
    }
    await _openWebUi.close(force: true);
    PreferencesStore.debugReset();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = _warned;
    await Hive.close();
    if (_dir.existsSync()) _dir.deleteSync(recursive: true);
  }
}

final class TwoKindsProcess {
  TwoKindsProcess._(this.container);

  final ProviderContainer container;

  /// Every page the routing rule sent the app to.
  final visited = <String>[];

  String location = Routes.chat;

  OptimizedStorageService get storage =>
      container.read(optimizedStorageServiceProvider);
  PrimaryAccountSwitcher get switcher =>
      container.read(primaryAccountSwitcherProvider);
  PrimaryAccountRef get primary => container.read(primaryAccountProvider);

  /// The router: asked again at each change of what its rule reads, with no
  /// delay, so a page that is right for a moment only is seen too.
  void _follow() {
    for (var step = 0; step < 5; step++) {
      final next = resolveRouteRedirect(location, container.read);
      if (next == null) return;
      location = next;
      visited.add(next);
    }
  }

  /// What the app keeps alive over a switch.
  void _mount() {
    container.read(openWebUiAccountStorageIsolationProvider);
    container.listen(syncTriggersProvider, (_, _) {});
    for (final dependency in routeRedirectDependencies) {
      container.listen<Object?>(dependency, (_, _) => _follow());
    }
  }

  /// Completes once Open WebUI's chats are open: its user is known by then,
  /// and a later switch to it needs no server.
  Future<void> opened() async {
    final open = Completer<void>();
    final following = container.listen(openWebUiDatabaseAccessProvider, (
      _,
      phase,
    ) {
      if (phase == OpenWebUiDatabaseAccessPhase.open && !open.isCompleted) {
        open.complete();
      }
    }, fireImmediately: true);
    await open.future;
    following.close();
  }

  /// Completes once no account change is under way and the router leaves the
  /// app on [page].
  Future<void> arrived([String page = Routes.chat]) async {
    final reached = Completer<void>();
    void look() {
      if (reached.isCompleted ||
          container.read(accountChangeUnderWayProvider)) {
        return;
      }
      _follow();
      if (location == page) reached.complete();
    }

    final following = [
      for (final dependency in routeRedirectDependencies)
        container.listen<Object?>(dependency, (_, _) => look()),
    ];
    look();
    await reached.future;
    for (final dependency in following) {
      dependency.close();
    }
  }

  /// Leaves the Open WebUI account parked with a session that has run out.
  Future<void> parkExpired() async {
    await storage.saveAuthToken(legacyToken(user: 'ada', exp: 1600000000));
    await container.read(authStateManagerProvider.notifier).parkActiveAccount();
    await container.read(activeServerProvider.future);
  }

  /// Puts the app back on the chats, with no page visited.
  void backToChats() {
    visited.clear();
    location = Routes.chat;
  }
}

final class _Secrets extends InMemorySecureKeyValueStore {
  Completer<void>? stopped;

  @override
  Future<void> deleteAll() {
    final stopped = this.stopped;
    if (stopped == null) return super.deleteAll();
    this.stopped = null;
    stopped.complete();
    return Completer<void>().future;
  }
}

final class _Opener implements DatabaseOpenerPort {
  _Opener(this.device);

  final TwoKindsDevice device;

  @override
  QueryExecutor open(String name) =>
      NativeDatabase(File('${device._dir.path}/$name.sqlite'));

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
