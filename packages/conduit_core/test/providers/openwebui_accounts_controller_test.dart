import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isChatStreamingProvider;
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show endAccountCallsProvider;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/openwebui_direct_connection.dart';
import 'package:conduit_core/features/direct_connections/providers/apple_pcc_providers.dart'
    show appleOnDeviceOfferedProvider;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/openwebui_session_tokens.dart';

final class _LastAccountStorage implements OptimizedStorageService {
  String? active = 'a';

  /// Once set, reading the active account fails with it.
  Object? readError;

  @override
  Future<String?> getEffectiveActiveServerId() async {
    if (readError case final error?) throw error;
    return active;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

/// Moves [_LastAccountStorage.active] as the real account changes would.
final class _LastAccountAuth extends AuthStateManager {
  _LastAccountAuth(this.storage, {this.duringSignOut, this.duringAbandon});

  final _LastAccountStorage storage;

  /// Runs while the sign-out waits on the server.
  final FutureOr<void> Function()? duringSignOut;

  /// Runs once an account left has been handed over, while auth settles.
  final FutureOr<void> Function()? duringAbandon;
  final switches = <String>[];
  final signedOut = <String>[];
  final abandoned = <String>[];

  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);

  @override
  Future<bool> signOutAccount(String accountId, {String? thenActivate}) async {
    signedOut.add(accountId);
    await duringSignOut?.call();
    if (storage.active == accountId) storage.active = thenActivate;
    return false;
  }

  @override
  Future<bool> abandonPendingAccount(
    String accountId, {
    required String? thenActivate,
  }) async {
    abandoned.add(accountId);
    // Storage refuses an account that is no longer the active one.
    if (storage.active != accountId) return false;
    storage.active = thenActivate;
    await duringAbandon?.call();
    return true;
  }

  @override
  Future<bool> switchToAccount(String accountId) async {
    switches.add(accountId);
    storage.active = accountId;
    return true;
  }
}

/// Signs in when told to, and records the accounts it folds sign-ins into.
final class _SigningInAuth extends AuthStateManager {
  final merges = <(String, String)>[];

  /// What a merge does: fold, or fail and put the session back. It fails a
  /// few times at most, so merging without end shows as a count, not a hang.
  bool mergeFails = false;

  /// Holds a merge, once recorded, until completed.
  Completer<void>? mergeHeld;

  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);

  void signIn(String token, User user) => state = AsyncData(
    AuthState(status: AuthStatus.authenticated, token: token, user: user),
  );

  @override
  Future<bool> mergeActiveAccountInto(
    String targetAccountId, {
    required String expectedSourceAccountId,
    String? expectedToken,
  }) async {
    merges.add((targetAccountId, expectedSourceAccountId));
    await mergeHeld?.future;
    if (!mergeFails || merges.length > 3) return true;
    // Storage refused; the session is put back, and published again.
    final current = state.requireValue;
    state = const AsyncData(AuthState(status: AuthStatus.loading));
    state = AsyncData(current);
    return false;
  }
}

/// Serves the registry once [release] completes.
final class _HeldRegistryStorage implements OptimizedStorageService {
  _HeldRegistryStorage(this.registry);

  final OpenWebUiRegistry registry;
  final Completer<void> release = Completer<void>();

  @override
  Future<OpenWebUiRegistry> getOpenWebUiRegistryStrict() async {
    await release.future;
    return registry;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

final class _EmptyHermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

final class _UsableHermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://agent.example',
    apiKey: 'key',
  );
}

OpenWebUiAccountEntry _accountEntry(
  String id, {
  bool hasSession = true,
  OpenWebUiAccountSummary? summary,
}) => OpenWebUiAccountEntry(
  account: OpenWebUiAccount(id: id, serverId: 'server'),
  server: OpenWebUiServer(
    id: 'server',
    name: 'Chat',
    endpoints: [
      OpenWebUiEndpoint(id: 'endpoint', url: 'https://chat.example'),
    ],
  ),
  summary: summary ?? const OpenWebUiAccountSummary(),
  isActive: false,
  hasSession: hasSession,
);

/// The device's own Direct profiles, once [direct] resolves.
final class _DeviceProfiles extends DirectConnectionProfilesController {
  _DeviceProfiles(this.direct);

  final Future<List<DirectConnectionProfile>> Function() direct;

  @override
  Future<List<DirectConnectionProfile>> build() => direct();
}

/// Direct profiles the signed-in account's server stores.
final class _ServerStoredProfiles extends OpenWebUiDirectConnectionsController {
  _ServerStoredProfiles(this.profiles);

  final List<DirectConnectionProfile> profiles;

  @override
  Future<OpenWebUiDirectConnectionsSnapshot?> build() async =>
      OpenWebUiDirectConnectionsSnapshot(
        serverId: 'server',
        accountId: 'user',
        records: [
          for (final (index, profile) in profiles.indexed)
            OpenWebUiDirectConnectionRecord(
              index: index,
              profile: profile,
              revision: 'r$index',
              contentRevision: 'c$index',
              rawConfig: const {},
              authType: 'bearer',
              compatibility: OpenWebUiDirectConnectionCompatibility.compatible,
            ),
        ],
        ui: const {},
        documentRevision: 'd',
      );
}

/// Signs out of the only account, with Direct profiles still loading
/// synchronously and the device's own resolving to [direct] once awaited.
/// [serverStored] come from the account's server; [appleOnDevice] offers
/// Apple's on-device model.
Future<PreferredBackend> _signOutOfLastAccount(
  Future<List<DirectConnectionProfile>> Function() direct, {
  _LastAccountStorage? storage,
  bool hermesUsable = false,
  PreferredBackend? preferred,
  FutureOr<void> Function(ProviderContainer container)? duringSignOut,
  List<DirectConnectionProfile> serverStored = const [],
  bool appleOnDevice = false,
  void Function(ProviderContainer container)? onContainer,
}) async {
  final accountStorage = storage ?? _LastAccountStorage();
  late final ProviderContainer container;
  container = ProviderContainer(
    overrides: [
      optimizedStorageServiceProvider.overrideWithValue(accountStorage),
      authStateManagerProvider.overrideWith(
        () => _LastAccountAuth(
          accountStorage,
          duringSignOut: duringSignOut == null
              ? null
              : () => duringSignOut(container),
        ),
      ),
      hermesConfigProvider.overrideWith(
        hermesUsable ? _UsableHermes.new : _EmptyHermes.new,
      ),
      openWebUiAccountsProvider.overrideWith((ref) async => const []),
      accountChangeReplyGuardProvider.overrideWithValue(() => false),
      effectiveDirectConnectionProfilesProvider.overrideWithValue(
        const AsyncLoading(),
      ),
      directConnectionProfilesProvider.overrideWith(
        () => _DeviceProfiles(direct),
      ),
      openWebUiDirectConnectionsAvailableProvider.overrideWithValue(
        serverStored.isNotEmpty,
      ),
      openWebUiDirectConnectionsProvider.overrideWith(
        () => _ServerStoredProfiles(serverStored),
      ),
      applePccPlatformSupportedProvider.overrideWithValue(appleOnDevice),
      appleOnDeviceOfferedProvider.overrideWithValue(appleOnDevice),
    ],
  );
  addTearDown(container.dispose);
  onContainer?.call(container);

  if (preferred != null) {
    await container.read(preferredBackendProvider.notifier).set(preferred);
  }
  await container.read(openWebUiAccountsControllerProvider).signOut('a');
  return container.read(preferredBackendProvider);
}

/// The decisions the account controller makes before asking auth to act:
/// whether a reply may be cut off, which account takes over, and which
/// sign-ins may be abandoned.
void main() {
  late _Storage storage;
  late _RecordingAuth auth;
  var replyInProgress = false;
  var repliesStopped = 0;
  var callsEnded = 0;
  bool? callsLoseTheirChats;
  var activeId = 'a';
  var accounts = <OpenWebUiAccountEntry>[];

  final server = OpenWebUiServer(
    id: 's',
    name: 'Home',
    endpoints: [OpenWebUiEndpoint(id: 'e', url: 'https://chat.example')],
  );

  OpenWebUiAccountEntry entry(
    String id, {
    String? userId,
    bool hasSession = true,
    DateTime? lastUsedAt,
  }) => OpenWebUiAccountEntry(
    account: OpenWebUiAccount(id: id, serverId: 's', userId: userId ?? id),
    server: server,
    summary: OpenWebUiAccountSummary(lastUsedAt: lastUsedAt),
    isActive: id == activeId,
    hasSession: hasSession,
  );

  ProviderContainer container({bool keepFails = false}) {
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        authStateManagerProvider.overrideWith(() => auth),
        openWebUiAccountsProvider.overrideWith((ref) async => accounts),
        accountChangeReplyGuardProvider.overrideWithValue(
          () => replyInProgress,
        ),
        accountChangeStopRepliesProvider.overrideWithValue(
          () => repliesStopped++,
        ),
        endAccountCallsProvider.overrideWithValue((_, {deletes = false}) {
          callsEnded++;
          callsLoseTheirChats = deletes;
        }),
        if (keepFails)
          keepWaitingMessagesProvider.overrideWithValue(
            () => Future.error(StateError('the disk is full')),
          ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    storage = _Storage();
    auth = _RecordingAuth();
    replyInProgress = false;
    repliesStopped = 0;
    callsEnded = 0;
    callsLoseTheirChats = null;
    activeId = 'a';
    accounts = [];
    when(
      () => storage.getEffectiveActiveServerId(),
    ).thenAnswer((_) async => activeId);
  });

  tearDown(PreferencesStore.debugReset);

  test('a call ends before the server hears that its account is left, and not '
      'while the user is still asked, nor for another account', () async {
    final endedBefore = <bool>[];
    auth.onLeave = () {
      endedBefore.add(callsEnded > 0);
      callsEnded = 0;
    };
    accounts = [entry('a'), entry('b')];
    final controller = container().read(openWebUiAccountsControllerProvider);

    await controller.signOut('b');
    check(endedBefore).deepEquals([false]);

    replyInProgress = true;
    await controller.signOut('a');
    await controller.switchTo('b');
    check(callsEnded).equals(0);

    await controller.switchTo('b', force: true);
    check(callsLoseTheirChats).equals(false);
    await controller.signOut('a', force: true);
    check(callsLoseTheirChats).equals(true);
    check(endedBefore).deepEquals([false, true, true]);
  });

  group('switching', () {
    test('will not cut off a reply unless told to', () async {
      replyInProgress = true;
      final controller = container().read(openWebUiAccountsControllerProvider);

      check(await controller.switchTo('b'))
          .equals(OpenWebUiAccountChangeResult.blockedByActiveReply);
      check(auth.switchedTo).isEmpty();

      check(await controller.switchTo('b', force: true))
          .equals(OpenWebUiAccountChangeResult.done);
      check(repliesStopped).equals(1);
      check(auth.switchedTo).deepEquals(['b']);
    });

    test('leaves all as it is when what waits there cannot be kept', () async {
      replyInProgress = true;
      final controller = container(
        keepFails: true,
      ).read(openWebUiAccountsControllerProvider);

      await check(controller.switchTo('b', force: true)).throws<StateError>();
      check((repliesStopped, callsEnded)).equals((0, 0));
      check(auth.switchedTo).isEmpty();
    });

    test('reports an account that needs a sign-in', () async {
      auth.signedInAfterSwitch = false;
      final controller = container().read(openWebUiAccountsControllerProvider);

      check(await controller.switchTo('b'))
          .equals(OpenWebUiAccountChangeResult.needsSignIn);
    });

    test('does nothing for the account already active', () async {
      final controller = container().read(openWebUiAccountsControllerProvider);

      check(await controller.switchTo('a'))
          .equals(OpenWebUiAccountChangeResult.alreadyActive);
      check(auth.switchedTo).isEmpty();
    });
  });

  group('signing out of the active account', () {
    test('hands over to the most recent account still signed in', () async {
      accounts = [
        entry('a'),
        entry('older', lastUsedAt: DateTime(2026, 1, 1)),
        entry('signed-out', hasSession: false, lastUsedAt: DateTime(2026, 9)),
        entry('newer', lastUsedAt: DateTime(2026, 6, 1)),
      ];
      final controller = container().read(openWebUiAccountsControllerProvider);

      await controller.signOut('a');

      check(auth.signedOut).deepEquals([('a', 'newer')]);
    });

    test('of an inactive account touches nothing else', () async {
      accounts = [entry('a'), entry('b')];
      replyInProgress = true;
      final controller = container().read(openWebUiAccountsControllerProvider);

      check(await controller.signOut('b'))
          .equals(OpenWebUiAccountChangeResult.done);
      // A takes over only if a sign-in makes B active meanwhile.
      check(auth.signedOut).deepEquals([('b', 'a')]);
      check(repliesStopped).equals(0);
    });
  });

  group('abandoning a sign-in', () {
    test('drops an added account that never signed in', () async {
      accounts = [
        entry('a', hasSession: false).withUser(null),
        entry('b', lastUsedAt: DateTime(2026, 9)),
      ];
      final container_ = container();
      container_.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('b'));
      container_.read(addedAccountProvider.notifier).set('a');

      check(await container_.read(pendingSignInAbandonableProvider.future))
          .isTrue();
      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isTrue();
      check(auth.abandoned).deepEquals([('a', 'b')]);
      check(auth.signedOut).isEmpty();
    });

    test('leaves an account carried over without a known user alone',
        () async {
      // Migrated from before accounts existed, with no owner on record: it
      // looks like an unfinished addition, but none is in progress.
      accounts = [
        entry('a', hasSession: false).withUser(null),
        entry('b', lastUsedAt: DateTime(2026, 9)),
      ];
      final container_ = container();

      check(await container_.read(pendingSignInAbandonableProvider.future))
          .isFalse();
      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isFalse();
      check(auth.abandoned).isEmpty();
    });

    test('leaves the account the addition began from alone', () async {
      // Carried over without a known user and signed out, beside a Direct or
      // Hermes backend: it is active as adding begins, before any new
      // account is.
      accounts = [
        entry('a', hasSession: false).withUser(null),
        entry('b', lastUsedAt: DateTime(2026, 9)),
      ];
      final container_ = container();
      container_.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('a'));

      check(await container_.read(pendingSignInAbandonableProvider.future))
          .isFalse();
      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isFalse();
      check(auth.abandoned).isEmpty();
    });

    test('leaves a saved account picked meanwhile alone', () async {
      // Carried over without a known user, and signed out since.
      accounts = [
        entry('a', hasSession: false).withUser(null),
        entry('b', lastUsedAt: DateTime(2026, 9)),
        entry('added', hasSession: false).withUser(null),
      ];
      final container_ = container();
      container_.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('b'));
      container_.read(addedAccountProvider.notifier).set('added');

      check(await container_.read(pendingSignInAbandonableProvider.future))
          .isFalse();
      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isFalse();
      check(auth.abandoned).isEmpty();
    });

    test('keeps an added account whose sign-in finishes meanwhile', () async {
      accounts = [
        entry('a', hasSession: false).withUser(null),
        entry('b', lastUsedAt: DateTime(2026, 9)),
      ];
      var reads = 0;
      // The sign-in lands once the account has been found still pending.
      when(() => storage.getEffectiveActiveServerId()).thenAnswer((_) async {
        if (++reads == 2) auth.signIn();
        return activeId;
      });
      final container_ = container();
      container_.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('b'));
      container_.read(addedAccountProvider.notifier).set('a');
      await container_.read(authStateManagerProvider.future);

      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isFalse();
      check(auth.abandoned).isEmpty();
    });

    test('keeps an added account a sign-in reaches as it is left', () async {
      accounts = [
        entry('a', hasSession: false).withUser(null),
        entry('b', lastUsedAt: DateTime(2026, 9)),
      ];
      // The sign-in lands after the last check; storage, removing the
      // account, sees its session and refuses.
      auth
        ..duringAbandon = auth.signIn
        ..abandonRefused = true;
      final container_ = container();
      container_.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('b'));
      container_.read(addedAccountProvider.notifier).set('a');
      await container_.read(authStateManagerProvider.future);

      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isFalse();
      check(auth.abandoned).deepEquals([('a', 'b')]);
      // Its session was not ended, and B was not made the account in use.
      check(auth.signedOut).isEmpty();
      check(
        container_.read(authStateManagerProvider).requireValue.isAuthenticated,
      ).isTrue();
      check(container_.read(openWebUiAccountSummariesProvider)).isEmpty();
    });

    test('that fails reads the accounts again and reports it was not left',
        () async {
      accounts = [
        entry('a', hasSession: false).withUser(null),
        entry('b', lastUsedAt: DateTime(2026, 9)),
      ];
      auth.duringAbandon = () => throw StateError('Keychain unavailable');
      var listed = 0;
      final container_ = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          authStateManagerProvider.overrideWith(() => auth),
          openWebUiAccountsProvider.overrideWith((ref) async {
            listed++;
            return accounts;
          }),
        ],
      );
      addTearDown(container_.dispose);
      container_.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('b'));
      container_.read(addedAccountProvider.notifier).set('a');
      await container_.read(openWebUiAccountsProvider.future);
      final before = listed;

      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isFalse();
      await container_.read(openWebUiAccountsProvider.future);
      check(listed).isGreaterThan(before);
    });

    test('that succeeds reports the account left though the account in use '
        'cannot be read after', () async {
      accounts = [
        entry('a', hasSession: false).withUser(null),
        entry('b', lastUsedAt: DateTime(2026, 9)),
      ];
      var reads = 0;
      // The third read comes once storage has removed the account.
      when(() => storage.getEffectiveActiveServerId()).thenAnswer((_) async {
        if (++reads == 3) throw StateError('Keychain locked');
        return activeId;
      });
      final container_ = container();
      container_.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('b'));
      container_.read(addedAccountProvider.notifier).set('a');
      await container_.read(authStateManagerProvider.future);

      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isTrue();
      check(auth.abandoned).deepEquals([('a', 'b')]);
    });

    test('keeps an account that has signed in before', () async {
      accounts = [entry('a', hasSession: false), entry('b')];
      final container_ = container();
      container_.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('b'));
      container_.read(addedAccountProvider.notifier).set('a');

      check(await container_.read(pendingSignInAbandonableProvider.future))
          .isFalse();
      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isFalse();
      check(auth.abandoned).isEmpty();
    });

    test('keeps it when there is nowhere to go back to', () async {
      accounts = [
        entry('a', hasSession: false).withUser(null),
        entry('b', hasSession: false),
      ];
      final container_ = container();
      container_.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('b'));
      container_.read(addedAccountProvider.notifier).set('a');

      check(await container_.read(pendingSignInAbandonableProvider.future))
          .isFalse();
      check(
        await container_
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isFalse();
      check(auth.abandoned).isEmpty();
    });
  });

  group('an account addition', () {
    test('ended by a page that closes after the next one began goes on',
        () async {
      final container_ = container();
      final addition = container_.read(accountAdditionOriginProvider.notifier);
      addition.begin(const PrimaryAccountRef.openWebUi('a'));
      final endFirst = addition.endLater();
      // Added again from the same account before the first page went.
      addition.begin(const PrimaryAccountRef.openWebUi('a'));
      final stillAdding = addition.stillInProgress();

      endFirst();

      check(container_.read(accountAdditionOriginProvider)).equals(const PrimaryAccountRef.openWebUi('a'));
      check(stillAdding()).isTrue();
      addition.endLater()();
      check(container_.read(accountAdditionOriginProvider)).isNull();
    });
  });

  group('with no account left', () {
    test(
      'signing out of the last account waits for Direct profiles still loading',
      () async {
        final profile = DirectConnectionProfile(
          id: 'profile',
          name: 'Provider',
          adapterKey: kOpenAiCompatibleAdapterKey,
          baseUrl: 'https://provider.example/v1',
        );
        check(profile.isUsable).isTrue();

        check(await _signOutOfLastAccount(() async => [profile]))
            .equals(PreferredBackend.direct);
      },
    );

    // Hermes-only mode hides Direct, so a Hermes fallback left the Direct
    // providers out of reach (#862).
    test('usable Direct profiles come before Hermes', () async {
      final profile = DirectConnectionProfile(
        id: 'profile',
        name: 'Provider',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://provider.example/v1',
      );

      check(
        await _signOutOfLastAccount(() async => [profile], hermesUsable: true),
      ).equals(PreferredBackend.direct);
      // Apple's on-device model is the device's too.
      check(
        await _signOutOfLastAccount(
          () async => const [],
          hermesUsable: true,
          appleOnDevice: true,
        ),
      ).equals(PreferredBackend.direct);
    });

    test('Direct profiles the account\'s server stores go with it', () async {
      final serverStored = DirectConnectionProfile(
        id: 'server-stored',
        name: 'Provider',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://provider.example/v1',
      );
      PreferredBackend? whileSigningOut;

      check(
        await _signOutOfLastAccount(
          () async => const [],
          serverStored: [serverStored],
          hermesUsable: true,
          preferred: PreferredBackend.owui,
          duringSignOut: (container) =>
              whileSigningOut = container.read(preferredBackendProvider),
        ),
      ).equals(PreferredBackend.hermes);
      check(whileSigningOut).equals(PreferredBackend.hermes);
    });

    test('Hermes takes over when no Direct profile is usable, before the '
        'account goes', () async {
      final disabled = DirectConnectionProfile(
        id: 'profile',
        name: 'Provider',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://provider.example/v1',
        enabled: false,
      );
      // Routing reads again as soon as auth publishes the sign-out; Open
      // WebUI still in charge then opens a sign-in for the account left.
      PreferredBackend? whileSigningOut;

      check(
        await _signOutOfLastAccount(
          () async => [disabled],
          hermesUsable: true,
          preferred: PreferredBackend.owui,
          duringSignOut: (container) =>
              whileSigningOut = container.read(preferredBackendProvider),
        ),
      ).equals(PreferredBackend.hermes);
      check(whileSigningOut).equals(PreferredBackend.hermes);
    });

    test('Open WebUI stays in charge when the account is not left', () async {
      final storage = _LastAccountStorage();
      final failed = _signOutOfLastAccount(
        () async => const [],
        hermesUsable: true,
        preferred: PreferredBackend.owui,
        duringSignOut: (_) => throw StateError('storage'),
      );
      await check(failed).throws<StateError>();
      check(
        PreferencesStore.getString(PreferenceKeys.preferredBackend),
      ).equals(PreferredBackend.owui.name);

      // A sign-in makes another account active while the server is asked.
      check(
        await _signOutOfLastAccount(
          () async => const [],
          storage: storage,
          hermesUsable: true,
          preferred: PreferredBackend.owui,
          duringSignOut: (_) => storage.active = 'c',
        ),
      ).equals(PreferredBackend.owui);

      // Handing over fails to reach disk, so the sign-out never starts.
      PreferencesStore.debugOverride(
        PreferencesStore.instance,
        writeInterceptor: (_, key, value) async =>
            key == PreferenceKeys.preferredBackend &&
                value == PreferredBackend.hermes.name
            ? throw StateError('preferences')
            : null,
      );
      late ProviderContainer container;
      await check(
        _signOutOfLastAccount(
          () async => const [],
          hermesUsable: true,
          preferred: PreferredBackend.owui,
          onContainer: (created) => container = created,
        ),
      ).throws<StateError>();
      check(
        container.read(preferredBackendProvider),
      ).equals(PreferredBackend.owui);
    });

    test('with LibreChat in use, Open WebUI was parked, not left', () async {
      final profile = DirectConnectionProfile(
        id: 'profile',
        name: 'Provider',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://provider.example/v1',
      );
      check(
        await _signOutOfLastAccount(
          () async => [profile],
          preferred: PreferredBackend.libreChat,
        ),
      ).equals(PreferredBackend.libreChat);
    });

    test('Direct profiles that fail to load count as no Direct', () async {
      check(await _signOutOfLastAccount(() async => throw StateError('locked')))
          .equals(PreferredBackend.unset);
    });

    test('an account a sign-in makes active while Direct profiles load keeps '
        'Open WebUI', () async {
      final storage = _LastAccountStorage();

      final preferred = await _signOutOfLastAccount(() async {
        storage.active = 'c';
        return const [];
      }, storage: storage);

      check(preferred).equals(PreferredBackend.unset);
      check(
        PreferencesStore.getString(PreferenceKeys.preferredBackend),
      ).isNull();
    });
  });

  test('a duplicate account whose merge fails is not merged again and again',
      () async {
    const userA = User(id: 'user-a', username: 'a', email: 'a@x', role: 'user');
    final storage = _HeldRegistryStorage(
      OpenWebUiRegistry(
        servers: [
          OpenWebUiServer(
            id: 's',
            name: 'Chat',
            endpoints: [OpenWebUiEndpoint(id: 'e', url: 'https://chat.example')],
          ),
        ],
        accounts: [
          OpenWebUiAccount(id: 'a', serverId: 's', userId: 'user-a'),
          OpenWebUiAccount(id: 'added', serverId: 's'),
        ],
      ),
    )..release.complete();
    final auth = _SigningInAuth()..mergeFails = true;
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        authStateManagerProvider.overrideWith(() => auth),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiDuplicateAccountReconcilerProvider);
    await container.read(authStateManagerProvider.future);

    await PreferencesStore.put(PreferenceKeys.activeServerId, 'added');
    auth.signIn(sessionToken(user: 'user-a', session: 'session-a'), userA);
    await pumpEventQueue();

    check(auth.merges).deepEquals([('a', 'added')]);

    // A renewal of that session is no new sign-in: nothing is merged again.
    auth.signIn(
      sessionToken(user: 'user-a', session: 'session-a', exp: 4102444801),
      userA,
    );
    await pumpEventQueue();

    check(auth.merges).deepEquals([('a', 'added')]);
  });

  // The merge restores the account the addition began from before its
  // leftovers are cleared; another addition can begin from it meanwhile.
  test('a merge finishing late leaves an addition begun since going',
      () async {
    const userA = User(id: 'user-a', username: 'a', email: 'a@x', role: 'user');
    final storage = _HeldRegistryStorage(
      OpenWebUiRegistry(
        servers: [
          OpenWebUiServer(
            id: 's',
            name: 'Chat',
            endpoints: [OpenWebUiEndpoint(id: 'e', url: 'https://chat.example')],
          ),
        ],
        accounts: [
          OpenWebUiAccount(id: 'a', serverId: 's', userId: 'user-a'),
          OpenWebUiAccount(id: 'added', serverId: 's'),
        ],
      ),
    )..release.complete();
    final held = Completer<void>();
    final auth = _SigningInAuth()..mergeHeld = held;
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        authStateManagerProvider.overrideWith(() => auth),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiDuplicateAccountReconcilerProvider);
    await container.read(authStateManagerProvider.future);
    final addition = container.read(accountAdditionOriginProvider.notifier);
    addition.begin(const PrimaryAccountRef.openWebUi('a'));
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'added');
    auth.signIn('token', userA);
    await pumpEventQueue();
    check(auth.merges).deepEquals([('a', 'added')]);

    // Back in A, the user adds another account before the merge finishes.
    addition.begin(const PrimaryAccountRef.openWebUi('a'));
    final stillAdding = addition.stillInProgress();
    held.complete();
    await pumpEventQueue();

    check(container.read(accountAdditionOriginProvider)).equals(const PrimaryAccountRef.openWebUi('a'));
    check(stillAdding()).isTrue();
  });

  test('a sign-in published while another is reconciled is still folded '
      'into its account', () async {
    const userA = User(id: 'user-a', username: 'a', email: 'a@x', role: 'user');
    const userB = User(id: 'user-b', username: 'b', email: 'b@x', role: 'user');
    final storage = _HeldRegistryStorage(
      OpenWebUiRegistry(
        servers: [
          OpenWebUiServer(
            id: 's',
            name: 'Chat',
            endpoints: [OpenWebUiEndpoint(id: 'e', url: 'https://chat.example')],
          ),
        ],
        accounts: [
          OpenWebUiAccount(id: 'a', serverId: 's', userId: 'user-a'),
          OpenWebUiAccount(id: 'b', serverId: 's', userId: 'user-b'),
          OpenWebUiAccount(id: 'added-1', serverId: 's'),
          OpenWebUiAccount(id: 'added-2', serverId: 's'),
        ],
      ),
    );
    final auth = _SigningInAuth();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        authStateManagerProvider.overrideWith(() => auth),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiDuplicateAccountReconcilerProvider);
    await container.read(authStateManagerProvider.future);

    // A's sign-in is being reconciled when B's lands; A's is then stale.
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'added-1');
    auth.signIn('token-1', userA);
    await PreferencesStore.put(PreferenceKeys.activeServerId, 'added-2');
    auth.signIn('token-2', userB);
    storage.release.complete();
    await pumpEventQueue();

    check(auth.merges).deepEquals([('b', 'added-2')]);
  });

  test('an inactive account is signed out of when the others cannot be read',
      () async {
    final storage = _LastAccountStorage();
    final auth = _LastAccountAuth(storage);
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        authStateManagerProvider.overrideWith(() => auth),
        hermesConfigProvider.overrideWith(_EmptyHermes.new),
        openWebUiAccountsProvider.overrideWith(
          (ref) async => throw StateError('locked'),
        ),
        accountChangeReplyGuardProvider.overrideWithValue(() => false),
      ],
    );
    addTearDown(container.dispose);

    await container.read(openWebUiAccountsControllerProvider).signOut('b');

    check(auth.signedOut).deepEquals(['b']);
  });

  test('choosing the account in use while it is signed out goes to auth',
      () async {
    final storage = _LastAccountStorage();
    final auth = _LastAccountAuth(storage);
    var listed = 0;
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        authStateManagerProvider.overrideWith(() => auth),
        hermesConfigProvider.overrideWith(_EmptyHermes.new),
        openWebUiAccountsProvider.overrideWith((ref) async {
          listed++;
          return const [];
        }),
        accountChangeReplyGuardProvider.overrideWithValue(() => false),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    // The accounts list as shown before, the account signed out.
    await container.read(openWebUiAccountsProvider.future);

    final result = await container
        .read(openWebUiAccountsControllerProvider)
        .switchTo('a');

    // Auth can take up a session the account still has in its vault.
    check(auth.switches).deepEquals(['a']);
    check(result).equals(OpenWebUiAccountChangeResult.done);
    // And the accounts list is read again, showing it signed in.
    await container.read(openWebUiAccountsProvider.future);
    check(listed).equals(2);
  });

  test('a sign-out that cannot read the account in use afterwards changes '
      'nothing more', () async {
    final storage = _LastAccountStorage();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        authStateManagerProvider.overrideWith(
          () => _LastAccountAuth(
            storage,
            duringSignOut: () => storage.readError = StateError('locked'),
          ),
        ),
        hermesConfigProvider.overrideWith(_EmptyHermes.new),
        openWebUiAccountsProvider.overrideWith((ref) async => const []),
        accountChangeReplyGuardProvider.overrideWithValue(() => false),
      ],
    );
    addTearDown(container.dispose);

    final result = await container
        .read(openWebUiAccountsControllerProvider)
        .signOut('a');

    check(result).equals(OpenWebUiAccountChangeResult.needsSignIn);
    check(PreferencesStore.getString(PreferenceKeys.preferredBackend)).isNull();
  });

  test('the backend stays when the account in use cannot be read before '
      'falling back', () async {
    final storage = _LastAccountStorage();
    final profile = DirectConnectionProfile(
      id: 'profile',
      name: 'Provider',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: 'https://provider.example/v1',
    );

    await _signOutOfLastAccount(() async {
      storage.readError = StateError('locked');
      return [profile];
    }, storage: storage);

    check(PreferencesStore.getString(PreferenceKeys.preferredBackend)).isNull();
  });

  // Old, then A, then B: B was signed in to last. Another addition is then
  // begun from B, and left before it signs in; leaving it either way lands
  // back on B.
  Future<
    ({
      _LastAccountStorage storage,
      ProviderContainer container,
      OpenWebUiAccountsController controller,
    })
  >
  signedInToBLast({FutureOr<void> Function()? duringAbandon}) async {
    final storage = _LastAccountStorage()..active = 'old';
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        authStateManagerProvider.overrideWith(
          () => _LastAccountAuth(storage, duringAbandon: duringAbandon),
        ),
        hermesConfigProvider.overrideWith(_EmptyHermes.new),
        openWebUiAccountsProvider.overrideWith((ref) async {
          final summaries = ref.watch(openWebUiAccountSummariesProvider);
          return [
            for (final id in ['old', 'a', 'b', 'c'])
              _accountEntry(id, hasSession: id != 'c', summary: summaries[id]),
          ];
        }),
        accountChangeReplyGuardProvider.overrideWithValue(() => false),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(openWebUiAccountsControllerProvider);

    await controller.switchTo('a');
    await Future<void>.delayed(const Duration(milliseconds: 1));
    // B is added and signed in to: its account is certified for its user.
    storage.active = 'b';
    await container
        .read(openWebUiAccountSummariesProvider.notifier)
        .recordUser(
          'b',
          const User(
            id: 'user-b',
            username: 'b',
            email: 'b@example.test',
            role: 'user',
          ),
        );
    return (storage: storage, container: container, controller: controller);
  }

  test('leaving an addition goes back to the account signed in to last', () async {
    final (:storage, container: _, :controller) = await signedInToBLast();
    // Another addition starts from B, and is left before signing in.
    storage.active = 'c';
    await controller.signOut('c');

    check(storage.active).equals('b');
  });

  group('with several accounts', () {
    late _LastAccountStorage storage;
    late _LastAccountAuth auth;
    late ProviderContainer container;
    late List<String?> hostChanges;
    late List<String?> hostSignOuts;

    void start({
      FutureOr<void> Function()? duringSignOut,
      FutureOr<void> Function()? duringAbandon,
    }) {
      storage = _LastAccountStorage();
      auth = _LastAccountAuth(
        storage,
        duringSignOut: duringSignOut,
        duringAbandon: duringAbandon,
      );
      hostChanges = [];
      hostSignOuts = [];
      container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          authStateManagerProvider.overrideWith(() => auth),
          hermesConfigProvider.overrideWith(_EmptyHermes.new),
          openWebUiAccountsProvider.overrideWith(
            (ref) async => [
              _accountEntry('a'),
              _accountEntry('b'),
              _accountEntry('c', hasSession: false),
            ],
          ),
          accountChangeReplyGuardProvider.overrideWithValue(() => false),
          hostActiveAccountChangedProvider.overrideWithValue(hostChanges.add),
          hostSignedOutProvider.overrideWithValue(hostSignOuts.add),
        ],
      );
      addTearDown(container.dispose);
    }

    test('signing out of an account tells the host which one', () async {
      start();
      storage.active = 'a';

      await container.read(openWebUiAccountsControllerProvider).signOut('b');

      check(hostSignOuts).deepEquals(['b']);
    });

    test('switching accounts is not a sign-out', () async {
      start();
      storage.active = 'a';

      await container.read(openWebUiAccountsControllerProvider).switchTo('b');

      check(hostSignOuts).isEmpty();
      check(hostChanges).deepEquals(['b']);
    });

    test('a switch landing during the active account\'s sign-out is left '
        'alone', () async {
      start(duringSignOut: () => storage.active = 'c');

      await container.read(openWebUiAccountsControllerProvider).signOut('a');

      check(storage.active).equals('c');
      check(hostChanges).isEmpty();
      check(container.read(openWebUiAccountSummariesProvider)).isEmpty();
      check(container.read(preferredBackendProvider))
          .equals(PreferredBackend.unset);
      check(PreferencesStore.getString(PreferenceKeys.preferredBackend))
          .isNull();
    });

    test('account changes run one at a time', () async {
      final serverAsked = Completer<void>();
      start(duringSignOut: () => serverAsked.future);
      final controller = container.read(openWebUiAccountsControllerProvider);

      final signingOut = controller.signOut('a');
      final switching = controller.switchTo('c');
      await pumpEventQueue();

      check(auth.switches).isEmpty();
      serverAsked.complete();
      await signingOut;
      check(await switching).equals(OpenWebUiAccountChangeResult.done);
      check(auth.switches).deepEquals(['c']);
    });

    test('leaving an addition while a sign-in lands elsewhere leaves that '
        'alone', () async {
      start(duringAbandon: () => storage.active = 'elsewhere');
      container.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('a'));
      storage.active = 'c';
      container.read(addedAccountProvider.notifier).set('c');

      check(
        await container
            .read(openWebUiAccountsControllerProvider)
            .abandonPendingSignIn(),
      ).isTrue();

      check(storage.active).equals('elsewhere');
      check(hostChanges).isEmpty();
      check(container.read(openWebUiAccountSummariesProvider)).isEmpty();
    });

    test('leaving an addition waits for a change in progress', () async {
      final serverAsked = Completer<void>();
      start(duringSignOut: () => serverAsked.future);
      container.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('a'));
      storage.active = 'c';
      container.read(addedAccountProvider.notifier).set('c');
      final controller = container.read(openWebUiAccountsControllerProvider);

      final signingOut = controller.signOut('a');
      final leaving = controller.abandonPendingSignIn();
      await pumpEventQueue();

      check(auth.signedOut).deepEquals(['a']);
      serverAsked.complete();
      await signingOut;
      check(await leaving).isTrue();
      check(auth.signedOut).deepEquals(['a']);
      check(auth.abandoned).deepEquals(['c']);
    });
  });

  test('cancelling an addition goes back to the account it began from, '
      'not one used since', () async {
    final (:storage, :container, :controller) = await signedInToBLast();
    // A is active again, with B used after it.
    storage.active = 'a';
    container.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('a'));
    storage.active = 'c';
    container.read(addedAccountProvider.notifier).set('c');

    check(await controller.abandonPendingSignIn()).isTrue();
    check(storage.active).equals('a');
  });

  // Cancel pressed again while the first is still leaving, and another
  // addition begun before the second one's turn.
  test('a Cancel queued for an addition leaves no later one', () async {
    final handedBack = Completer<void>();
    final release = Completer<void>();
    final (:storage, :container, :controller) = await signedInToBLast(
      duringAbandon: () {
        handedBack.complete();
        return release.future;
      },
    );
    final auth =
        container.read(authStateManagerProvider.notifier) as _LastAccountAuth;
    final origin = container.read(accountAdditionOriginProvider.notifier);
    origin.begin(const PrimaryAccountRef.openWebUi('b'));
    storage.active = 'c';
    container.read(addedAccountProvider.notifier).set('c');

    final first = controller.abandonPendingSignIn();
    final second = controller.abandonPendingSignIn();
    await handedBack.future;
    // Back on B, the user adds another account, and its sign-in starts.
    origin.endLater()();
    origin.begin(const PrimaryAccountRef.openWebUi('b'));
    storage.active = 'c';
    container.read(addedAccountProvider.notifier).set('c');
    release.complete();

    check(await first).isTrue();
    check(await second).isFalse();
    check(auth.abandoned).deepEquals(['c']);
    check(storage.active).equals('c');
    check(container.read(accountAdditionOriginProvider)).equals(const PrimaryAccountRef.openWebUi('b'));
  });

  // Changing the address in use cuts off only what arrives through it.
  test('only an Open WebUI reply holds up a change of address', () {
    bool holdsUp(Map<String, dynamic> metadata) {
      final container = ProviderContainer(
        overrides: [isChatStreamingProvider.overrideWithValue(true)],
      );
      addTearDown(container.dispose);
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'chat',
              title: 'Chat',
              createdAt: DateTime.utc(2026, 10, 8),
              updatedAt: DateTime.utc(2026, 10, 8),
              metadata: metadata,
            ),
          );
      return container.read(addressChangeReplyGuardProvider)();
    }

    check(holdsUp(const <String, dynamic>{})).isTrue();
    check(holdsUp(const {'backend': kDirectTransport})).isFalse();
  });

  test('cancelling an addition goes back to the account signed in to last', () async {
    final (:storage, :container, :controller) = await signedInToBLast();
    // Another addition starts from B, and is cancelled before signing in.
    container.read(accountAdditionOriginProvider.notifier).begin(const PrimaryAccountRef.openWebUi('b'));
    storage.active = 'c';
    container.read(addedAccountProvider.notifier).set('c');

    check(await controller.abandonPendingSignIn()).isTrue();
    check(storage.active).equals('b');
  });
}

extension on OpenWebUiAccountEntry {
  OpenWebUiAccountEntry withUser(String? userId) => OpenWebUiAccountEntry(
    account: account.copyWith(userId: userId),
    server: server,
    summary: summary,
    isActive: isActive,
    hasSession: hasSession,
  );
}

final class _Storage extends Mock implements OptimizedStorageService {}

final class _RecordingAuth extends AuthStateManager {
  final switchedTo = <String>[];
  final signedOut = <(String, String?)>[];
  final abandoned = <(String, String?)>[];
  bool signedInAfterSwitch = true;

  /// Runs as an account is left, before its server is asked.
  void Function()? onLeave;

  /// Whether storage refuses to remove the account left, as it does once a
  /// sign-in has reached it.
  bool abandonRefused = false;

  /// Runs as an account is left, before storage decides.
  void Function()? duringAbandon;

  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);

  @override
  Future<bool> switchToAccount(String accountId) async {
    onLeave?.call();
    switchedTo.add(accountId);
    return signedInAfterSwitch;
  }

  @override
  Future<bool> signOutAccount(String accountId, {String? thenActivate}) async {
    onLeave?.call();
    signedOut.add((accountId, thenActivate));
    return thenActivate != null;
  }

  @override
  Future<bool> abandonPendingAccount(
    String accountId, {
    required String? thenActivate,
  }) async {
    abandoned.add((accountId, thenActivate));
    duringAbandon?.call();
    return !abandonRefused;
  }

  void signIn() => state = const AsyncData(
    AuthState(
      status: AuthStatus.authenticated,
      token: 'token',
      user: User(id: 'user', username: 'u', email: 'u@x', role: 'user'),
    ),
  );
}