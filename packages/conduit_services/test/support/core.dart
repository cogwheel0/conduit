import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart'
    show
        appDatabaseProvider,
        openWebUiCertifiedDatabaseServerProvider,
        openWebUiDatabaseAccessProvider;
import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show
        authStatusProvider,
        isAuthLoadingProvider2,
        isAuthenticatedProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isChatStreamingProvider;
import 'package:conduit_core/features/chat/providers/remap_route_sync_provider.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        defaultModelProvider,
        modelsProvider,
        openWebUiAccountStorageIsCertified,
        reviewerModeProvider,
        selectedModelProvider;
import 'package:conduit_core/providers/storage_providers.dart'
    show optimizedStorageServiceProvider;
import 'package:conduit_core/services/settings_service.dart'
    show AppSettingsHostDefaults;
import 'package:conduit_core/sync/outbox_drainer.dart'
    show outboxDrainGateProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/drift.dart'
    show ApplyInterceptor, DatabaseConnection, QueryExecutor, QueryInterceptor;
import 'package:drift/isolate.dart' show DatabaseOpener, DriftIsolate;
import 'package:drift/native.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart' show addTearDown;

import 'fake_owui_auth_server.dart';

/// For a bare container: nobody is signed in to Open WebUI, and it is not the
/// App Review demo.
final List<Override> signedOut = <Override>[
  reviewerModeProvider.overrideWithValue(false),
  isAuthenticatedProvider2.overrideWithValue(false),
  isAuthLoadingProvider2.overrideWithValue(false),
  authStatusProvider.overrideWithValue(AuthStatus.unauthenticated),
];

/// Leaves no store to the test after this one. The loader outlives a reset, and
/// would hand out this test's store, with who was in charge in it, to whatever
/// loads the preferences next in the same isolate.
void dropTestPreferences() {
  PreferencesStore.debugReset();
  PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
}

/// Selects model [id] in [app] as one nobody picked. The search for the default
/// could still replace such a one, so it has ended first.
Future<void> selectUnpicked(ProviderContainer app, String id) async {
  final models = await readSettled(app, modelsProvider.future);
  await readSettled(app, defaultModelProvider.future);
  final model = models.firstWhere((model) => model.id == id);
  app.read(selectedModelProvider.notifier).set(model);
}

/// The core as the service tests host it, with nothing of the desktop's:
/// preferences and credentials in memory, Hive and the account databases
/// in [dataDir], connectivity the test reports, and the desktop's policy
/// values so what the tests expect is unchanged.
///
/// [interceptDatabase], given a database's file name, returns what that
/// database's queries and close go through (null for none). [databases]
/// replaces the account databases in [dataDir], [preferences] the
/// preferences kept in memory, and the schedulers and [lifecycle] the
/// root's own. [outboxDrainGate], when given, is what every outbox drain
/// waits for first ([outboxDrainGateProvider]): a test that must decide
/// when this device's changes reach the server passes one it opens itself.
/// [secureStore] replaces the in-memory secure storage.
Future<CoreRuntime> startTestCore(
  Directory dataDir, {
  QueryInterceptor? Function(String fileName)? interceptDatabase,
  DatabaseOpenerPort? databases,
  KeyValueStore? preferences,
  FlushScheduler? flushScheduler,
  PostFrameScheduler? postFrameScheduler,
  AppLifecyclePort? lifecycle,
  Future<void> Function()? outboxDrainGate,
  SecureKeyValueStore? secureStore,
  List<Override> overrides = const <Override>[],
}) async {
  // `PreferencesStore` is process-wide and keeps the first store it loads,
  // so each runtime gets its own rather than one an earlier test left.
  PreferencesStore.debugReset();
  PreferencesStore.installLoader(
    () async => preferences ?? InMemoryKeyValueStore(),
  );
  await PreferencesStore.ensureInitialized();
  // So is what each address said its version is, and a new server may get the
  // port of an earlier test's older one.
  OpenWebUiServerVersions.debugReset();

  Hive.init('${dataDir.path}/hive');
  final connectivity = TestConnectivity();
  final boxes = <Box<dynamic>>[];
  // Releases what was acquired: the runtime's own close, or a later step
  // that throws.
  Future<void> close() async {
    await connectivity.dispose();
    for (final box in boxes) {
      await box.close();
    }
    dropTestPreferences();
  }

  Future<Box<dynamic>> open(String name) async {
    final box = await Hive.openBox<dynamic>(name);
    boxes.add(box);
    return box;
  }

  final opened = databases == null
      ? _TestDatabases(Directory('${dataDir.path}/db'), interceptDatabase)
      : null;
  try {
    return await CoreRuntime.start(
      host: CoreHostBindings(
        secureStore: secureStore ?? InMemorySecureKeyValueStore(),
        hiveBoxes: HiveBoxes(
          preferences: await open(HiveBoxNames.preferences),
          caches: await open(HiveBoxNames.caches),
          attachmentQueue: await open(HiveBoxNames.attachmentQueue),
          metadata: await open(HiveBoxNames.metadata),
        ),
        databaseOpener: databases ?? opened!,
        worker: const DaemonWorkerPort(),
        connectivity: connectivity,
        reportNetwork: connectivity.report,
        overrides: <Override>[
          if (outboxDrainGate != null)
            outboxDrainGateProvider.overrideWithValue(outboxDrainGate),
          ...overrides,
        ],
        // The runtime has closed its databases by now: their files are
        // left as they stay once each one's isolate has ended.
        close: () async {
          await opened?.closed();
          await close();
        },
        flushScheduler: flushScheduler,
        postFrameScheduler: postFrameScheduler,
        lifecycle: lifecycle,
      ),
      policy: const CoreHostPolicy(
        settingsDefaults: AppSettingsHostDefaults(
          sendOnEnter: true,
          notificationsEnabled: true,
        ),
        readAloudLiveDeviceSpeech: true,
      ),
    );
  } on Object {
    await close();
    rethrow;
  }
}

/// Online until the test reports otherwise ([report]).
final class TestConnectivity implements ConnectivityPort {
  final StreamController<bool> _changes = StreamController<bool>.broadcast();
  bool _online = true;

  void report(bool online) {
    if (online == _online) return;
    _online = online;
    _changes.add(online);
  }

  @override
  Future<bool> hasNetworkInterface() async => _online;

  @override
  Stream<bool> get onChanged => _changes.stream;

  Future<void> dispose() => _changes.close();
}

/// A data layout in [root], as the desktop lays out its user data.
final class TestPaths implements PathsPort {
  TestPaths(this.root);

  final Directory root;

  Directory _dir(String name) =>
      Directory('${root.path}/$name')..createSync(recursive: true);

  @override
  Future<Directory> applicationSupport() async => root;

  @override
  Future<Directory> cache() async => _dir('cache');

  @override
  Future<Directory> logs() async => _dir('logs');

  @override
  Future<Directory> staging() async => _dir('staging');
}

/// Each account's database in a file of its own, as on the desktop, on an
/// isolate of its own as `NativeDatabase.createInBackground` puts it.
///
/// Drift's close returns before that isolate has closed the file: a
/// transaction still open then (a migration as the database first opens) is
/// rolled back and its journal deleted afterwards. [closed] completes once
/// every isolate has ended, so nothing changes the files after it.
final class _TestDatabases implements DatabaseOpenerPort {
  _TestDatabases(this._directory, this._intercept);

  final Directory _directory;
  final QueryInterceptor? Function(String fileName)? _intercept;
  final List<Future<void>> _ended = <Future<void>>[];

  @override
  QueryExecutor open(String serverId) {
    _directory.createSync(recursive: true);
    final path = '${_directory.path}/$serverId.sqlite';
    final database = DatabaseConnection.delayed(
      Future.sync(() async {
        final isolate = await DriftIsolate.spawn(
          _nativeDatabaseAt(path),
          isolateSpawn: _spawn,
        );
        return isolate.connect(singleClientMode: true);
      }),
    );
    final interceptor = _intercept?.call(serverId);
    return interceptor == null
        ? database
        : database.interceptWith(interceptor);
  }

  /// Registered before the spawn settles, so [closed] waits for an isolate
  /// still starting. One that fails to start sends no exit message: its
  /// wait ends at once, and its error reaches drift.
  Future<Isolate> _spawn<T>(void Function(T) entry, T message) {
    final ended = ReceivePort();
    final spawning = Isolate.spawn(entry, message, onExit: ended.sendPort);
    _ended.add(
      spawning.then<void>(
        (_) => ended.first,
        onError: (Object _) => ended.close(),
      ),
    );
    return spawning;
  }

  Future<void> closed() => Future.wait(_ended);

  @override
  Future<Directory> databaseDirectory() async =>
      _directory..createSync(recursive: true);
}

/// Opens the database at [path] on the isolate it is sent to: a top-level
/// function, so the closure carries nothing but the path.
DatabaseOpener _nativeDatabaseAt(String path) =>
    () => DatabaseConnection(NativeDatabase(File(path)));

/// Holds [owui]'s reads of the model list and empties [runtime]'s cached
/// list, so the next read of the list asks the server and waits there: the
/// returned hold lets it go, and [FakeOwuiAuthServer.modelsAsked] says that
/// read got there. No other read is out when this returns, so the next one
/// is the caller's.
///
/// A cache write still queued from an earlier load would fill the cache
/// again after it is emptied, unless a newer load has started: a write
/// lands only while its load is the newest. So one starts first, held with
/// the rest. Everything else that reads the list is settled before the
/// hold (mounting the list builds it; a build that finds a cached list may
/// refresh it), and the build that load's refresh of Direct's models asks
/// for runs while the cache still answers it.
Future<Completer<void>> holdModelListAtServer(
  CoreRuntime runtime,
  FakeOwuiAuthServer owui,
) async {
  final container = runtime.container;
  final models = container.read(modelsProvider.notifier);
  await readSettled(container, modelsProvider.future);
  await models.refresh();
  await readSettled(container, modelsProvider.future);
  final hold = owui.holdModels = Completer<void>();
  owui.modelsAsked = Completer<void>();
  final superseding = models.refresh();
  // Last out: the load ends once the hold below is let go.
  addTearDown(() => superseding);
  addTearDown(() {
    if (!hold.isCompleted) hold.complete();
  });
  await owui.modelsAsked.future;
  await readSettled(container, modelsProvider.future);
  owui.modelsAsked = Completer<void>();
  await container
      .read(optimizedStorageServiceProvider)
      .saveLocalModels(const []);
  container.invalidate(modelsProvider);
  return hold;
}

/// A data layout that exists nowhere, for a session that never reaches it.
const DaemonPaths testDaemonPaths = DaemonPaths(
  userData: '/conduit-test',
  database: '/conduit-test/db',
  cache: '/conduit-test/cache',
  logs: '/conduit-test/logs',
  staging: '/conduit-test/staging',
);

/// The Open WebUI account database of [runtime], once it is signed in to a
/// fake server and the database is open.
Future<AppDatabase> signedInOpenWebUiDatabase(CoreRuntime runtime) async {
  final owui = await FakeOwuiAuthServer.start(
    users: const {
      'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
    },
  );
  addTearDown(owui.close);
  final accounts = AccountsService(runtime.container, events: EventBus());
  addTearDown(accounts.dispose);
  final auth = AuthService(runtime.container);
  addTearDown(auth.dispose);
  await accounts.add(
    AddAccount(server: ServerDraft(name: 'Lab', url: owui.url), force: true),
  );
  await auth.loginWithPassword(
    const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
  );
  final opened = Completer<AppDatabase>();
  final watch = runtime.container.listen<AppDatabase?>(appDatabaseProvider, (
    _,
    database,
  ) {
    if (database != null && !opened.isCompleted) opened.complete(database);
  }, fireImmediately: true);
  addTearDown(watch.close);
  final database = await opened.future;
  await database.customSelect('SELECT 1').get();
  return database;
}

/// Holds what the phone app holds for the chat it has open, over a service
/// that follows that chat (`followsAppChat`): from its start, the listener
/// that moves the open chat to the id the server gives it, and from its chat
/// page, whether an answer is being written. Without the first, a chat
/// started from the app's empty page keeps its `local:` id, and its answer,
/// which the server does write, never reaches the page.
void holdAppChat(CoreRuntime runtime) {
  final remaps = runtime.container.listen<void>(
    remapRouteSyncProvider,
    (_, _) {},
  );
  addTearDown(remaps.close);
  final page = runtime.container.listen<bool>(
    isChatStreamingProvider,
    (_, _) {},
  );
  addTearDown(page.close);
}

/// Completes once the store of the Open WebUI account signed in to is open for
/// it, which a sign-in doesn't wait for. Until then the core closes any chat of
/// the account's that a test opens in the app: it may be the last account's.
Future<void> accountStorageOpen(CoreRuntime runtime) async {
  final container = runtime.container;
  final open = Completer<void>();
  void look(Object? _, Object? _) {
    if (openWebUiAccountStorageIsCertified(container) && !open.isCompleted) {
      open.complete();
    }
  }

  final watches = [
    container.listen<Object?>(openWebUiCertifiedDatabaseServerProvider, look),
    container.listen<Object?>(
      openWebUiDatabaseAccessProvider,
      look,
      fireImmediately: true,
    ),
  ];
  await open.future;
  for (final watch in watches) {
    watch.close();
  }
}

/// Completes once [runtime] neither syncs nor drains its outbox. Each turn
/// that ends asks for a sync, which drains too, a moment later: a send made
/// while a drain runs returns before its own request has gone out, and one
/// made after this only once it has.
Future<void> syncAtRest(CoreRuntime runtime) async {
  final engine = runtime.container.read(syncEngineProvider.notifier);
  await engine.requestPull(reason: 'test');
  await engine.drainerForTesting?.whenDrained;
}

/// An `outboxDrainGate` for [startTestCore]: a drain asked for while another
/// runs waits for it to end, rather than leaving its work to it. A send then
/// returns only once its own drain has sent its request, whatever sync
/// something else asks for meanwhile, so it never starts a turn the server
/// is about to hold. Only for tests with no answer waiting on another drain.
Future<void> Function() drainsInTurn(CoreRuntime Function() runtime) {
  var last = Future<void>.value();
  return () async {
    final before = last;
    final entered = Completer<void>();
    last = entered.future;
    await before;
    final engine = runtime().container.read(syncEngineProvider.notifier);
    var running = engine.drainerForTesting?.whenDrained;
    while (running != null) {
      await running;
      running = engine.drainerForTesting?.whenDrained;
    }
    // The drain begins as this returns: the next one looks after that.
    Timer.run(entered.complete);
  };
}
