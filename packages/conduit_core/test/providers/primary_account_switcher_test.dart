import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show endAccountCallsProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/navigation/providers/sidebar_availability_provider.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:fake_async/fake_async.dart';
import 'package:hive_ce/hive.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Parks through storage alone; the real boundary is covered by the park
/// and account-switch tests.
final class _Auth extends AuthStateManager {
  _Auth(this.storage);

  final OptimizedStorageService storage;
  int parks = 0;

  /// The next park fails once the account is put away.
  bool failsOnceParked = false;

  /// Runs while Open WebUI parks, as another action of the user's may.
  Future<void> Function()? duringPark;

  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'owui');

  @override
  Future<bool> parkActiveAccount({String? only}) async {
    parks++;
    await duringPark?.call();
    final active = await storage.getEffectiveActiveServerId();
    if (only != null && active != only) return false;
    await storage.parkActiveServer(fromServerId: active);
    if (failsOnceParked) {
      failsOnceParked = false;
      throw StateError('its database did not close');
    }
    return true;
  }

  /// A sign-in page has its server.
  void signsIn() {
    state = const AsyncData(AuthState(status: AuthStatus.unauthenticated));
    ref
      ..invalidate(serverConfigsProvider)
      ..invalidate(activeServerProvider);
  }

  @override
  Future<bool> abandonPendingAccount(
    String accountId, {
    required String? thenActivate,
  }) async =>
      await storage.removePendingAccount(
        accountId,
        thenActivate: thenActivate,
      ) !=
      null;
}

/// Storage whose strict read of the saved servers can be held.
final class _Storage extends OptimizedStorageService {
  _Storage({
    required super.secureStorage,
    required super.boxes,
    required super.workerManager,
  });

  /// Holds the next strict read until completed, when set; [reading]
  /// completes as it arrives.
  Completer<void>? strictGate;
  final reading = Completer<void>();

  /// The next read of who has a session fails, as with a locked keychain.
  bool locked = false;

  @override
  Future<Set<String>> accountIdsWithSession() async {
    if (locked) {
      locked = false;
      throw StateError('the keychain is locked');
    }
    return super.accountIdsWithSession();
  }

  @override
  Future<List<ServerConfig>> getServerConfigsStrict() async {
    final gate = strictGate;
    strictGate = null;
    if (gate != null) {
      reading.complete();
      await gate.future;
    }
    return super.getServerConfigsStrict();
  }
}

/// The Hermes connection, off until a test sets one up.
final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();

  void setUp() => state = const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example.com/v1',
    apiKey: 'test-key',
  );
}

final class _Accounts extends OpenWebUiAccountsController {
  _Accounts(this._ref, this.storage) : super(_ref);

  final Ref _ref;
  final OptimizedStorageService storage;
  final List<String> switches = <String>[];
  bool failSwitches = false;
  final List<String> signOuts = <String>[];
  bool failSignOut = false;

  @override
  Future<OpenWebUiAccountChangeResult> signOut(
    String accountId, {
    bool force = false,
  }) async {
    if (failSignOut) throw StateError('sign-out failed');
    if (!force && _ref.read(accountChangeReplyGuardProvider)()) {
      return OpenWebUiAccountChangeResult.blockedByActiveReply;
    }
    signOuts.add(accountId);
    await storage.saveServerConfigs([
      for (final config in await storage.getServerConfigsStrict())
        if (config.id != accountId) config,
    ]);
    return OpenWebUiAccountChangeResult.done;
  }

  /// Whether an addition from Open WebUI could be left.
  bool leaves = true;

  @override
  Future<bool> abandonPendingSignIn() async => leaves;

  @override
  Future<OpenWebUiAccountChangeResult> switchTo(
    String accountId, {
    bool force = false,
    bool Function()? stillFrom,
  }) async {
    if (failSwitches) throw StateError('switch failed');
    switches.add(accountId);
    await storage.switchActiveServer(toServerId: accountId);
    return OpenWebUiAccountChangeResult.done;
  }
}

final class _Push extends PushCoordinator {
  final calls = <String>[];
  void Function()? onRelease;

  @override
  PushState build() => const PushState();

  @override
  Future<void> releaseOpenWebUiAccounts(Iterable<String> accountIds) async {
    calls.add('release ${accountIds.join(',')}');
    onRelease?.call();
  }

  @override
  Future<void> setUpAgain(String scope) async => calls.add('set up $scope');
}

void main() {
  late Directory tempDir;
  late _Storage storage;
  late WorkerManager workers;
  late InMemorySecureKeyValueStore secure;
  late ProviderContainer container;
  late _Auth auth;
  late _Accounts accounts;
  late _Push push;
  var replying = false;
  var callsEnded = 0;
  var repliesStopped = 0;
  void Function()? onStop;
  final keeps = <String>[];
  var keepFails = false;
  var losesWaiting = false;

  const server = LibreChatServer(baseUrl: 'https://chat.example.com');
  final libreChatAccount = LibreChatAccount.forUser(
    server,
    const LibreChatUser(id: 'lc-user', name: 'Dev'),
  );

  setUp(() async {
    replying = false;
    keeps.clear();
    keepFails = false;
    losesWaiting = false;
    push = _Push();
    callsEnded = 0;
    repliesStopped = 0;
    onStop = null;
    tempDir = await Directory.systemTemp.createTemp('primary-switch-test');
    Hive.init(tempDir.path);
    final boxes = HiveBoxes(
      preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
      caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
      attachmentQueue: await Hive.openBox<dynamic>(
        HiveBoxNames.attachmentQueue,
      ),
      metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
    );
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    workers = WorkerManager(maxConcurrentTasks: 1);
    secure = InMemorySecureKeyValueStore();
    storage = _Storage(
      secureStorage: InMemorySecureKeyValueStore(),
      boxes: boxes,
      workerManager: workers,
    );
    await storage.saveServerConfigs(const [
      ServerConfig(id: 'owui', name: 'owui', url: 'https://owui.example.com'),
    ]);
    await storage.setActiveServerId('owui');
    await storage.saveAuthToken('owui-token');
    await PreferencesStore.put(
      'preferred_backend_v1',
      PreferredBackend.owui.name,
    );

    container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(secure),
        optimizedStorageServiceProvider.overrideWithValue(storage),
        workerManagerProvider.overrideWithValue(workers),
        authStateManagerProvider.overrideWith(() => auth = _Auth(storage)),
        openWebUiAccountsControllerProvider.overrideWith(
          (ref) => accounts = _Accounts(ref, storage),
        ),
        accountChangeReplyGuardProvider.overrideWithValue(() => replying),
        accountChangeStopRepliesProvider.overrideWithValue(
          () {
            repliesStopped++;
            onStop?.call();
          },
        ),
        endAccountCallsProvider.overrideWithValue(
          (_, {deletes = false}) => callsEnded++,
        ),
        keepWaitingMessagesProvider.overrideWithValue(() async {
          keeps.add('${await storage.getEffectiveActiveServerId()}');
          if (keepFails) throw StateError('the disk is full');
        }),
        waitingMessagesProvider.overrideWithValue(
          () => (kept: false, lost: losesWaiting),
        ),
        hermesConfigProvider.overrideWith(_Hermes.new),
        pushCoordinatorProvider.overrideWith(() => push),
      ],
    );
    await container.read(authStateManagerProvider.future);
    container.read(openWebUiAccountsControllerProvider);
    await container
        .read(libreChatRegistryProvider.notifier)
        .save(libreChatAccount);
  });

  tearDown(() async {
    container.dispose();
    workers.dispose();
    PreferencesStore.debugReset();
    await Hive.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  PrimaryAccountSwitcher switcher() =>
      container.read(primaryAccountSwitcherProvider);

  test('to LibreChat parks Open WebUI with its session kept', () async {
    final result = await switcher().useLibreChat(libreChatAccount.id);
    check(result).equals(PrimarySwitchResult.done);
    check(auth.parks).equals(1);
    check(storage.isOpenWebUiParked).isTrue();
    check(await storage.vaultedServerIds()).contains('owui');
    check(container.read(preferredBackendProvider)).equals(
      PreferredBackend.libreChat,
    );
    check(container.read(primaryAccountProvider)).equals(
      PrimaryAccountRef(PrimaryAccountKind.libreChat, libreChatAccount.id),
    );
    check(PrimarySwitchIntent.read()).isNull();
  });

  group('beside a Hermes agent', () {
    setUp(
      () => (container.read(hermesConfigProvider.notifier) as _Hermes).setUp(),
    );

    List<SidebarTabId> tabs() =>
        visibleSidebarTabs(container.read(sidebarTabAvailabilityProvider));

    /// Puts LibreChat in charge, reading the servers again after the park
    /// as the real one does.
    Future<void> useLibreChat() async {
      await switcher().useLibreChat(libreChatAccount.id);
      container.invalidate(activeServerProvider);
    }

    test('LibreChat in charge keeps its Chats tab', () async {
      await useLibreChat();
      // Open WebUI is parked: no Open WebUI account is active.
      check(await container.read(activeServerProvider.future)).isNull();
      check(container.read(hermesOnlyModeProvider)).isFalse();
      check(tabs()).deepEquals([SidebarTabId.chats, SidebarTabId.hermes]);
    });

    test(
      'Hermes chosen while LibreChat waits has the sidebar to itself',
      () async {
        await useLibreChat();
        await container
            .read(preferredBackendProvider.notifier)
            .set(PreferredBackend.hermes);
        check(await container.read(activeServerProvider.future)).isNull();
        check(container.read(hermesOnlyModeProvider)).isTrue();
        check(tabs()).deepEquals([SidebarTabId.hermes]);
      },
    );
  });

  test('back to Open WebUI takes its session up again', () async {
    await switcher().useLibreChat(libreChatAccount.id);
    final result = await switcher().useOpenWebUi('owui');
    check(result).equals(PrimarySwitchResult.done);
    check(accounts.switches).deepEquals(['owui']);
    check(storage.isOpenWebUiParked).isFalse();
    check(await storage.getAuthTokenStrict()).equals('owui-token');
    check(container.read(preferredBackendProvider)).equals(
      PreferredBackend.owui,
    );
    // LibreChat keeps its account in use for next time.
    check(container.read(activeLibreChatAccountProvider)).isNotNull();
  });

  test('an unknown account is refused', () async {
    check(
      await switcher().useLibreChat('librechat:missing'),
    ).equals(PrimarySwitchResult.unknownAccount);
    check(auth.parks).equals(0);
  });

  test('an unknown Open WebUI account is refused up front', () async {
    await switcher().useLibreChat(libreChatAccount.id);
    check(
      await switcher().useOpenWebUi('missing'),
    ).equals(PrimarySwitchResult.unknownAccount);
    check(accounts.switches).isEmpty();
    check(container.read(preferredBackendProvider)).equals(
      PreferredBackend.libreChat,
    );
    check(PrimarySwitchIntent.read()).isNull();
  });

  test('switches run in the order they were asked for', () async {
    final toLibreChat = switcher().useLibreChat(libreChatAccount.id);
    final back = switcher().useOpenWebUi('owui');
    check(await toLibreChat).equals(PrimarySwitchResult.done);
    check(await back).equals(PrimarySwitchResult.done);
    check(container.read(primaryAccountProvider)).equals(
      const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'owui'),
    );
    check(storage.isOpenWebUiParked).isFalse();
  });

  for (final (what, leave) in <(String, Future<void> Function())>[
    ('LibreChat', () => switcher().useLibreChat(libreChatAccount.id)),
    (
      'an account that is added',
      () => switcher().selectUnauthenticatedOpenWebUi(
        const ServerConfig(id: 'new', name: 'new', url: 'https://new.test'),
      ),
    ),
  ]) {
    test('what waits is kept while its account is still in charge, and it is '
        'not left for $what if that fails', () async {
      keepFails = true;
      await check(leave()).throws<StateError>();
      check(keeps).deepEquals(['owui']);
      check(await storage.getEffectiveActiveServerId()).equals('owui');
      check(auth.parks).equals(0);
      check(repliesStopped).equals(0);
      check(container.read(primaryAccountProvider).kind)
          .equals(PrimaryAccountKind.openWebUi);
    });
  }

  test('a waiting message that would be lost is asked about, both ways, with '
      'no reply being written', () async {
    losesWaiting = true;
    Future<PrimarySwitchResult> there({bool force = false}) =>
        switcher().useLibreChat(libreChatAccount.id, force: force);
    Future<PrimarySwitchResult> back({bool force = false}) =>
        switcher().useOpenWebUi('owui', force: force);
    for (final change in [there, back]) {
      check(await change()).equals(PrimarySwitchResult.blockedByActiveReply);
      check(await change(force: true)).equals(PrimarySwitchResult.done);
    }
  });

  test('a reply being written blocks the switch until forced', () async {
    replying = true;
    check(
      await switcher().useLibreChat(libreChatAccount.id),
    ).equals(PrimarySwitchResult.blockedByActiveReply);
    check(storage.isOpenWebUiParked).isFalse();
    check(callsEnded).equals(0);
    check(
      await switcher().useLibreChat(libreChatAccount.id, force: true),
    ).equals(PrimarySwitchResult.done);
    check(callsEnded).equals(1);
    check(await switcher().useOpenWebUi('owui', force: true))
        .equals(PrimarySwitchResult.done);
    check(callsEnded).equals(2);
  });

  test('signing in to another LibreChat account while one is in charge '
      'still asks before stopping a reply', () async {
    await switcher().useLibreChat(libreChatAccount.id);
    final other = await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(
          server: server,
          session: const LibreChatSession(
            accessToken: 'b',
            user: LibreChatUser(id: 'lc-other', name: 'Other'),
          ),
          activate: false,
        );
    // Saved, but the account in charge has not changed under the guard.
    check(container.read(primaryAccountProvider)).equals(
      PrimaryAccountRef(PrimaryAccountKind.libreChat, libreChatAccount.id),
    );
    replying = true;
    check(
      await switcher().useLibreChat(other.id),
    ).equals(PrimarySwitchResult.blockedByActiveReply);
    check(
      container.read(activeLibreChatAccountProvider)?.id,
    ).equals(libreChatAccount.id);
  });

  test('a switch cut short is finished at the next start', () async {
    // Crashed after parking, before LibreChat took over.
    await PrimarySwitchIntent(
      from: const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'owui'),
      to: PrimaryAccountRef(PrimaryAccountKind.libreChat, libreChatAccount.id),
    ).write();
    await storage.parkActiveServer(fromServerId: 'owui');

    await switcher().recoverAtStart();
    check(container.read(preferredBackendProvider)).equals(
      PreferredBackend.libreChat,
    );
    check(PrimarySwitchIntent.read()).isNull();
  });

  test('leaving an account being added: a step superseded while it is parked '
      'takes it back up, and another account active by then stays', () async {
    final other = LibreChatAccount.forUser(
      server,
      const LibreChatUser(id: 'lc-other', name: 'Kit'),
    );
    await switcher().useLibreChat(libreChatAccount.id);
    await container
        .read(libreChatRegistryProvider.notifier)
        .save(other, activate: false);
    await storage.switchActiveServer(toServerId: 'owui');

    var current = true;
    auth.duringPark = () async => current = false;
    await check(
      switcher().useLibreChat(
        other.id,
        leaving: 'owui',
        stillCurrent: () => current,
      ),
    ).throws<AccountChangeSuperseded>();
    check(await storage.getEffectiveActiveServerId()).equals('owui');
    check(container.read(activeLibreChatAccountProvider)?.id)
        .equals(libreChatAccount.id);

    auth.duringPark = null;
    check(
      await switcher().useLibreChat(other.id, leaving: 'gone'),
    ).equals(PrimarySwitchResult.done);
    check(await storage.getEffectiveActiveServerId()).equals('owui');
    check(container.read(activeLibreChatAccountProvider)?.id).equals(other.id);
  });

  /// Every write [fails] says so of does not reach disk.
  void failWrites(bool Function(String key, Object? value) fails) =>
      PreferencesStore.debugOverride(
        PreferencesStore.instance,
        writeInterceptor: (store, key, value) async =>
            fails(key, value) ? false : null,
      );

  for (final (backend, intentStays) in [
    (PreferredBackend.owui, false),
    (PreferredBackend.direct, false),
    (PreferredBackend.owui, true),
  ]) {
    test('a switch whose backend does not reach disk goes back to who had the '
        'chats, with ${backend.name} preferred'
        '${intentStays ? ', also when its intent stays there' : ''}', () async {
      await switcher().chooseBackend(backend);
      failWrites(
        (key, value) =>
            key == PreferenceKeys.preferredBackend &&
                value == PreferredBackend.libreChat.name ||
            intentStays &&
                key == PreferenceKeys.primarySwitchIntent &&
                value == null,
      );

      await check(
        switcher().useLibreChat(libreChatAccount.id),
      ).throws<StateError>();
      check(await storage.getEffectiveActiveServerId()).equals('owui');
      check(await storage.getAuthTokenStrict()).equals('owui-token');
      check(container.read(preferredBackendProvider)).equals(backend);
      check(PreferencesStore.getString(PreferenceKeys.preferredBackend))
          .equals(backend.name);
      check(PrimarySwitchIntent.read() == null).equals(!intentStays);
    });
  }

  test('a backend picked while a switch runs has the chats, one picked before '
      'it does not', () async {
    late Future<bool> direct;
    // Not awaited there: it waits for the switch that is parking.
    auth.duringPark = () async {
      direct = switcher().chooseBackend(PreferredBackend.direct);
    };
    await switcher().useLibreChat(libreChatAccount.id);
    check(await direct).isTrue();
    check(container.read(preferredBackendProvider))
        .equals(PreferredBackend.direct);

    final hermes = switcher().chooseBackend(PreferredBackend.hermes);
    final back = switcher().useLibreChat(libreChatAccount.id);
    check(await hermes).isTrue();
    await back;
    check(container.read(preferredBackendProvider))
        .equals(PreferredBackend.libreChat);
  });

  test('the last Direct connection gone chooses nothing once a switch asked '
      'for before it took the chats', () async {
    await switcher().chooseBackend(PreferredBackend.direct);
    final toLibreChat = switcher().useLibreChat(libreChatAccount.id);
    final gone = switcher().chooseBackend(
      PreferredBackend.unset,
      from: PreferredBackend.direct,
    );
    await toLibreChat;
    check(await gone).isFalse();
    check(container.read(preferredBackendProvider))
        .equals(PreferredBackend.libreChat);
  });

  test('a sign-in to Open WebUI has the chats, unless Direct has them or its '
      'account was left', () async {
    await switcher().chooseBackend(PreferredBackend.hermes);
    await switcher().openWebUiSignedIn('owui');
    check(container.read(preferredBackendProvider))
        .equals(PreferredBackend.owui);

    await switcher().chooseBackend(PreferredBackend.direct);
    await switcher().openWebUiSignedIn('owui');
    check(container.read(preferredBackendProvider))
        .equals(PreferredBackend.direct);

    await switcher().useLibreChat(libreChatAccount.id);
    await switcher().openWebUiSignedIn('owui');
    check(container.read(preferredBackendProvider))
        .equals(PreferredBackend.libreChat);
  });

  group('a reply whose server never answers its stop', () {
    const limit = Duration(seconds: 3);

    /// How long [wait] takes, with such a reply stopped before it.
    Duration timeOf(FakeAsync async, Future<void> Function() wait) {
      final before = async.elapsed;
      Duration? took;
      wait().then((_) => took = async.elapsed - before);
      while (took == null && async.elapsed - before < limit * 4) {
        async.elapse(const Duration(milliseconds: 100));
      }
      return took!;
    }

    test('is waited for by one leave, and by none after it', () {
      fakeAsync((async) {
        final stops = container.read(replyStopsProvider)
          ..add(Completer<void>().future);
        check(timeOf(async, stops.answered)).equals(limit);
        check(timeOf(async, stops.answered)).isLessThan(limit);
      });
    });

    test('holds one leave up for the limit once, however often it is asked '
        'for', () {
      fakeAsync((async) {
        final stops = container.read(replyStopsProvider);
        Future<void> step() {
          stops.add(Completer<void>().future);
          return stops.answered();
        }

        Future<void> leave() => stops.inOneLeave(() async {
          await step();
          await stops.inOneLeave(step);
        });
        check(timeOf(async, leave)).equals(limit);
        check(timeOf(async, leave)).equals(limit);
      });
    });
  });

  for (final toLibreChat in [true, false]) {
    test('a switch to ${toLibreChat ? 'LibreChat' : 'Open WebUI'} overtaken '
        'while replies are stopped changes nothing', () async {
      if (!toLibreChat) await switcher().useLibreChat(libreChatAccount.id);
      final before = container.read(primaryAccountProvider);
      final stop = Completer<void>();
      container.read(replyStopsProvider).add(stop.future);
      var current = true;
      onStop = () {
        current = false;
        stop.complete();
      };

      await check(
        toLibreChat
            ? switcher().useLibreChat(
                libreChatAccount.id,
                force: true,
                stillFrom: () => current,
              )
            : switcher().useOpenWebUi(
                'owui',
                force: true,
                stillFrom: () => current,
              ),
      ).throws<AccountChangeSuperseded>();
      check(container.read(primaryAccountProvider)).equals(before);
      check(accounts.switches).isEmpty();
      check(storage.isOpenWebUiParked).equals(!toLibreChat);
      check(PrimarySwitchIntent.read()).isNull();
    });
  }

  test('storage that never says which account is active holds up no later '
      'change', () {
    fakeAsync((async) {
      final stuck = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith(
            (ref) => Completer<ServerConfig?>().future,
          ),
        ],
      );
      final switcher = stuck.read(primaryAccountSwitcherProvider);
      final done = <PreferredBackend>[];
      for (final backend in [PreferredBackend.direct, PreferredBackend.hermes]) {
        switcher.chooseBackend(backend).then((_) => done.add(backend));
      }
      async.elapse(const Duration(seconds: 20));
      check(done)
          .deepEquals([PreferredBackend.direct, PreferredBackend.hermes]);
      check(stuck.read(accountChangeUnderWayProvider)).isFalse();
      stuck.dispose();
      async.flushTimers();
    });
  });

  for (final (outcome, setUpAgain) in [
    ('is refused at its turn, a reply having begun', true),
    ('fails', true),
    ('is done', false),
  ]) {
    test('a sign-out that $outcome '
        '${setUpAgain ? 'has push set up again' : 'leaves push off'}',
        () async {
      await PreferencesStore.put(PreferenceKeys.pushEnabled, true);
      push.onRelease = () {
        replying = outcome.startsWith('is refused');
        accounts.failSignOut = outcome == 'fails';
      };
      await switcher()
          .signOutOfOpenWebUi('owui')
          .then<void>((_) {}, onError: (Object _) {});
      await pumpEventQueue();
      check(push.calls).deepEquals([
        'release owui',
        if (setUpAgain) 'set up owui:owui',
      ]);
    });
  }

  test('a switch that is overtaken or fails before it began stops no reply '
      'and no call', () async {
    var current = true;
    failWrites((key, value) {
      if (key == PreferenceKeys.primarySwitchIntent) current = false;
      return false;
    });
    await check(
      switcher().useLibreChat(
        libreChatAccount.id,
        force: true,
        stillCurrent: () => current,
      ),
    ).throws<AccountChangeSuperseded>();
    check((repliesStopped, callsEnded)).equals((0, 0));

    failWrites((_, _) => false);
    await switcher().useLibreChat(libreChatAccount.id);
    check((repliesStopped, callsEnded)).equals((1, 1));

    var intents = 0;
    failWrites(
      (key, _) => key == PreferenceKeys.primarySwitchIntent && intents++ == 0,
    );
    await check(
      switcher().useOpenWebUi('owui', force: true),
    ).throws<StateError>();
    check((repliesStopped, callsEnded)).equals((1, 1));
  });

  /// Takes [accountId] into use, as a sign-in to it begins.
  Future<void> use(String accountId) async {
    await storage.switchActiveServer(
      fromServerId: await storage.getEffectiveActiveServerId(),
      toServerId: accountId,
    );
    container
      ..invalidate(serverConfigsProvider)
      ..invalidate(activeServerProvider);
    await container.read(activeServerProvider.future);
  }

  /// Takes [accountId] into use for a sign-in to it, as the sign-in page does.
  Future<void> selectToSignIn(String accountId) async {
    await switcher().selectUnauthenticatedOpenWebUi(
      ServerConfig(
        id: accountId,
        name: accountId,
        url: 'https://$accountId.example.com',
      ),
      canCommit: () => true,
    );
    await container.read(activeServerProvider.future);
  }

  /// Saves account [id], which nobody is known to have signed in to: one
  /// carried over from before accounts existed, its session gone since.
  Future<void> saveOldAccount(String id) async => storage.saveServerConfigs([
    ...await storage.getServerConfigsStrict(),
    ServerConfig(id: id, name: id, url: 'https://$id.example.com'),
  ]);

  /// An account added from LibreChat, in use, with no sign-in yet.
  Future<void> addFromLibreChat() async {
    await switcher().useLibreChat(libreChatAccount.id);
    container
        .read(accountAdditionOriginProvider.notifier)
        .begin(container.read(primaryAccountProvider));
    await selectToSignIn('added');
  }

  test('an addition begun from Open WebUI is over once it was left', () async {
    final addition = container.read(accountAdditionOriginProvider.notifier)
      ..begin(const PrimaryAccountRef.openWebUi('owui'));
    accounts.leaves = false;
    check(await switcher().abandonPendingSignIn()).isFalse();
    check(container.read(accountAdditionOriginProvider)).isNotNull();

    // Still going on from the account in use, the sign-in pages would stay.
    accounts.leaves = true;
    check(await switcher().abandonPendingSignIn()).isTrue();
    check(container.read(accountAdditionOriginProvider)).isNull();

    // One begun meanwhile is not it.
    addition.begin(const PrimaryAccountRef.openWebUi('owui'));
    final leaving = switcher().abandonPendingSignIn();
    addition.begin(const PrimaryAccountRef.openWebUi('owui'));
    check(await leaving).isFalse();
    check(container.read(accountAdditionOriginProvider)).isNotNull();
  });

  test('an addition begun from LibreChat is left for it, and its account '
      'goes', () async {
    await addFromLibreChat();
    check(await container.read(pendingSignInAbandonableProvider.future))
        .isTrue();

    check(await switcher().abandonPendingSignIn()).isTrue();

    check(accounts.signOuts).deepEquals(['added']);
    check(await storage.getEffectiveActiveServerId()).isNull();
    check(container.read(accountAdditionOriginProvider)).isNull();
    check(container.read(primaryAccountProvider)).equals(
      PrimaryAccountRef(PrimaryAccountKind.libreChat, libreChatAccount.id),
    );
  });

  test('an addition begun from LibreChat is left for the LibreChat account '
      'that has the chats by then', () async {
    final other = LibreChatAccount.forUser(
      server,
      const LibreChatUser(id: 'lc-other', name: 'Kit'),
    );
    PrimaryAccountRef inCharge() => container.read(primaryAccountProvider);
    // Before Cancel, and just ahead of it.
    for (final waits in [true, false]) {
      await addFromLibreChat();
      await container
          .read(libreChatRegistryProvider.notifier)
          .save(other, activate: false);
      final switching = switcher().useLibreChat(other.id, force: true);
      if (waits) {
        await switching;
        check(await container.read(pendingSignInAbandonableProvider.future))
            .isTrue();
      }
      check(await switcher().abandonPendingSignIn()).isTrue();
      await switching;

      check(accounts.signOuts).deepEquals(['added']);
      check(accounts.switches).isEmpty();
      check(await storage.getEffectiveActiveServerId()).isNull();
      check(inCharge()).equals(PrimaryAccountRef.libreChat(other.id));
      accounts.signOuts.clear();
    }
  });

  test('Cancel can be pressed again when it could not be read whether the '
      'account signed in', () async {
    await addFromLibreChat();
    auth.duringPark = () async => storage.locked = true;
    await check(switcher().abandonPendingSignIn()).throws<StateError>();
    check(accounts.signOuts).isEmpty();
    check(container.read(accountAdditionOriginProvider)).isNotNull();
    check(await container.read(pendingSignInAbandonableProvider.future))
        .isTrue();

    auth.duringPark = null;
    check(await switcher().abandonPendingSignIn()).isTrue();
    check(accounts.signOuts).deepEquals(['added']);
    check(container.read(primaryAccountProvider))
        .equals(PrimaryAccountRef.libreChat(libreChatAccount.id));
  });

  test('a saved account picked while another is added is not dropped by '
      'Cancel', () async {
    await addFromLibreChat();
    await saveOldAccount('old');
    // A notification of it, say, takes it into use beside LibreChat.
    await use('old');
    for (final signsInToIt in [false, true]) {
      if (signsInToIt) await selectToSignIn('old');
      check(await container.read(pendingSignInAbandonableProvider.future))
          .isFalse();
      check(await switcher().abandonPendingSignIn()).isFalse();
      check(accounts.signOuts).isEmpty();
      check(await storage.getEffectiveActiveServerId()).equals('old');
    }
  });

  test('Cancel that failed goes on for an account that has signed in since, '
      'and keeps it', () async {
    await addFromLibreChat();
    auth.duringPark = () async {
      await storage.saveAuthToken('added-token');
      storage.locked = true;
    };
    await check(switcher().abandonPendingSignIn()).throws<StateError>();
    // Read again, as the real park has them.
    container.invalidate(activeServerProvider);
    await container.read(activeServerProvider.future);
    check(await container.read(pendingSignInAbandonableProvider.future))
        .isTrue();

    auth.duringPark = null;
    check(await switcher().abandonPendingSignIn()).isTrue();
    check(accounts.signOuts).isEmpty();
    check(await storage.vaultedServerIds()).contains('added');
    check(container.read(accountAdditionOriginProvider)).isNull();
    check(await container.read(pendingSignInAbandonableProvider.future))
        .isFalse();
    check(container.read(primaryAccountProvider))
        .equals(PrimaryAccountRef.libreChat(libreChatAccount.id));
  });

  test('an account that signed in is not dropped with the addition', () async {
    await addFromLibreChat();
    // It signs in just as Cancel puts it away.
    auth.duringPark = () => storage.saveAuthToken('added-token');
    check(await switcher().abandonPendingSignIn()).isTrue();
    check(accounts.signOuts).isEmpty();
    check(await storage.vaultedServerIds()).contains('added');
    check(container.read(primaryAccountProvider).kind)
        .equals(PrimaryAccountKind.libreChat);

    // Or before.
    auth.duringPark = null;
    await use('added');
    container
        .read(accountAdditionOriginProvider.notifier)
        .begin(PrimaryAccountRef.libreChat(libreChatAccount.id));
    check(await container.read(pendingSignInAbandonableProvider.future))
        .isFalse();
    check(await switcher().abandonPendingSignIn()).isFalse();
    check(await storage.getEffectiveActiveServerId()).equals('added');
    check(accounts.signOuts).isEmpty();
  });

  test('Cancel that failed after the account was put away goes on when asked '
      'again', () async {
    await addFromLibreChat();
    Future<PrimarySwitchResult?> cancel() => switcher().cancelAddition(
      'added',
      backTo: libreChatAccount.id,
      stillAdding: () => true,
    );

    auth.failsOnceParked = true;
    accounts.failSignOut = true;
    await check(cancel()).throws<StateError>();
    check(accounts.signOuts).isEmpty();

    accounts.failSignOut = false;
    check(await cancel()).equals(PrimarySwitchResult.done);
    check(accounts.signOuts).deepEquals(['added']);
    check(container.read(primaryAccountProvider)).equals(
      PrimaryAccountRef(PrimaryAccountKind.libreChat, libreChatAccount.id),
    );
  });

  test('a switch that can neither be made nor undone is finished at the next '
      'start', () async {
    var failing = true;
    failWrites(
      (key, _) => failing && key == PreferenceKeys.preferredBackend,
    );
    accounts.failSwitches = true;

    await check(
      switcher().useLibreChat(libreChatAccount.id),
    ).throws<StateError>();
    // Left for the next start, which would otherwise read Open WebUI as the
    // backend in charge and take it back.
    check(PrimarySwitchIntent.read()).isNotNull();

    failing = accounts.failSwitches = false;
    await switcher().recoverAtStart();
    check(
      PreferencesStore.getString(PreferenceKeys.preferredBackend),
    ).equals(PreferredBackend.libreChat.name);
    check(storage.isOpenWebUiParked).isTrue();
    check(PrimarySwitchIntent.read()).isNull();
  });

  test('a park cut short before the account was cleared is finished at the '
      'next start', () async {
    await PrimarySwitchIntent(
      from: const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'owui'),
      to: PrimaryAccountRef(PrimaryAccountKind.libreChat, libreChatAccount.id),
    ).write();
    // Crashed after the park had filed the session away and set the flag,
    // before it cleared the account's id, which still wins over the park.
    await storage.parkActiveServer(fromServerId: 'owui');
    await PreferencesStore.putChecked(PreferenceKeys.activeServerId, 'owui');
    storage.clearCache();
    check(await storage.getEffectiveActiveServerId()).equals('owui');
    check(await storage.getAuthTokenStrict()).isNull();

    await switcher().recoverAtStart();
    check(await storage.getEffectiveActiveServerId()).isNull();
    check(PrimarySwitchIntent.read()).isNull();

    // Nothing was lost on the way: going back takes the session up again.
    await switcher().useOpenWebUi('owui');
    check(await storage.getAuthTokenStrict()).equals('owui-token');
  });

  test('a cut-short switch to a gone Open WebUI account is undone', () async {
    await switcher().useLibreChat(libreChatAccount.id);
    await PrimarySwitchIntent(
      from: PrimaryAccountRef(
        PrimaryAccountKind.libreChat,
        libreChatAccount.id,
      ),
      to: const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'removed'),
    ).write();

    await switcher().recoverAtStart();
    check(accounts.switches).isEmpty();
    check(container.read(preferredBackendProvider)).equals(
      PreferredBackend.libreChat,
    );
    check(PrimarySwitchIntent.read()).isNull();
  });

  test('a parked Open WebUI with nothing in charge is taken back', () async {
    await storage.parkActiveServer(fromServerId: 'owui');
    await container.read(libreChatRegistryProvider.notifier).setActive(null);

    await switcher().recoverAtStart();
    check(storage.isOpenWebUiParked).isFalse();
    check(accounts.switches).deepEquals(['owui']);
    check(container.read(preferredBackendProvider)).equals(
      PreferredBackend.owui,
    );
  });

  test('an account signed out of while Open WebUI parks is not switched to',
      () async {
    auth.duringPark = () => container
        .read(libreChatRegistryProvider.notifier)
        .remove(libreChatAccount.id);

    final result = await switcher().useLibreChat(libreChatAccount.id);

    check(result).equals(PrimarySwitchResult.unknownAccount);
    // Open WebUI is back in charge, with its session.
    check(storage.isOpenWebUiParked).isFalse();
    check(await storage.getAuthTokenStrict()).equals('owui-token');
    check(container.read(preferredBackendProvider)).equals(
      PreferredBackend.owui,
    );
    check(PrimarySwitchIntent.read()).isNull();
  });

  test('a sign-out hands the tab over only if no switch took it meanwhile',
      () async {
    await switcher().useLibreChat(libreChatAccount.id);
    await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(
          server: server,
          session: const LibreChatSession(
            accessToken: 'b',
            user: LibreChatUser(id: 'lc-other', name: 'Other'),
          ),
          activate: false,
        );
    // Open WebUI is asked for, and waits on its saved servers.
    final gate = storage.strictGate = Completer<void>();
    final toOpenWebUi = switcher().useOpenWebUi('owui');
    await storage.reading.future;

    final handingOver = switcher().signOutOfLibreChat(libreChatAccount.id);
    await pumpEventQueue();
    gate.complete();
    await toOpenWebUi;

    check(await handingOver).isFalse();
    check(container.read(primaryAccountProvider)).equals(
      const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'owui'),
    );
  });

  test('a sign-out hands the tab to the next account when the one it picked '
      'is gone by its turn', () async {
    await switcher().useLibreChat(libreChatAccount.id);
    final other = await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(
          server: server,
          session: const LibreChatSession(
            accessToken: 'b',
            user: LibreChatUser(id: 'lc-other', name: 'Other'),
          ),
          activate: false,
        );
    // A switch to an account that is not there holds the queue meanwhile.
    final gate = storage.strictGate = Completer<void>();
    final missing = switcher().useOpenWebUi('missing');
    await storage.reading.future;

    final handingOver = switcher().signOutOfLibreChat(libreChatAccount.id);
    await pumpEventQueue();
    // The other LibreChat account goes before the handover's turn.
    await container.read(libreChatRegistryProvider.notifier).remove(other.id);
    gate.complete();
    check(await missing).equals(PrimarySwitchResult.unknownAccount);

    check(await handingOver).isTrue();
    check(container.read(primaryAccountProvider)).equals(
      const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'owui'),
    );
  });

  group('the app ended while an account was added, and is started again:', () {
    /// Adds `added` as the sign-in page does, and ends there.
    Future<void> endsAdding() async {
      await storage.selectUnauthenticatedServerConfig(
        const ServerConfig(
          id: 'added',
          name: 'added',
          url: 'https://added.example.com',
        ),
        publish: auth.signsIn,
      );
      check(await storage.getEffectiveActiveServerId()).equals('added');
    }

    Future<void> startsAgain() async {
      check(container.read(primaryBootRecoveryPendingProvider)).isTrue();
      await container.read(primaryBootRecoveryProvider.future);
      check(container.read(primaryBootRecoveryPendingProvider)).isFalse();
    }

    Future<List<String>> saved() async => [
      for (final config in await storage.getServerConfigsStrict()) config.id,
    ];

    for (final backend in [PreferredBackend.owui, PreferredBackend.hermes]) {
      test('the one signed in before is in use, with ${backend.name} '
          'preferred', () async {
        await container.read(preferredBackendProvider.notifier).set(backend);
        await endsAdding();
        await startsAgain();
        check(await storage.getEffectiveActiveServerId()).equals('owui');
        check(await storage.getAuthTokenStrict()).equals('owui-token');
        check(await saved()).deepEquals(['owui']);
        check(container.read(preferredBackendProvider)).equals(backend);
      });
    }

    test('LibreChat keeps the chats, and Open WebUI is put away again',
        () async {
      await switcher().useLibreChat(libreChatAccount.id);
      await endsAdding();
      await startsAgain();
      check(container.read(primaryAccountProvider)).equals(
        PrimaryAccountRef(PrimaryAccountKind.libreChat, libreChatAccount.id),
      );
      check(storage.isOpenWebUiParked).isTrue();
      check(await saved()).deepEquals(['owui']);
      await switcher().useOpenWebUi('owui');
      check(await storage.getAuthTokenStrict()).equals('owui-token');
    });

    test('its sign-in goes on where nobody else is signed in', () async {
      await storage.deleteAuthToken();
      await endsAdding();
      await container.read(primaryBootRecoveryProvider.future);
      check(await storage.getEffectiveActiveServerId()).equals('added');
    });

    test('one that signed in meanwhile stays', () async {
      await endsAdding();
      await storage.saveAuthToken('added-token');
      await startsAgain();
      check(await storage.getEffectiveActiveServerId()).equals('added');
      check(await storage.getAuthTokenStrict()).equals('added-token');
    });

    test('one added since stays, where the start was not looked at before', () async {
      // As in the demo, which an account is added from.
      final added = await switcher().selectUnauthenticatedOpenWebUi(
        const ServerConfig(
          id: 'added',
          name: 'added',
          url: 'https://added.example.com',
        ),
      );
      check(added).isTrue();
      check(container.read(authStateManagerProvider).value!.isAuthenticated)
          .isFalse();
      await startsAgain();
      check(await storage.getEffectiveActiveServerId()).equals('added');
      check(await storage.vaultedServerIds()).contains('owui');
    });

    test('one that was used before stays, though it is signed out', () async {
      await endsAdding();
      await container
          .read(openWebUiAccountSummariesProvider.notifier)
          .touch('added');
      check(container.read(primaryBootRecoveryPendingProvider)).isFalse();
      await container.read(primaryBootRecoveryProvider.future);
      check(await storage.getEffectiveActiveServerId()).equals('added');
    });
  });

  group('routing at startup', () {
    test('waits for a switch cut short to be finished', () async {
      await PrimarySwitchIntent(
        from: const PrimaryAccountRef(PrimaryAccountKind.openWebUi, 'owui'),
        to: PrimaryAccountRef(
          PrimaryAccountKind.libreChat,
          libreChatAccount.id,
        ),
      ).write();
      await storage.parkActiveServer(fromServerId: 'owui');

      check(container.read(primaryBootRecoveryPendingProvider)).isTrue();
      await container.read(primaryBootRecoveryProvider.future);
      check(container.read(primaryBootRecoveryPendingProvider)).isFalse();
      check(container.read(preferredBackendProvider)).equals(
        PreferredBackend.libreChat,
      );
      check(PrimarySwitchIntent.read()).isNull();
    });

    test('does not wait when nothing was left unsettled', () async {
      await container
          .read(openWebUiAccountSummariesProvider.notifier)
          .touch('owui');
      check(container.read(primaryBootRecoveryPendingProvider)).isFalse();
      // Nothing to finish, so nothing runs.
      check(container.read(primaryBootRecoveryProvider.exists)).isFalse();
    });

    test('goes on when the recovery fails', () async {
      await storage.parkActiveServer(fromServerId: 'owui');
      await container.read(libreChatRegistryProvider.notifier).setActive(null);
      accounts.failSwitches = true;

      check(container.read(primaryBootRecoveryPendingProvider)).isTrue();
      await container.read(primaryBootRecoveryProvider.future);
      check(container.read(primaryBootRecoveryPendingProvider)).isFalse();
    });
  });
}
