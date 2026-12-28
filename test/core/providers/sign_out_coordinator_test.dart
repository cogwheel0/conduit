import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/models/browser_sign_in_session.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show endVoiceCallsProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

final class _ClearedAuthStateManager extends AuthStateManager {
  _ClearedAuthStateManager([this.outcome = FullAppDataClearOutcome.cleared]);

  final FullAppDataClearOutcome outcome;

  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated, token: 'session-token');

  @override
  Future<FullAppDataClearOutcome> logoutAndClearAppData({
    required bool keepServerDetails,
    required Future<void> Function() beforeClear,
    Future<void> Function({required bool whole})? afterClear,
  }) async {
    await beforeClear();
    if (outcome
        case FullAppDataClearOutcome.cleared ||
            FullAppDataClearOutcome.localDataClearedSessionCleanupIncomplete) {
      await ref.read(beginDeviceWipeProvider)();
      await afterClear?.call(whole: true);
    }
    return outcome;
  }
}

/// Wipes the device stores the way the real full-data clear does.
final class _WipingAuthStateManager extends _ClearedAuthStateManager {
  @override
  Future<FullAppDataClearOutcome> logoutAndClearAppData({
    required bool keepServerDetails,
    required Future<void> Function() beforeClear,
    Future<void> Function({required bool whole})? afterClear,
  }) async {
    await beforeClear();
    await PreferencesStore.clear();
    await SecureCredentialStorage(instance: ref.read(secureStorageProvider))
        .clearAll();
    await afterClear?.call(whole: true);
    return FullAppDataClearOutcome.cleared;
  }
}

/// Clears as often as [clears] has an entry, each telling whether all went.
final class _ClearingInPartsAuth extends _ClearedAuthStateManager {
  _ClearingInPartsAuth(this.clears);

  final List<bool> clears;

  /// Whether the app could write after each of them.
  final writes = <bool>[];

  @override
  Future<FullAppDataClearOutcome> logoutAndClearAppData({
    required bool keepServerDetails,
    required Future<void> Function() beforeClear,
    Future<void> Function({required bool whole})? afterClear,
  }) async {
    await beforeClear();
    for (final whole in clears) {
      await afterClear?.call(whole: whole);
      writes.add(await _canWrite());
    }
    return clears.last
        ? FullAppDataClearOutcome.cleared
        : FullAppDataClearOutcome.incomplete;
  }
}

Future<bool> _canWrite() async {
  try {
    await PreferencesStore.put('sign-out-probe', 'written');
    return true;
  } on StateError {
    return false;
  }
}

/// A manager whose first [failures] deletions fail; [onFailure] is told.
final class _BusyDatabases extends DatabaseManager {
  _BusyDatabases(
    Directory directory, {
    required this.failures,
    this.onFailure,
  }) : super(opener: () => _DirectoryDatabaseOpener(directory));

  int failures;
  final void Function()? onFailure;

  @override
  Future<void> deleteAllServerDatabases({Set<String>? only}) async {
    if (failures > 0) {
      failures--;
      onFailure?.call();
      throw const FileSystemException('busy');
    }
    await super.deleteAllServerDatabases(only: only);
  }
}

/// Notes what LibreChat looked like while the clear ran.
final class _LibreChatObservingAuth extends _ClearedAuthStateManager {
  _LibreChatObservingAuth(super.outcome);

  LibreChatAccount? activeDuringClear;
  Object? saveErrorDuringClear;

  @override
  Future<FullAppDataClearOutcome> logoutAndClearAppData({
    required bool keepServerDetails,
    required Future<void> Function() beforeClear,
    Future<void> Function({required bool whole})? afterClear,
  }) async {
    await beforeClear();
    activeDuringClear = ref.read(activeLibreChatAccountProvider);
    try {
      await ref
          .read(libreChatRegistryProvider.notifier)
          .save(activeDuringClear ?? _libreChatAccount);
    } catch (error) {
      saveErrorDuringClear = error;
    }
    if (outcome == FullAppDataClearOutcome.cleared) await afterClear?.call(whole: true);
    return outcome;
  }
}

/// Secure storage whose deletes fail once [failDeletes] is set.
final class _FlakySecureStore extends InMemorySecureKeyValueStore {
  bool failDeletes = false;

  @override
  Future<void> delete({required String key}) {
    if (failDeletes) throw StateError('keychain unavailable');
    return super.delete(key: key);
  }
}

final _libreChatAccount = LibreChatAccount.forUser(
  const LibreChatServer(baseUrl: 'https://chat.example.com'),
  const LibreChatUser(id: 'lc-user'),
);

const _browserSession = BrowserSignInSession(
  serverId: 'server-1',
  provider: 'oidc',
  clientId: 'conduit',
  issuer: 'https://id.example',
  tokenEndpoint: 'https://id.example/token',
  revocationEndpoint: 'https://id.example/revoke',
  refreshToken: 'refresh-token',
  owuiUserId: 'user-a',
);

/// Holds browser sign-in sessions, and records which it was asked to
/// revoke.
final class _BrowserSignedInAuthStateManager extends _ClearedAuthStateManager {
  _BrowserSignedInAuthStateManager(super.outcome);

  final revoked = <BrowserSignInSession>[];

  /// Completes once the sign-out lets renewals run again.
  Future<void>? renewalsHeldUntil;

  /// Whether the wipe ran while renewals were held.
  bool? clearedWhileHeld;

  @override
  Future<List<BrowserSessionRevocation>> browserSignInSessionsForRevocation({
    Future<void>? holdRenewalsUntil,
  }) async {
    renewalsHeldUntil = holdRenewalsUntil;
    return const [(session: _browserSession, route: null)];
  }

  @override
  Future<FullAppDataClearOutcome> logoutAndClearAppData({
    required bool keepServerDetails,
    required Future<void> Function() beforeClear,
    Future<void> Function({required bool whole})? afterClear,
  }) async {
    var released = false;
    unawaited(renewalsHeldUntil?.then((_) => released = true));
    await pumpEventQueue();
    clearedWhileHeld = renewalsHeldUntil != null && !released;
    return super.logoutAndClearAppData(
      keepServerDetails: keepServerDetails,
      beforeClear: beforeClear,
      afterClear: afterClear,
    );
  }

  @override
  Future<void> revokeBrowserSignInSessions(
    List<BrowserSessionRevocation> sessions,
  ) async {
    revoked.addAll(sessions.map((entry) => entry.session));
  }
}

final class _EmptyDirectProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

final class _EmptyHermesConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

/// Storage whose account registry, and everything else, cannot be read.
final class _UnreadableStorage implements OptimizedStorageService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('storage is unreadable');
}

/// Opens databases in [directory] the way drift_flutter names them.
final class _DirectoryDatabaseOpener implements DatabaseOpenerPort {
  const _DirectoryDatabaseOpener(this.directory);

  final Directory directory;

  @override
  QueryExecutor open(String fileName) =>
      NativeDatabase(File(p.join(directory.path, '$fileName.sqlite')));

  @override
  Future<Directory> databaseDirectory() async => directory;
}

Directory _tempDatabaseDirectory() {
  final directory = Directory.systemTemp.createTempSync('conduit_sign_out_db');
  addTearDown(() {
    if (directory.existsSync()) directory.deleteSync(recursive: true);
  });
  return directory;
}

/// Writes a database file for [accountId] where the account manager looks.
File _accountDatabaseFile(Directory directory, String accountId) => File(
  p.join(directory.path, '${DatabaseManager.fileNameFor(accountId)}.sqlite'),
)..writeAsStringSync('chats of $accountId');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    PreferencesStore.debugReset();
    SharedPreferences.setMockInitialValues(const <String, Object>{});
    await PreferencesStore.ensureInitialized();
  });

  tearDown(PreferencesStore.debugReset);

  test('full-data sign-out purges the direct-local chat database', () async {
    var purgeCalls = 0;
    var callsEnded = 0;
    var callsMayBegin = false;
    final container = ProviderContainer(
      overrides: [
        endVoiceCallsProvider.overrideWithValue(({over}) {
          callsEnded++;
          over!.whenComplete(() => callsMayBegin = true).ignore();
        }),
        authStateManagerProvider.overrideWith(_ClearedAuthStateManager.new),
        directConnectionProfilesProvider.overrideWith(_EmptyDirectProfiles.new),
        hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
        directLocalDatabasePurgeProvider.overrideWithValue(() async {
          purgeCalls++;
          check(callsMayBegin).isFalse();
        }),
        openWebUiDatabaseSweepProvider.overrideWithValue(() async {}),
      ],
    );
    addTearDown(container.dispose);

    await container.read(authStateManagerProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(hermesConfigProvider);
    final signingOut = container
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);
    // At the press, not once the servers have answered.
    check(callsEnded).equals(1);
    final result = await signingOut;
    await pumpEventQueue();
    check(callsMayBegin).isTrue();

    check(result).equals(SignOutRequestResult.completed);
    check(purgeCalls).equals(1);
  });

  test(
    'WebView failure cannot skip an otherwise successful local-data purge',
    () async {
      check(
        classifyFullAppDataClearOutcome(
          completeLocalCleanup: false,
          clearAllAppData: true,
          durableAuthDataCleared: true,
        ),
      ).equals(
        FullAppDataClearOutcome.localDataClearedSessionCleanupIncomplete,
      );

      var purgeCalls = 0;
      final container = ProviderContainer(
        overrides: [
          authStateManagerProvider.overrideWith(
            () => _ClearedAuthStateManager(
              FullAppDataClearOutcome.localDataClearedSessionCleanupIncomplete,
            ),
          ),
          directConnectionProfilesProvider.overrideWith(
            _EmptyDirectProfiles.new,
          ),
          hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
          directLocalDatabasePurgeProvider.overrideWithValue(() async {
            purgeCalls++;
          }),
          openWebUiDatabaseSweepProvider.overrideWithValue(() async {}),
        ],
      );
      addTearDown(container.dispose);

      await container.read(authStateManagerProvider.future);
      await container.read(directConnectionProfilesProvider.future);
      container.read(hermesConfigProvider);
      await container
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: true);

      check(purgeCalls).equals(1);
    },
  );

  // Riverpod keeps a notifier instance across `invalidate`, so a completed
  // clear must release the controllers' sign-out barriers itself. Otherwise
  // their rebuilds keep serving the connections captured before the wipe.
  test('a completed clear forgets Direct, MCP and Hermes connections and lets '
      'new ones be added', () async {
    final container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(_WipingAuthStateManager.new),
        directLocalDatabasePurgeProvider.overrideWithValue(() async {}),
        openWebUiDatabaseSweepProvider.overrideWithValue(() async {}),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    final profiles = container.read(directConnectionProfilesProvider.notifier);
    await container.read(directConnectionProfilesProvider.future);
    await profiles.upsert(
      DirectConnectionProfile(
        id: 'before',
        name: 'Before sign-out',
        adapterKey: 'openai-compatible',
        baseUrl: 'http://localhost:1234/v1',
        apiKey: 'sk-before',
      ),
    );
    final mcpServers = container.read(directMcpServersProvider.notifier);
    await container.read(directMcpServersProvider.future);
    await mcpServers.upsert(_mcpServer('mcp-before'));
    final hermes = container.read(hermesConfigProvider.notifier);
    await hermes.saveConnection(baseUrl: 'http://localhost:8642');
    check(container.read(hermesConfigProvider).baseUrl).isNotEmpty();

    await container
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: false);

    check(await container.read(directConnectionProfilesProvider.future))
        .isEmpty();
    check(await container.read(directMcpServersProvider.future)).isEmpty();
    check(container.read(hermesConfigProvider).baseUrl).isEmpty();

    await profiles.upsert(
      DirectConnectionProfile(
        id: 'after',
        name: 'After sign-out',
        adapterKey: 'openai-compatible',
        baseUrl: 'http://localhost:1235/v1',
      ),
    );
    check(
      (await container.read(directConnectionProfilesProvider.future))
          .map((profile) => profile.id),
    ).deepEquals(['after']);
    await mcpServers.upsert(_mcpServer('mcp-after'));
    check(
      (await container.read(directMcpServersProvider.future))
          .map((server) => server.id),
    ).deepEquals(['mcp-after']);
    await hermes.saveConnection(baseUrl: 'http://localhost:8643');
    check(container.read(hermesConfigProvider).baseUrl)
        .equals('http://localhost:8643');
  });

  test('a completed clear leaves no incomplete-clear marker', () async {
    final container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(
          () => _ClearedAuthStateManager(FullAppDataClearOutcome.cleared),
        ),
        directConnectionProfilesProvider.overrideWith(_EmptyDirectProfiles.new),
        hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
        directLocalDatabasePurgeProvider.overrideWithValue(() async {}),
        openWebUiDatabaseSweepProvider.overrideWithValue(() async {}),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(hermesConfigProvider);

    await container
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);

    check(PreferencesStore.getBool(PreferenceKeys.incompleteAppDataClear))
        .isNull();
  });

  test('a completed clear resets host-registered providers', () async {
    var builds = 0;
    final registered = Provider<int>((ref) => ++builds);
    final container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(_ClearedAuthStateManager.new),
        directConnectionProfilesProvider.overrideWith(_EmptyDirectProfiles.new),
        hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
        directLocalDatabasePurgeProvider.overrideWithValue(() async {}),
        openWebUiDatabaseSweepProvider.overrideWithValue(() async {}),
        signOutResetTargetsProvider.overrideWithValue([registered]),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(hermesConfigProvider);
    check(container.read(registered)).equals(1);

    await container
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);

    check(container.read(registered)).equals(2);
  });

  test('signing out of everything tells the host about all of it', () async {
    final signedOut = <String?>[];
    final container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(_ClearedAuthStateManager.new),
        directConnectionProfilesProvider.overrideWith(_EmptyDirectProfiles.new),
        hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
        directLocalDatabasePurgeProvider.overrideWithValue(() async {}),
        openWebUiDatabaseSweepProvider.overrideWithValue(() async {}),
        hostSignedOutProvider.overrideWithValue(signedOut.add),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(hermesConfigProvider);

    await container
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);

    // Null: every account and connection, so every notification goes.
    check(signedOut).deepEquals([null]);
  });

  for (final (outcome, revokes) in [
    (FullAppDataClearOutcome.cleared, true),
    (FullAppDataClearOutcome.localDataClearedSessionCleanupIncomplete, true),
    (FullAppDataClearOutcome.incomplete, false),
    (FullAppDataClearOutcome.ownershipYielded, false),
  ]) {
    test('a sign-out that ends ${outcome.name} '
        '${revokes ? 'revokes' : 'keeps'} the browser sign-in refresh '
        'tokens', () async {
      final auth = _BrowserSignedInAuthStateManager(outcome);
      final container = ProviderContainer(
        overrides: [
          authStateManagerProvider.overrideWith(() => auth),
          directConnectionProfilesProvider.overrideWith(
            _EmptyDirectProfiles.new,
          ),
          hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
          directLocalDatabasePurgeProvider.overrideWithValue(() async {}),
          openWebUiDatabaseSweepProvider.overrideWithValue(() async {}),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await container.read(directConnectionProfilesProvider.future);
      container.read(hermesConfigProvider);

      await container
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: true);
      await pumpEventQueue();

      check(auth.revoked).deepEquals(revokes ? [_browserSession] : []);
      // No renewal rotated a refresh token between the read and the wipe,
      // and renewals run again once it is done.
      check(auth.clearedWhileHeld).equals(true);
      var released = false;
      await auth.renewalsHeldUntil!.then((_) => released = true);
      check(released).isTrue();
    });
  }

  test('an incomplete clear leaves the restart marker armed', () async {
    final container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(
          () => _ClearedAuthStateManager(FullAppDataClearOutcome.incomplete),
        ),
        directConnectionProfilesProvider.overrideWith(_EmptyDirectProfiles.new),
        hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
        directLocalDatabasePurgeProvider.overrideWithValue(() async {}),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(hermesConfigProvider);

    await container
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);

    check(PreferencesStore.getBool(PreferenceKeys.incompleteAppDataClear))
        .equals(true);
  });

  test(
    'failed direct-local purge keeps destructive-clear barriers closed',
    () async {
      final signedOut = <String?>[];
      final auth = _BrowserSignedInAuthStateManager(
        FullAppDataClearOutcome.cleared,
      );
      final container = ProviderContainer(
        overrides: [
          authStateManagerProvider.overrideWith(() => auth),
          directConnectionProfilesProvider.overrideWith(
            _EmptyDirectProfiles.new,
          ),
          hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
          directLocalDatabasePurgeProvider.overrideWithValue(
            () => Future<void>.error(StateError('delete failed')),
          ),
          hostSignedOutProvider.overrideWithValue(signedOut.add),
        ],
      );
      addTearDown(container.dispose);
      final directRuns = container.read(directRunRegistryProvider);
      addTearDown(() {
        PreferencesStore.resumeWritesAfterAppDataClear();
        SecureCredentialStorage.resumeDirectIdentityWritesAfterAppDataClear();
        directRuns.resumeAdmissionAfterAppDataClearAbort();
      });

      await container.read(authStateManagerProvider.future);
      await container.read(directConnectionProfilesProvider.future);
      container.read(hermesConfigProvider);

      await check(
        container
            .read(signOutCoordinatorProvider)
            .signOut(keepServerDetails: true),
      ).throws<StateError>();
      await check(
        PreferencesStore.put('post-purge-failure', 'must-stay-blocked'),
      ).throws<StateError>();
      check(
        () => directRuns.reserve((
          ownerConversationId: 'post-purge-failure',
          assistantMessageId: 'assistant',
        ), 'profile'),
      ).throws<StateError>();
      // Signed out all the same: no account's notifications stay posted, and
      // the browser sign-in the wipe took is still revoked.
      check(signedOut).deepEquals([null]);
      await pumpEventQueue();
      check(auth.revoked).deepEquals([_browserSession]);
    },
  );

  test(
    'a full sign-out deletes every account database without the registry',
    () async {
      final directory = _tempDatabaseDirectory();
      final active = _accountDatabaseFile(directory, 'active');
      final inactive = _accountDatabaseFile(directory, 'inactive');
      final directLocal = File(
        p.join(directory.path, '$kDirectLocalDatabaseFileName.sqlite'),
      )..writeAsStringSync('device chats');
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'active');
      final container = ProviderContainer(
        overrides: [
          authStateManagerProvider.overrideWith(_ClearedAuthStateManager.new),
          directConnectionProfilesProvider.overrideWith(
            _EmptyDirectProfiles.new,
          ),
          hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
          directLocalDatabasePurgeProvider.overrideWithValue(() async {}),
          optimizedStorageServiceProvider.overrideWithValue(
            _UnreadableStorage(),
          ),
          databaseOpenerProvider.overrideWithValue(
            _DirectoryDatabaseOpener(directory),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await container.read(directConnectionProfilesProvider.future);
      container.read(hermesConfigProvider);

      await container
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: true);

      check(active.existsSync()).isFalse();
      check(inactive.existsSync()).isFalse();
      check(directLocal.existsSync()).isTrue();
      check(
        PreferencesStore.containsKey(PreferenceKeys.pendingAccountDatabaseWipe),
      ).isFalse();
    },
  );

  Future<ProviderContainer> containerWith(
    AuthStateManager auth, {
    DatabaseManager? databases,
  }) async {
    final container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(() => auth),
        directConnectionProfilesProvider.overrideWith(_EmptyDirectProfiles.new),
        hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
        directLocalDatabasePurgeProvider.overrideWithValue(() async {}),
        if (databases != null)
          databaseManagerProvider.overrideWithValue(databases)
        else
          openWebUiDatabaseSweepProvider.overrideWithValue(() async {}),
      ],
    );
    addTearDown(container.dispose);
    await container.read(authStateManagerProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(hermesConfigProvider);
    return container;
  }

  test(
    'account databases that cannot be deleted are left to the next start',
    () async {
      final directory = _tempDatabaseDirectory();
      _accountDatabaseFile(directory, 'a');
      _accountDatabaseFile(directory, 'b');
      final databases = _BusyDatabases(directory, failures: 3);
      final container = await containerWith(
        _ClearedAuthStateManager(),
        databases: databases,
      );

      final result = await container
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: true);

      check(result).equals(SignOutRequestResult.completed);
      check(databases.failures).equals(0);
      // By name: an account signed in to afterwards opens its own, and must
      // not lose its data at the next start.
      check(
        pendingAccountDatabaseWipeFiles(
          PreferencesStore.getString(PreferenceKeys.pendingAccountDatabaseWipe)!,
        ),
      ).isNotNull().unorderedEquals([
        DatabaseManager.fileNameFor('a'),
        DatabaseManager.fileNameFor('b'),
      ]);
      check(
        databases.openForServerIdIfReady('later'),
      ).isA<DatabaseOpenReady>();
      await databases.closeAll();
    },
  );

  test('a database made once the old ones are gone stays, however often they '
      'had to be tried', () async {
    final directory = _tempDatabaseDirectory();
    final old = _accountDatabaseFile(directory, 'old');
    final opened = Completer<void>();
    late final _BusyDatabases databases;
    // Somebody signs in between the first try and the second.
    Future<void> signIn() async {
      final waits = databases.openForServerIdIfReady('new');
      await (waits as DatabaseOpenDeferred).retryAfter;
      await databases
          .openForServerId('new')
          .customStatement('CREATE TABLE tides (at TEXT)');
      check(old.existsSync()).isFalse();
      opened.complete();
    }

    databases = _BusyDatabases(
      directory,
      failures: 1,
      onFailure: () => Future<void>.delayed(Duration.zero, signIn),
    );
    final container = await containerWith(
      _ClearedAuthStateManager(),
      databases: databases,
    );
    await container
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: false);
    await opened.future;

    check(
      await databases
          .openForServerId('new')
          .customSelect("SELECT 1 FROM sqlite_master WHERE name = 'tides'")
          .get(),
    ).length.equals(1);
    check(
      PreferencesStore.containsKey(PreferenceKeys.pendingAccountDatabaseWipe),
    ).isFalse();
    await databases.closeAll();
  });

  for (final (:keep, :clears, :writes) in [
    // Once more, unless the servers stay.
    (keep: false, clears: [false, true], writes: [false, true]),
    (keep: false, clears: [false, false], writes: [false, true]),
    // The second try gave way.
    (keep: false, clears: [false], writes: [false]),
    (keep: true, clears: [false], writes: [true]),
  ]) {
    test('nothing is written until the last try to clear has settled '
        '(${keep ? 'servers kept' : 'all goes'}, $clears)', () async {
      final auth = _ClearingInPartsAuth(clears);
      final container = await containerWith(auth);
      await container
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: keep);
      check(auth.writes).deepEquals(writes);
      check(await _canWrite()).isTrue();
    });
  }

  test('the next start deletes them before any database opens', () async {
    final directory = _tempDatabaseDirectory();
    final leftover = _accountDatabaseFile(directory, 'signed-out');
    // Signed in to after the sign-out that could not finish.
    final later = _accountDatabaseFile(directory, 'signed-in-later');
    final directLocal = File(
      p.join(directory.path, '$kDirectLocalDatabaseFileName.sqlite'),
    )..writeAsStringSync('device chats');
    await PreferencesStore.put(
      PreferenceKeys.pendingAccountDatabaseWipe,
      pendingAccountDatabaseWipeValue({
        DatabaseManager.fileNameFor('signed-out'),
      }),
    );
    final container = ProviderContainer(
      overrides: [
        databaseOpenerProvider.overrideWithValue(
          _DirectoryDatabaseOpener(directory),
        ),
      ],
    );
    addTearDown(container.dispose);

    final manager = container.read(databaseManagerProvider);
    final attempt = manager.openForServerIdIfReady('signed-out');
    check(attempt).isA<DatabaseOpenDeferred>();
    await (attempt as DatabaseOpenDeferred).retryAfter;
    for (var i = 0; i < 20; i++) {
      if (!PreferencesStore.containsKey(
        PreferenceKeys.pendingAccountDatabaseWipe,
      )) {
        break;
      }
      await Future<void>.delayed(Duration.zero);
    }

    check(leftover.existsSync()).isFalse();
    check(later.existsSync()).isTrue();
    check(directLocal.existsSync()).isTrue();
    check(
      PreferencesStore.containsKey(PreferenceKeys.pendingAccountDatabaseWipe),
    ).isFalse();
  });

  test("the next start deletes the device's own chats before anything reads "
      'them', () async {
    final directory = _tempDatabaseDirectory();
    final file = File(
      p.join(directory.path, '$kDirectLocalDatabaseFileName.sqlite'),
    )..writeAsStringSync('device chats');
    final account = _accountDatabaseFile(directory, 'signed-in');
    await PreferencesStore.put(PreferenceKeys.pendingDeviceDatabaseWipe, '*');
    final container = ProviderContainer(
      overrides: [
        databaseOpenerProvider.overrideWithValue(
          _DirectoryDatabaseOpener(directory),
        ),
      ],
    );
    addTearDown(container.dispose);
    check(
      container
          .read(directLocalDatabaseManagerProvider)
          .openForServerIdIfReady(kDirectLocalDatabaseId),
    ).isA<DatabaseOpenDeferred>();
    await finishDeviceDatabaseWipe(container);
    check(file.existsSync()).isFalse();
    check(account.existsSync()).isTrue();
    check(
      PreferencesStore.containsKey(PreferenceKeys.pendingDeviceDatabaseWipe),
    ).isFalse();
  });

  group('LibreChat', () {
    late Directory directory;
    late _FlakySecureStore secure;

    setUp(() {
      directory = _tempDatabaseDirectory();
      secure = _FlakySecureStore();
    });

    Future<ProviderContainer> signedInContainer(
      _LibreChatObservingAuth auth,
    ) async {
      final container = ProviderContainer(
        overrides: [
          authStateManagerProvider.overrideWith(() => auth),
          directConnectionProfilesProvider.overrideWith(
            _EmptyDirectProfiles.new,
          ),
          hermesConfigProvider.overrideWith(_EmptyHermesConfig.new),
          directLocalDatabasePurgeProvider.overrideWithValue(() async {}),
          openWebUiDatabaseSweepProvider.overrideWithValue(() async {}),
          databaseOpenerProvider.overrideWithValue(
            _DirectoryDatabaseOpener(directory),
          ),
          libreChatRegistryStoreProvider.overrideWithValue(
            LibreChatRegistryStore(secure),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authStateManagerProvider.future);
      await container.read(directConnectionProfilesProvider.future);
      container.read(hermesConfigProvider);
      await container
          .read(libreChatRegistryProvider.notifier)
          .save(_libreChatAccount, activate: true);
      return container;
    }

    File databaseFile(String accountId) => File(
      p.join(directory.path, '${libreChatDatabaseFileName(accountId)}.sqlite'),
    )..writeAsStringSync('chats of $accountId');

    test('a full sign-out stops it first and deletes all of it', () async {
      final auth = _LibreChatObservingAuth(FullAppDataClearOutcome.cleared);
      final container = await signedInContainer(auth);
      final saved = databaseFile(_libreChatAccount.id);
      // One no saved account names any more.
      final forgotten = databaseFile('librechat:forgotten');

      await container
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: false);

      check(auth.activeDuringClear).isNull();
      check(auth.saveErrorDuringClear).isA<StateError>();
      check(saved.existsSync()).isFalse();
      check(forgotten.existsSync()).isFalse();
      check(
        (await container.read(libreChatRegistryProvider.future)).accounts,
      ).isEmpty();
      await container
          .read(libreChatRegistryProvider.notifier)
          .save(_libreChatAccount, activate: true);
      check(container.read(activeLibreChatAccountProvider)).isNotNull();
    });

    test('a clear that loses ownership brings it back untouched', () async {
      final auth = _LibreChatObservingAuth(
        FullAppDataClearOutcome.ownershipYielded,
      );
      final container = await signedInContainer(auth);
      final saved = databaseFile(_libreChatAccount.id);

      await container
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: false);

      check(auth.activeDuringClear).isNull();
      check(saved.existsSync()).isTrue();
      check(
        (await container.read(libreChatRegistryProvider.future)).activeId,
      ).equals(_libreChatAccount.id);
    });

    test('an incomplete clear keeps it stopped if cleanup fails', () async {
      final auth = _LibreChatObservingAuth(FullAppDataClearOutcome.incomplete);
      final container = await signedInContainer(auth);
      secure.failDeletes = true;

      await container
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: false);

      check(container.read(activeLibreChatAccountProvider)).isNull();
      await check(
        container
            .read(libreChatRegistryProvider.notifier)
            .save(_libreChatAccount, activate: true),
      ).throws<StateError>();
    });
  });

  test('direct-local purge reopens an empty on-device chat store', () async {
    final tempDir = Directory.systemTemp.createTempSync(
      'conduit_sign_out_direct_local',
    );
    final manager = DatabaseManager(
      databaseDirectory: () async => tempDir,
      openDatabase: (fileName) => AppDatabase(
        NativeDatabase(File(p.join(tempDir.path, '$fileName.sqlite'))),
      ),
    );
    addTearDown(() async {
      await manager.closeActive();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    final container = ProviderContainer(
      overrides: [
        directLocalDatabaseManagerProvider.overrideWithValue(manager),
      ],
    );
    addTearDown(container.dispose);

    final database = manager.openForServerId(kDirectLocalDatabaseId);
    await database.chatsDao.upsertLocalOnlyChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: 'device-chat',
        blob: const <String, dynamic>{
          'title': 'Device chat',
          'history': <String, dynamic>{
            'messages': <String, dynamic>{},
            'currentId': null,
          },
        },
        title: 'Device chat',
        folderId: null,
        pinned: false,
        archived: false,
        createdAt: 1,
        updatedAt: 1,
      ),
    );
    check(await database.chatsDao.getChat('device-chat')).isNotNull();

    await container.read(directLocalDatabasePurgeProvider)();
    final reopened = manager.openForServerId(kDirectLocalDatabaseId);

    check(await reopened.chatsDao.getChat('device-chat')).isNull();
  });
}

DirectMcpServer _mcpServer(String id) => DirectMcpServer(
  id: id,
  name: 'Server $id',
  endpoint: 'https://$id.example/mcp',
);
