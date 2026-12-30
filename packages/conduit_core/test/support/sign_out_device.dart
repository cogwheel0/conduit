/// One device for the sign-out tests: its stores outlive a process, and
/// its server holds the sign-out answer.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/auth/jwt_claims.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/socket_transport_availability.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/persistence/unfinished_sign_outs.dart';
import 'package:conduit_core/ports/browser_auth_port.dart';
import 'package:conduit_core/ports/cookie_jar_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:hive_ce/hive.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

// Shaped like JWTs so the stored-token fast path accepts them.
const tokenA = 'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImEifQ.signature-for-account-a';
const tokenB = 'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImIifQ.signature-for-account-b';
const tokenNew =
    'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImEyIn0.signature-for-a-second-sign-in';

const users = {
  tokenA: User(
    id: 'user-a',
    username: 'a',
    email: 'a@example.test',
    role: 'user',
  ),
  tokenNew: User(
    id: 'user-a',
    username: 'a',
    email: 'a@example.test',
    role: 'user',
  ),
  tokenB: User(
    id: 'user-b',
    username: 'b',
    email: 'b@example.test',
    role: 'user',
  ),
};

/// Who [token] signs in as: one of [users], or, for an Open WebUI 0.14.2
/// token, the user its `id` names.
User? userOf(String? token) {
  final known = users[token];
  if (known != null || token == null) return known;
  final id = jwtClaims(token)?['id'];
  return users.values.where((user) => user.id == id).firstOrNull;
}

const serverA = ServerConfig(
  id: 'a',
  name: 'A',
  url: 'https://a.example',
  // A's proxy session, sent with every request to A.
  customHeaders: {'Cookie': 'proxy_session=a'},
);
const serverB = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
const serverC = ServerConfig(id: 'c', name: 'C', url: 'https://c.example');
// A second account on A's server, signed in to as A's user again.
const serverANew = ServerConfig(
  id: 'a-new',
  name: 'A',
  url: 'https://a.example',
);

/// One device: its stores outlive a process, its storage service does not.
final class SignOutDevice {
  SignOutDevice._(this._dir, this._boxes, this._database, this._workers);

  final Directory _dir;
  final HiveBoxes _boxes;
  final AppDatabase _database;
  final WorkerManager _workers;
  final secure = GatedSecureStore();
  final server = SignOutServer();
  final _processes = <ProviderContainer>[];
  late OptimizedStorageService storage = _newStorage();
  HeldGate? _renewalGate;
  String? _renewalGateOf;

  /// [inMemory] keeps every box in memory, so the device runs on fake time:
  /// nothing it does then waits on a file.
  static Future<SignOutDevice> open({bool inMemory = false}) async {
    final dir = await Directory.systemTemp.createTemp('logout-test');
    Hive.init(dir.path);
    Future<Box<dynamic>> box(String name) => inMemory
        ? Hive.openBox<dynamic>(name, bytes: Uint8List(0))
        : Hive.openBox<dynamic>(name);
    final boxes = HiveBoxes(
      preferences: await box(HiveBoxNames.preferences),
      caches: await box(HiveBoxNames.caches),
      attachmentQueue: await box(HiveBoxNames.attachmentQueue),
      metadata: await box(HiveBoxNames.metadata),
    );
    return SignOutDevice._(
      dir,
      boxes,
      AppDatabase(NativeDatabase.memory()),
      WorkerManager(maxConcurrentTasks: 1),
    );
  }

  /// The shared WebView's cookie store; one per device, across processes.
  final webView = FakeWebView();

  /// While set, the sign-in through the system's browser.
  BrowserSignInService? browserSignIn;

  /// While set, a browser sign-in's renewal fails so.
  BrowserSignInFailure? browserRenewalFails;

  /// While set, a browser sign-in's renewal brings this.
  BrowserSignInRenewal Function()? browserRenews;

  /// When set, the next sign-out's storage call throws before it clears.
  var signOutThrows = false;

  /// When set, the next removal of an account throws before it removes any.
  var removalThrows = false;

  /// When set, the next full clear throws once it has cleared.
  var clearAllThrows = false;

  /// Run once as the next conditional clear waits for storage's lock.
  Future<void> Function()? beforeNextClear;

  /// Run once a conditional clear is done, storage's lock let go.
  void Function()? afterClear;

  /// When set, the next save of the transport options waits for it.
  Completer<void>? holdTransportSave;

  /// While set, there is no live client: the server reloading.
  var clientless = false;

  /// When set, the next commit of a session fails once it was shown,
  /// and storage rolls it back.
  var commitFailsAfterShown = false;

  /// When set, the next commit of a session signed in through a proxy throws.
  var proxyCommitThrows = false;

  /// Run once, right after the next capture of a server's ownership
  /// returns, before its caller goes on: a change landing between two reads.
  Future<void> Function()? afterNextOwnershipCapture;

  /// When set, the next hold of browser renewals fails.
  var renewalHoldFails = false;

  /// The accounts the host was told were signed out, in order.
  final hostToldSignedOut = <String?>[];

  OptimizedStorageService _newStorage() => _Storage(
    this,
    database: () => _database,
    secureStorage: secure,
    boxes: _boxes,
    workerManager: _workers,
  );

  bool get markerSet => UnfinishedSignOuts.stored().any;

  /// An earlier version's sign-out, or a full one, left unfinished: whose it
  /// was isn't said.
  Future<void> markUnfinishedForAll() async {
    await PreferencesStore.put(PreferenceKeys.incompleteLogoutFence, true);
    for (final process in _processes) {
      await process
          .read(incompleteLogoutFenceProvider.notifier)
          .mark(publishState: false);
    }
  }

  /// The app ends, for good, as it is about to make the write after the next
  /// [writes], to the keychain or the preferences. Completes once it does. It
  /// starts again with [startsAgain].
  Future<void> endsAfter(int writes) {
    final end = DeviceEnd(writes);
    secure.end = end;
    PreferencesStore.debugOverride(
      _EndingPreferences(end, {
        for (final key in PreferencesStore.keys())
          key: PreferencesStore.getRaw(key),
      }),
    );
    return end.reached.future;
  }

  Future<SignOutProcess> startsAgain() async {
    secure.end = null;
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({
        for (final key in PreferencesStore.keys())
          key: PreferencesStore.getRaw(key),
      }),
    );
    await restart();
    return start();
  }

  /// The next hold of browser renewals waits until released: a renewal
  /// running when the sign-out began.
  /// With [of], the next hold that holds that account's renewals.
  HeldGate holdNextRenewalHold({String? of}) {
    _renewalGateOf = of;
    return _renewalGate = HeldGate();
  }

  Future<void> _signIn(ServerConfig server, String token) async {
    await storage.setActiveServerId(server.id);
    await storage.saveAuthToken(token);
    await storage.saveCredentials(
      serverId: server.id,
      username: 'user-${server.id}',
      password: 'pw-${server.id}',
    );
    await storage.bindAccountUser(server.id, userOf(token)!.id);
    await storage.saveLocalUser(userOf(token));
  }

  /// A and B signed in, each with a saved password; A in use, with [a],
  /// and B with [b].
  /// (The start-up sweep drops a browser sign-in session no browser sign-in
  /// saved; storage's own tests cover those sessions.)
  Future<void> twoAccounts({
    String a = tokenA,
    String b = tokenB,
    ServerConfig aServer = serverA,
  }) async {
    await storage.saveServerConfigs([aServer, serverB, serverC]);
    await _signIn(serverB, b);
    await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
    await _signIn(aServer, a);
  }

  /// A and B signed in, A in use, B on another server that issued the same
  /// token string.
  Future<void> twoAccountsSameToken() async {
    await storage.saveServerConfigs([serverA, serverB, serverC]);
    await _signIn(serverB, tokenA);
    await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
    await _signIn(serverA, tokenA);
  }

  /// A signed in, B signed in, and A's user signed in to again as a new
  /// account on A's server, in use: a duplicate to merge into A.
  Future<void> duplicateAccounts() async {
    await storage.saveServerConfigs([serverA, serverB, serverANew]);
    await _signIn(serverB, tokenB);
    await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
    await _signIn(serverA, tokenA);
    await storage.switchActiveServer(fromServerId: 'a', toServerId: 'a-new');
    await _signIn(serverANew, tokenNew);
  }

  /// A process: a fresh container over this device's storage, returned once
  /// its auth settles unless [settle] is false.
  ///
  /// With [openWebUi], every Open WebUI client is the production one, live
  /// client included, with only its transport answered by [openWebUi].
  Future<SignOutProcess> start({
    TailscaleRuntimePort? tailscale,
    HttpClientAdapter? openWebUi,
    bool settle = true,
    bool proxySignInShownInPlace = false,
    List<Override> overrides = const [],
  }) async {
    HttpClientAdapter transport() => openWebUi ?? _ServerTransport(server);
    final container = ProviderContainer(
      overrides: [
        if (tailscale != null)
          tailscaleRuntimePortProvider.overrideWithValue(tailscale),
        proxySignInShownInPlaceProvider.overrideWithValue(
          proxySignInShownInPlace,
        ),
        optimizedStorageServiceProvider.overrideWithValue(storage),
        secureStorageProvider.overrideWithValue(secure),
        if (openWebUi == null)
          apiServiceProvider.overrideWith((ref) {
          final active = ref.watch(activeServerProvider).asData?.value;
          if (active == null || clientless) return null;
          final api = _Api(
            active,
            _workers,
            server,
            authToken: ref.watch(apiAuthTokenMirrorProvider),
          );
          ref.onDispose(api.dispose);
          return api;
        }),
        // The production factories, interceptor and all, with only their
        // transport answered by the server.
        savedCredentialAuthApiFactoryProvider.overrideWith(
          (ref) => _answeredBy(transport, savedCredentialAuthApiFactory(ref)),
        ),
        signOutRequestApiFactoryProvider.overrideWith(
          (ref) => _answeredBy(transport, signOutRequestApiFactory(ref)),
        ),
        hostSignedOutProvider.overrideWithValue(hostToldSignedOut.add),
        browserSignInServiceProvider.overrideWith(
          (ref) =>
              browserSignIn ??
              _Renewals(ref.watch(browserAuthPortProvider), this),
        ),
        openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
        databaseManagerProvider.overrideWithValue(_Databases()),
        cookieJarProvider.overrideWithValue(webView),
        ...overrides,
      ],
    );
    _processes.add(container);
    if (openWebUi != null) {
      container.listen<ApiService?>(apiServiceProvider, (_, api) {
        api?.dio.httpClientAdapter = openWebUi;
      }, fireImmediately: true);
    }
    if (proxySignInShownInPlace) {
      container.listen(proxySignInNeededProvider, (_, _) {});
    }
    container.read(openWebUiAccountStorageIsolationProvider);
    final process = SignOutProcess(container);
    if (settle) await process.settled();
    return process;
  }

  /// The process ends without finishing anything: the next one starts over
  /// the same stores.
  Future<void> restart() async {
    for (final container in _processes) {
      container.dispose();
    }
    _processes.clear();
    storage = _newStorage();
  }

  Future<void> close() async {
    for (final container in _processes) {
      container.dispose();
    }
    _workers.dispose();
    await _database.close();
    await Hive.close();
    if (_dir.existsSync()) _dir.deleteSync(recursive: true);
  }

  /// Nothing of [accountId]'s sign-in is left anywhere on the device.
  Future<void> checkSignedOut(String accountId, String token) async {
    final stored = await secure.readAll();
    check(
      because: 'live token',
      stored['auth_token_v2'],
    ).not((it) => it.equals(token));
    check(
      because: 'vaulted token',
      stored['auth_token_server_v1:$accountId'],
    ).isNull();
    check(
      because: 'vaulted password',
      stored['user_credentials_server_v1:$accountId'],
    ).isNull();
    check(
      because: 'browser session',
      stored['browser_sign_in_session_v1:$accountId'],
    ).isNull();
    final live = stored['user_credentials_v2'];
    if (live != null) {
      check(
        because: 'live password',
        (jsonDecode(live) as Map)['serverId'],
      ).not((it) => it.equals(accountId));
    }
  }

  /// [accountId]'s sign-in is all there: its token and password, live or
  /// vaulted.
  Future<void> checkKept(String accountId, String token) async {
    final stored = await secure.readAll();
    final live = stored['user_credentials_v2'];
    final liveIsIts =
        live != null && (jsonDecode(live) as Map)['serverId'] == accountId;
    check(
      because: '$accountId token',
      stored['auth_token_v2'] == token ||
          stored['auth_token_server_v1:$accountId'] == token,
    ).isTrue();
    check(
      because: '$accountId password',
      liveIsIts || stored['user_credentials_server_v1:$accountId'] != null,
    ).isTrue();
  }
}

SavedCredentialAuthApiFactory _answeredBy(
  HttpClientAdapter Function() transport,
  SavedCredentialAuthApiFactory factory,
) => ({required serverConfig, required workerManager}) {
  final api = factory(
    serverConfig: serverConfig,
    workerManager: workerManager,
  );
  api.dio.httpClientAdapter = transport();
  return api;
};

/// Preferences whose removals of the incomplete-sign-out marker after the
/// first [holdMarkerRemovalsAfter] wait until released.
final class GatedPreferences extends InMemoryKeyValueStore {
  int? holdMarkerRemovalsAfter;
  var _removals = 0;
  final _held = Completer<void>();

  void releaseHeld() {
    if (!_held.isCompleted) _held.complete();
  }

  @override
  Future<bool> remove(String key) async {
    if (key == PreferenceKeys.incompleteLogoutFence &&
        holdMarkerRemovalsAfter != null &&
        ++_removals > holdMarkerRemovalsAfter!) {
      await _held.future;
    }
    return super.remove(key);
  }
}

final class SignOutProcess {
  SignOutProcess(this.container);

  final ProviderContainer container;

  AuthStateManager get auth =>
      container.read(authStateManagerProvider.notifier);

  AuthState get current =>
      container.read(authStateManagerProvider).requireValue;

  /// The auth state once it is no longer loading: awaited as it is
  /// published, never polled.
  Future<AuthState> settled() async {
    await container.read(authStateManagerProvider.future);
    final settled = Completer<AuthState>();
    final subscription = container.listen<AsyncValue<AuthState>>(
      authStateManagerProvider,
      (_, next) {
        final auth = next.value;
        if (auth != null && !auth.isLoading && !settled.isCompleted) {
          settled.complete(auth);
        }
      },
      fireImmediately: true,
    );
    try {
      return await settled.future;
    } finally {
      subscription.close();
    }
  }
}

/// A Tailscale node that counts its starts.
final class CountingTailscale implements TailscaleRuntimePort {
  var starts = 0;

  @override
  bool get isAvailable => true;

  @override
  Stream<TailscaleRuntimeEvent> get events => const Stream.empty();

  @override
  Future<void> start(TailscaleStartParams params) async => starts++;

  @override
  Future<TailscaleStatus?> refreshStatus() async => null;

  @override
  Future<TailscaleRouteAnswer> routeTo(String host, int port) async =>
      TailscaleRouteAnswer.tailnet;

  @override
  void setTailnetOnlyHosts(Map<String, bool>? hosts) {}

  @override
  void rebind() {}

  @override
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() {}
}

/// A point a test waits to be reached, and holds until released.
final class HeldGate {
  final reached = Completer<void>();
  final release = Completer<void>();
}

/// The server: its sign-out answer is held until [answer] completes, then
/// fails with [failure] if one is set.
final class SignOutServer {
  final asked = Completer<void>();
  final answer = Completer<void>();
  final endedTokens = <String?>[];

  /// Each request a real client sent: its method and path.
  final endpoints = <String>[];

  /// Each sign-out request: where it went, its bearer, and its Cookie.
  final requests = <({String url, String? token, String? cookie})>[];
  Object? failure;

  /// What asking who a token belongs to fails with, if anything: its
  /// request fails as the client's transport does with it.
  Object? userFailure;

  /// Answers who a token belongs to instead, given who it does, when set.
  Future<User> Function(User user)? answerUser;
  Completer<Completer<void>>? _next;

  /// The answer of the next sign-out call after the first, once asked.
  Future<Completer<void>> nextCall() => (_next = Completer()).future;

  Future<void> signOut(
    String? token, {
    required String url,
    String? cookie,
  }) async {
    endedTokens.add(token);
    requests.add((url: url, token: token, cookie: cookie));
    final Completer<void> held;
    if (!asked.isCompleted) {
      asked.complete();
      held = answer;
    } else {
      held = Completer<void>();
      _next?.complete(held);
      _next = null;
    }
    await held.future;
    if (failure case final error?) throw error;
  }
}

/// A client that answers who its token belongs to, and passes its sign-out
/// to [SignOutServer], without a network.
final class _Api extends ApiService {
  _Api(
    ServerConfig config,
    WorkerManager workers,
    this._server, {
    super.authToken,
  }) : super(serverConfig: config, workerManager: workers);

  final SignOutServer _server;

  @override
  Future<User> getCurrentUser({
    bool suppressAuthFailureNotification = false,
    String? candidateAuthToken,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (_server.userFailure case final error?) {
      throw DioException(
        requestOptions: RequestOptions(path: '/api/v1/auths/'),
        error: error,
      );
    }
    final user = userOf(candidateAuthToken ?? authToken);
    if (user == null) throw StateError('unknown token');
    if (_server.answerUser case final answer?) return answer(user);
    return user;
  }

  var _closed = false;

  @override
  void dispose() {
    _closed = true;
    super.dispose();
  }

  // A closed client sends nothing, as Dio refuses requests once closed.
  @override
  Future<void> logout({ApiAuthSnapshot? authSnapshot}) async {
    if (_closed) throw StateError('closed before the request was sent');
    return _server.signOut(
      authToken,
      url: serverConfig.url,
      cookie: serverConfig.customHeaders['Cookie'],
    );
  }
}

/// The real storage, whose sign-out call can be made to throw.
final class _Storage extends OptimizedStorageService {
  _Storage(
    this._device, {
    required super.database,
    required super.secureStorage,
    required super.boxes,
    required super.workerManager,
  });

  final SignOutDevice _device;

  @override
  Future<void> saveLocalTransportOptions(
    SocketTransportAvailability? options,
  ) async {
    final held = _device.holdTransportSave;
    _device.holdTransportSave = null;
    await held?.future;
    return super.saveLocalTransportOptions(options);
  }

  @override
  Future<ServerSessionOwnershipSnapshot?> captureServerSessionOwnership({
    required ServerConfig validatedConfig,
    required bool requireActive,
  }) async {
    final snapshot = await super.captureServerSessionOwnership(
      validatedConfig: validatedConfig,
      requireActive: requireActive,
    );
    final after = _device.afterNextOwnershipCapture;
    _device.afterNextOwnershipCapture = null;
    await after?.call();
    return snapshot;
  }

  @override
  Future<bool> commitExistingServerSession({
    required ServerSessionOwnershipSnapshot ownership,
    required String token,
    required bool Function() canCommit,
    required FutureOr<void> Function() publish,
    Map<String, String>? rememberedCredentials,
    Map<String, String>? expectedSavedCredentials,
    BrowserSessionCommit? browserSession,
    Map<String, String>? sessionHeaders,
    void Function()? onRollbackUncertain,
  }) {
    final fails = _device.commitFailsAfterShown;
    _device.commitFailsAfterShown = false;
    return super.commitExistingServerSession(
      ownership: ownership,
      token: token,
      canCommit: canCommit,
      publish: () async {
        await publish();
        if (fails) throw StateError('the commit failed once it was shown');
      },
      rememberedCredentials: rememberedCredentials,
      expectedSavedCredentials: expectedSavedCredentials,
      browserSession: browserSession,
      sessionHeaders: sessionHeaders,
      onRollbackUncertain: onRollbackUncertain,
    );
  }

  @override
  Future<bool> removeAccount(String accountId, {String? thenActivate}) async {
    if (_device.removalThrows) {
      _device.removalThrows = false;
      throw StateError('storage gave way');
    }
    return super.removeAccount(accountId, thenActivate: thenActivate);
  }

  @override
  Future<bool> clearAuthDataIf({
    required bool Function() canClear,
    Set<String>? Function()? whose,
  }) async {
    final before = _device.beforeNextClear;
    _device.beforeNextClear = null;
    await before?.call();
    final cleared = await super.clearAuthDataIf(
      canClear: canClear,
      whose: whose,
    );
    _device.afterClear?.call();
    return cleared;
  }

  @override
  Future<bool> commitServerConfigCandidateSession({
    required ServerConfig candidate,
    required int transactionId,
    required String token,
    required bool Function() canCommit,
    required FutureOr<void> Function() publish,
    void Function()? onRollbackUncertain,
  }) {
    if (_device.proxyCommitThrows) {
      _device.proxyCommitThrows = false;
      throw StateError('keychain locked');
    }
    return super.commitServerConfigCandidateSession(
      candidate: candidate,
      transactionId: transactionId,
      token: token,
      canCommit: canCommit,
      publish: publish,
      onRollbackUncertain: onRollbackUncertain,
    );
  }

  @override
  Future<bool> clearAllIf({
    required bool Function() canClear,
    required bool preserveServerDetails,
    Future<void> Function()? onClear,
    Future<void> Function({required bool whole})? onCleared,
  }) async {
    final cleared = await super.clearAllIf(
      canClear: canClear,
      preserveServerDetails: preserveServerDetails,
      onClear: onClear,
      onCleared: onCleared,
    );
    if (_device.clearAllThrows) {
      _device.clearAllThrows = false;
      throw StateError('server details could not be restored');
    }
    return cleared;
  }

  @override
  Future<SignOutSessionResult> signOutSession({
    required String? accountId,
    required String? token,
    required bool Function() newerSessionCommitted,
    required Future<bool> Function() markIncomplete,
    required Future<bool> Function() retireMarker,
    bool Function()? markerFound,
    String? serverId,
    Future<bool>? webViewPurge,
    bool byIdIfNotFound = true,
    NamedSignOut? named,
  }) {
    if (_device.signOutThrows) {
      _device.signOutThrows = false;
      return Future.error(StateError('storage gave way'));
    }
    return super.signOutSession(
      accountId: accountId,
      token: token,
      newerSessionCommitted: newerSessionCommitted,
      markIncomplete: markIncomplete,
      retireMarker: retireMarker,
      markerFound: markerFound,
      named: named,
      serverId: serverId,
      webViewPurge: webViewPurge,
      byIdIfNotFound: byIdIfNotFound,
    );
  }
}

/// Browser sign-in, with its first renewal hold held by the device's gate.
final class _Renewals extends BrowserSignInService {
  _Renewals(BrowserAuthPort port, this._device) : super(port: port);

  final SignOutDevice _device;

  final _held = <String, Set<Future<void>>>{};

  @override
  Future<BrowserSignInRenewal> renew({
    required String accountId,
    required ApiService api,
    required OptimizedStorageService storage,
  }) async {
    if (_device.browserRenewalFails case final failure?) {
      throw BrowserSignInException(failure);
    }
    if (_device.browserRenews case final renews?) return renews();
    return super.renew(accountId: accountId, api: api, storage: storage);
  }

  // As the real service: a hold waits for every hold of the same accounts
  // taken before it to be let go, and each counts until it is.
  @override
  Future<void Function()> holdRenewalsOf(
    Iterable<String> accountIds, {
    Duration? waitLimit,
  }) async {
    if (_device.renewalHoldFails) {
      _device.renewalHoldFails = false;
      throw StateError('renewals could not be held');
    }
    final ids = accountIds.toSet();
    final before = [for (final id in ids) ...?_held[id]];
    final released = Completer<void>();
    for (final id in ids) {
      (_held[id] ??= {}).add(released.future);
    }
    final gate = _device._renewalGate;
    final of = _device._renewalGateOf;
    if (gate != null && (of == null || ids.contains(of))) {
      _device._renewalGate = null;
      gate.reached.complete();
      // A renewal running until the gate opens, waited for as the service
      // waits for one.
      await (waitLimit == null
          ? gate.release.future
          : gate.release.future.timeout(waitLimit, onTimeout: () {}));
    }
    final waiting = Future.wait(before);
    await (waitLimit == null
        ? waiting
        : waiting.timeout(waitLimit, onTimeout: () => const []));
    return () {
      if (!released.isCompleted) released.complete();
      for (final id in ids) {
        _held[id]?.remove(released.future);
      }
    };
  }
}

/// The transport of a real client, answered by [SignOutServer]: what the
/// interceptor let through, as sent.
final class _ServerTransport implements HttpClientAdapter {
  _ServerTransport(this._server);

  final SignOutServer _server;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final bearer = options.headers['Authorization'] as String?;
    _server.endpoints.add('${options.method} ${options.uri.path}');
    if (_server.userFailure case final error?
        when options.uri.path.endsWith('/api/v1/auths/')) {
      throw error;
    }
    await _server.signOut(
      bearer?.replaceFirst('Bearer ', ''),
      url: options.uri.origin,
      cookie: options.headers['Cookie'] as String?,
    );
    return ResponseBody.fromString(
      '{}',
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The end of the app after some more writes; those after it never answer.
final class DeviceEnd {
  DeviceEnd(this._left);

  int _left;
  final reached = Completer<void>();

  /// Null while the app goes on.
  Future<Never>? write() {
    if (_left-- > 0) return null;
    if (!reached.isCompleted) reached.complete();
    return Completer<Never>().future;
  }
}

final class _EndingPreferences extends InMemoryKeyValueStore {
  _EndingPreferences(this._end, super.seed);

  final DeviceEnd _end;

  @override
  Future<bool> setBool(String key, bool value) =>
      _end.write() ?? super.setBool(key, value);

  @override
  Future<bool> setString(String key, String value) =>
      _end.write() ?? super.setString(key, value);

  @override
  Future<bool> setStringList(String key, List<String> value) =>
      _end.write() ?? super.setStringList(key, value);

  @override
  Future<bool> remove(String key) => _end.write() ?? super.remove(key);
}

/// The secure store, with one read that can be held and one delete that is
/// refused, once.
final class GatedSecureStore extends InMemorySecureKeyValueStore {
  DeviceEnd? end;

  String? refusedDeleteKey;

  /// Read as failing while set.
  String? unreadableKey;

  /// How many reads of [unreadableKey] still pass.
  int readsLeft = 0;

  /// Refused every time, until cleared.
  String? alwaysRefusedDeleteKey;

  /// Its delete never answers, while set.
  String? stalledDeleteKey;

  /// Written as failing while set.
  String? unwritableKey;
  String? _gatedKey;
  HeldGate? _gate;

  HeldGate gate(String key) {
    _gatedKey = key;
    return _gate = HeldGate();
  }

  @override
  Future<String?> read({required String key}) async {
    if (key == unreadableKey && --readsLeft < 0) throw StateError('keychain locked');
    final gate = _gate;
    if (gate != null && key == _gatedKey) {
      _gate = null;
      gate.reached.complete();
      await gate.release.future;
    }
    return super.read(key: key);
  }

  @override
  Future<void> write({required String key, required String? value}) {
    if (key == unwritableKey) throw StateError('keychain locked');
    if (end?.write() case final ended?) return ended;
    return super.write(key: key, value: value);
  }

  @override
  Future<void> delete({required String key}) {
    if (key == stalledDeleteKey) return Completer<void>().future;
    if (key == alwaysRefusedDeleteKey) {
      throw StateError('keychain refused $key');
    }
    if (key == refusedDeleteKey) {
      refusedDeleteKey = null;
      throw StateError('keychain refused $key');
    }
    if (end?.write() case final ended?) return ended;
    return super.delete(key: key);
  }
}

/// The shared WebView's cookie store, whose purge can fail.
final class FakeWebView implements CookieJarPort {
  var purgeSucceeds = true;

  /// False on a host without a WebView: as the phone's jar, its purge then
  /// answers false, having nothing to clear.
  var supported = true;
  var pendingPurgesFinished = 0;

  /// Whether the device keeps that the next sign-in page clears the store.
  /// Not unless a test says so: a sign-out then has only its purge, and one
  /// that fails leaves it unfinished, as many tests need it.
  var keepsMark = false;

  /// How often a sign-out asked for that, and what the device then held.
  final marks = <Map<String, String>>[];
  Future<Map<String, String>> Function()? heldAtMark;

  /// How many of them were for everybody's sign-ins, Hermes' too.
  var marksForAll = 0;

  /// While set, that write does not answer until it completes.
  Completer<void>? holdMark;

  /// While set, a full purge does not answer until it completes.
  Completer<void>? holdPurges;

  /// While set, finishing an earlier purge does not answer until it
  /// completes; then with [pendingAnswer], when set.
  Completer<void>? holdPending;
  bool? pendingAnswer;

  /// Completes when finishing an earlier purge is asked for.
  final pendingAsked = Completer<void>();

  /// Completes when a full purge is asked for.
  final purgeAsked = Completer<void>();

  @override
  bool get isSupported => supported;

  @override
  Future<bool> clearAll() async {
    if (!supported) return false;
    if (!purgeAsked.isCompleted) purgeAsked.complete();
    final hold = holdPurges;
    if (hold != null) await hold.future;
    return purgeSucceeds;
  }

  @override
  Future<bool> clearBeforeNextSignIn({bool everything = false}) async {
    marks.add(await heldAtMark?.call() ?? const {});
    if (everything) marksForAll++;
    if (holdMark case final hold?) await hold.future;
    return keepsMark;
  }

  @override
  Future<bool> completePendingClear() async {
    pendingPurgesFinished++;
    if (holdPending case final hold?) {
      if (!pendingAsked.isCompleted) pendingAsked.complete();
      await hold.future;
    }
    return pendingAnswer ?? purgeSucceeds;
  }

  @override
  Future<Set<String>> identitiesFor(String origin) async => const {};

  @override
  Future<bool> clearCookies() async => purgeSucceeds;

  @override
  Future<bool> clearForOrigin(String origin) async => purgeSucceeds;

  @override
  Future<bool> clearWebsiteData() async => purgeSucceeds;
}

/// Follows auth as the real barrier does; keeps no data of its own.
final class _Isolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {
    ref.listen(authStateManagerProvider, (_, _) {});
  }

  @override
  Future<void> recordAccountPurge(String accountId) async {}

  @override
  Future<void> purgeAccount(
    String accountId, {
    bool keepsRecord = false,
  }) async {}

  @override
  void beginAccountSwitch() {}
}

final class _Databases extends Mock implements DatabaseManager {
  _Databases() {
    when(closeActive).thenAnswer((_) async {});
  }
}
