import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _userA = User(
  id: 'user-a',
  username: 'a',
  email: 'a@example.test',
  role: 'user',
);

const _userB = User(
  id: 'user-b',
  username: 'b',
  email: 'b@example.test',
  role: 'user',
);

// Shaped like a JWT so the stored-token fast path accepts them.
const _tokenA = 'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImEifQ.signature-for-account-a';
const _tokenB = 'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImIifQ.signature-for-account-b';

/// Switching accounts must never let a request go to the next account's
/// server carrying the previous account's bearer.
///
/// The API client is rebuilt from the active server and the token mirror.
/// If the active id moved first, there would be a moment with server B and
/// token A. So auth goes tokenless, and the storage barrier is told, before
/// storage moves the active id.
void main() {
  setUpAll(() {
    registerFallbackValue(_userA);
    registerFallbackValue(
      const ServerConfig(id: 'fallback', name: 'F', url: 'https://f.example'),
    );
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      PreferenceKeys.activeServerId: 'account-a',
    });
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });

  tearDown(PreferencesStore.debugReset);

  test('auth is tokenless before the active account moves', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    var storedToken = _tokenA;
    var cachedUser = _userA;
    when(() => storage.getAuthTokenStrict())
        .thenAnswer((_) async => storedToken);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => cachedUser);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);

    container.read(openWebUiAccountStorageIsolationProvider);
    final initial = await _settledAuth(container);
    check(initial.token).equals(_tokenA);

    String? mirroredTokenAtSwitch = 'not-observed';
    String? authTokenAtSwitch = 'not-observed';
    var barrierToldBeforeSwitch = false;
    when(
      () => storage.switchActiveServer(
        fromServerId: 'account-a',
        toServerId: 'account-b',
      ),
    ).thenAnswer((_) async {
      mirroredTokenAtSwitch = container.read(apiAuthTokenMirrorProvider);
      authTokenAtSwitch = container
          .read(authStateManagerProvider)
          .asData
          ?.value
          .token;
      barrierToldBeforeSwitch = isolation.switches == 1;
      storedToken = _tokenB;
      cachedUser = _userB;
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'account-b');
      return true;
    });

    final signedIn = await container
        .read(authStateManagerProvider.notifier)
        .switchToAccount('account-b');

    check(mirroredTokenAtSwitch).isNull();
    check(authTokenAtSwitch).isNull();
    check(barrierToldBeforeSwitch).isTrue();
    check(signedIn).isTrue();
    final after = container.read(authStateManagerProvider).requireValue;
    check(after.token).equals(_tokenB);
    check(after.user?.id).equals(_userB.id);
  });

  test('parking Open WebUI files the session away and keeps every account',
      () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    final databases = _RecordingDatabaseManager();
    String? storedToken = _tokenA;
    when(() => storage.getAuthTokenStrict())
        .thenAnswer((_) async => storedToken);
    when(() => storage.getAuthToken()).thenAnswer((_) async => storedToken);
    when(() => storage.getSavedCredentials()).thenAnswer((_) async => null);
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    String? activeId = 'account-a';
    when(() => storage.getActiveServerId()).thenAnswer((_) async => activeId);
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => activeId);

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
        databaseManagerProvider.overrideWithValue(databases),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    check((await _settledAuth(container)).token).equals(_tokenA);

    String? authTokenAtPark = 'not-observed';
    var barrierToldBeforePark = false;
    when(() => storage.parkActiveServer(fromServerId: 'account-a'))
        .thenAnswer((_) async {
      authTokenAtPark = container
          .read(authStateManagerProvider)
          .asData
          ?.value
          .token;
      barrierToldBeforePark = isolation.switches == 1;
      // Storage files the token into A's vault and leaves nothing active.
      storedToken = null;
      activeId = null;
      await PreferencesStore.put(PreferenceKeys.activeServerId, null);
    });

    await container.read(authStateManagerProvider.notifier).parkActiveAccount();

    check(authTokenAtPark).isNull();
    check(barrierToldBeforePark).isTrue();
    final parked = container.read(authStateManagerProvider).requireValue;
    check(parked.isAuthenticated).isFalse();
    check(parked.status).equals(AuthStatus.unauthenticated);
    check(databases.closes).equals(1);
    // Kept, not signed out of: nothing is purged or revoked.
    check(isolation.purged).isEmpty();
    check(isolation.recorded).isEmpty();
    verifyNever(
      () => storage.removeAccount(
        any(),
        thenActivate: any(named: 'thenActivate'),
      ),
    );

    // Coming back takes the account up signed in, without a sign-in form.
    when(
      () => storage.switchActiveServer(toServerId: 'account-a'),
    ).thenAnswer((_) async {
      storedToken = _tokenA;
      activeId = 'account-a';
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'account-a');
      return true;
    });
    final signedIn = await container
        .read(authStateManagerProvider.notifier)
        .switchToAccount('account-a');
    check(signedIn).isTrue();
    check(container.read(authStateManagerProvider).requireValue.token)
        .equals(_tokenA);
  });

  test('choosing the account in use takes up a session left in its vault',
      () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    // A switch to A failed part-way: A is active with nothing live, and its
    // session is still in the vault.
    String? token;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => token);
    when(() => storage.getAuthToken()).thenAnswer((_) async => token);
    when(() => storage.getSavedCredentials()).thenAnswer((_) async => null);
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(
      () => storage.switchActiveServer(
        fromServerId: 'account-a',
        toServerId: 'account-a',
      ),
    ).thenAnswer((_) async {
      token = _tokenA;
      return true;
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    check((await _settledAuth(container)).isAuthenticated).isFalse();

    final signedIn = await container
        .read(authStateManagerProvider.notifier)
        .switchToAccount('account-a');

    check(signedIn).isTrue();
    check(container.read(authStateManagerProvider).requireValue.token)
        .equals(_tokenA);
  });

  test('taking up a kept session leaves a sign-in started meanwhile alone',
      () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    String? token;
    var tokenReads = 0;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async {
      tokenReads++;
      return token;
    });
    when(() => storage.getAuthToken()).thenAnswer((_) async => token);
    when(() => storage.getSavedCredentials()).thenAnswer((_) async => null);
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');
    late final ProviderContainer container;
    Future<void>? newer;
    when(
      () => storage.switchActiveServer(
        fromServerId: 'account-a',
        toServerId: 'account-a',
      ),
    ).thenAnswer((_) async {
      token = _tokenA;
      // A sign-in starts while storage takes the session up.
      newer = container.read(authStateManagerProvider.notifier).refresh();
      return true;
    });

    container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);
    tokenReads = 0;

    await container
        .read(authStateManagerProvider.notifier)
        .switchToAccount('account-a');
    await newer;

    // Only the newer sign-in read the session; a second restore would have
    // cancelled it.
    check(tokenReads).equals(1);
  });

  test('a sign-in started before a kept session is looked for is left alone',
      () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    String? token;
    var tokenReads = 0;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async {
      tokenReads++;
      return token;
    });
    when(() => storage.getAuthToken()).thenAnswer((_) async => token);
    when(() => storage.getSavedCredentials()).thenAnswer((_) async => null);
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    late final ProviderContainer container;
    Future<void>? newer;
    var looked = false;
    // A sign-in starts while the account in use is read.
    when(() => storage.getEffectiveActiveServerId()).thenAnswer((_) async {
      if (!looked) {
        looked = true;
        newer = container.read(authStateManagerProvider.notifier).refresh();
      }
      return 'account-a';
    });
    when(
      () => storage.switchActiveServer(
        fromServerId: 'account-a',
        toServerId: 'account-a',
      ),
    ).thenAnswer((_) async {
      token = _tokenA;
      return true;
    });

    container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);
    tokenReads = 0;

    await container
        .read(authStateManagerProvider.notifier)
        .switchToAccount('account-a');
    await newer;

    // Only the newer sign-in read the session; storage was not even asked.
    check(tokenReads).equals(1);
    verifyNever(
      () => storage.switchActiveServer(
        fromServerId: 'account-a',
        toServerId: 'account-a',
      ),
    );
  });

  test('an account without a session settles signed out', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(
      () => storage.switchActiveServer(
        fromServerId: 'account-a',
        toServerId: 'account-b',
      ),
    ).thenAnswer((_) async => false);

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    final signedIn = await container
        .read(authStateManagerProvider.notifier)
        .switchToAccount('account-b');

    check(signedIn).isFalse();
    final after = container.read(authStateManagerProvider).requireValue;
    check(after.status).equals(AuthStatus.unauthenticated);
    check(after.token).isNull();
    check(container.read(apiAuthTokenMirrorProvider)).isNull();
  });

  test('a sign-out that storage refuses settles back on the account', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(
      () => storage.removeAccount(
        'account-a',
        thenActivate: any(named: 'thenActivate'),
      ),
    ).thenThrow(StateError('keychain unavailable'));

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    await check(
      container
          .read(authStateManagerProvider.notifier)
          .signOutAccount('account-a'),
    ).throws<StateError>();

    // Not left loading and tokenless: storage still holds the session, so
    // the account is still signed in.
    final after = container.read(authStateManagerProvider).requireValue;
    check(after.isLoading).isFalse();
    check(after.token).equals(_tokenA);
  });

  // Removed first, the account would be gone with nothing left to retry a
  // failed purge from: not from the list, nor from the next start.
  test('a sign-out whose purge cannot be recorded removes nothing', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation()..refusesRecord = true;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    await check(
      container
          .read(authStateManagerProvider.notifier)
          .signOutAccount('account-a'),
    ).throws<StateError>();

    verifyNever(
      () => storage.removeAccount(
        any(),
        thenActivate: any(named: 'thenActivate'),
      ),
    );
    verifyNever(() => storage.removeInactiveAccount(any()));
    check(isolation.purged).isEmpty();
    check(
      container.read(authStateManagerProvider).requireValue.token,
    ).equals(_tokenA);
  });

  // The account is gone by then; its purge is recorded for the next start.
  test('a sign-out whose purge fails still signs out', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation()
      ..purgeError = StateError('Database locked');
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    var active = 'account-a';
    when(() => storage.getActiveServerId()).thenAnswer((_) async => active);
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => active);
    when(
      () => storage.removeAccount(
        'account-a',
        thenActivate: any(named: 'thenActivate'),
      ),
    ).thenAnswer((_) async {
      active = 'account-b';
      return false;
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    final signedIn = await container
        .read(authStateManagerProvider.notifier)
        .signOutAccount('account-a', thenActivate: 'account-b');

    check(signedIn).isFalse();
    check(isolation.purged).deepEquals(['account-a']);
  });

  test('a merge whose purge fails is still a merge', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation()
      ..purgeError = StateError('Database locked');
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(
      () => storage.mergeActiveAccountInto(
        'account-b',
        expectedSourceAccountId: 'account-a',
        expectedToken: any(named: 'expectedToken'),
      ),
    ).thenAnswer((_) async => true);

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    final merged = await container
        .read(authStateManagerProvider.notifier)
        .mergeActiveAccountInto(
          'account-b',
          expectedSourceAccountId: 'account-a',
        );

    check(merged).isTrue();
    check(isolation.purged).deepEquals(['account-a']);
  });

  test('a merge whose purge cannot be recorded does not happen', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation()..refusesRecord = true;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    final merged = await container
        .read(authStateManagerProvider.notifier)
        .mergeActiveAccountInto(
          'account-b',
          expectedSourceAccountId: 'account-a',
        );

    check(merged).isFalse();
    verifyNever(
      () => storage.mergeActiveAccountInto(
        any(),
        expectedSourceAccountId: any(named: 'expectedSourceAccountId'),
        expectedToken: any(named: 'expectedToken'),
      ),
    );
    check(isolation.purged).isEmpty();
  });

  // The addition a server was saved for ended as it was published: storage
  // puts the previous account's session back and reports it declined.
  test('a server selection storage puts back shows the previous account '
      'again', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(
      () => storage.selectUnauthenticatedServerConfig(
        any(),
        publish: any(named: 'publish'),
        canCommit: any(named: 'canCommit'),
        onRollbackUncertain: any(named: 'onRollbackUncertain'),
        joins: any(named: 'joins'),
        onWriting: any(named: 'onWriting'),
      ),
    ).thenAnswer((invocation) async {
      // Written, then published, then put back: storage says so as its first
      // write begins.
      (invocation.namedArguments[#onWriting] as void Function()?)?.call();
      final publish =
          invocation.namedArguments[#publish] as FutureOr<void> Function();
      await publish();
      return false;
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    await container
        .read(authStateManagerProvider.notifier)
        .selectUnauthenticatedServerConfig(
          const ServerConfig(
            id: 'account-new',
            name: 'New',
            url: 'https://new.example',
          ),
        );

    final after = container.read(authStateManagerProvider).requireValue;
    check(after.token).equals(_tokenA);
    check(after.isAuthenticated).isTrue();
  });

  test('a merge storage declines deletes nothing', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    // A switch landed between the check and the storage lock.
    when(
      () => storage.mergeActiveAccountInto(
        'account-b',
        expectedSourceAccountId: 'account-a',
        expectedToken: any(named: 'expectedToken'),
      ),
    ).thenAnswer((_) async => false);

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    final merged = await container
        .read(authStateManagerProvider.notifier)
        .mergeActiveAccountInto(
          'account-b',
          expectedSourceAccountId: 'account-a',
        );

    check(merged).isFalse();
    check(isolation.purged).isEmpty();
  });

  test('leaving an added account asks no server to end a session', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    // A was added from B and never signed in.
    var active = 'account-a';
    String? token;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => token);
    when(() => storage.getSavedCredentialsStrict())
        .thenAnswer((_) async => null);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => active == 'account-b' ? _userB : null);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId()).thenAnswer((_) async => active);
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => active);
    when(
      () => storage.removePendingAccount(
        'account-a',
        thenActivate: 'account-b',
      ),
    ).thenAnswer((_) async {
      active = 'account-b';
      token = _tokenB;
      return true;
    });
    var serverAsked = 0;
    final workerManager = WorkerManager();
    final api = _LoggingOutApi(workerManager, onLogout: () => serverAsked++);
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    final left = await container
        .read(authStateManagerProvider.notifier)
        .abandonPendingAccount('account-a', thenActivate: 'account-b');

    check(left).isTrue();
    check(serverAsked).equals(0);
    check(isolation.switches).equals(1);
    check(isolation.purged).deepEquals(['account-a']);
    final after = container.read(authStateManagerProvider).requireValue;
    check(after.token).equals(_tokenB);
    check(after.user?.id).equals(_userB.id);
  });

  test('leaving an added account a sign-in reached deletes nothing', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    // The sign-in landed before storage's lock: storage sees its session and
    // refuses to remove the account.
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(
      () => storage.removePendingAccount(
        'account-a',
        thenActivate: 'account-b',
      ),
    ).thenAnswer((_) async => null);

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    final left = await container
        .read(authStateManagerProvider.notifier)
        .abandonPendingAccount('account-a', thenActivate: 'account-b');

    check(left).isFalse();
    check(isolation.purged).isEmpty();
    // Settled back on the account, still signed in, not left loading.
    final after = container.read(authStateManagerProvider).requireValue;
    check(after.isLoading).isFalse();
    check(after.token).equals(_tokenA);
  });

  test('leaving an added account whose purge cannot be recorded removes '
      'nothing', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation()..refusesRecord = true;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    await check(
      container
          .read(authStateManagerProvider.notifier)
          .abandonPendingAccount('account-a', thenActivate: 'account-b'),
    ).throws<StateError>();

    verifyNever(
      () => storage.removePendingAccount(
        any(),
        thenActivate: any(named: 'thenActivate'),
      ),
    );
    check(isolation.switches).equals(0);
    check(
      container.read(authStateManagerProvider).requireValue.token,
    ).equals(_tokenA);
  });

  test('a merge leaves a sign-in started while it looks for the account '
      'alone', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    late final ProviderContainer container;
    Future<void>? newer;
    var looked = false;
    // A sign-in starts while the merge reads the account in use.
    when(() => storage.getActiveServerId()).thenAnswer((_) async {
      if (!looked) {
        looked = true;
        newer = container.read(authStateManagerProvider.notifier).refresh();
      }
      return 'account-a';
    });

    container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);
    looked = false;

    final merged = await container
        .read(authStateManagerProvider.notifier)
        .mergeActiveAccountInto(
          'account-b',
          expectedSourceAccountId: 'account-a',
        );
    await newer;

    check(merged).isFalse();
    verifyNever(
      () => storage.mergeActiveAccountInto(
        any(),
        expectedSourceAccountId: any(named: 'expectedSourceAccountId'),
        expectedToken: any(named: 'expectedToken'),
      ),
    );
    check(isolation.purged).isEmpty();
  });

  // After a password change: signed in again as the same user, the account
  // finds its settings, chats, drafts, notes and unsent changes as they were.
  test("the plain logout keeps the account and what is stored for it",
      () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    final signedOut = <String?>[];
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(
      () => storage.clearActiveAccountAuthDataIf(
        canClear: any(named: 'canClear'),
      ),
    ).thenAnswer(
      (invocation) async =>
          (invocation.namedArguments[#canClear] as bool Function())(),
    );

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'account-a',
            name: 'A',
            url: 'https://a.example',
          ),
        ),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
        hostSignedOutProvider.overrideWithValue(signedOut.add),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await container.read(activeServerProvider.future);
    await _settledAuth(container);

    await container.read(authStateManagerProvider.notifier).logout();

    check(isolation.purgedKeepingRecord).isEmpty();
    check(isolation.purged).isEmpty();
    verifyNever(() => storage.removeAccount(any()));
    // Its posted notifications go, as with any sign-out.
    check(signedOut).deepEquals(['account-a']);
  });

  test('the plain logout signs out of the account stored as active while '
      'the one in use loads', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    final signedOut = <String?>[];
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(
      () => storage.clearActiveAccountAuthDataIf(
        canClear: any(named: 'canClear'),
      ),
    ).thenAnswer(
      (invocation) async =>
          (invocation.namedArguments[#canClear] as bool Function())(),
    );

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        // Still loading when the logout starts.
        activeServerProvider.overrideWith(
          (ref) => Completer<ServerConfig?>().future,
        ),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
        hostSignedOutProvider.overrideWithValue(signedOut.add),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    await container.read(authStateManagerProvider.notifier).logout();

    check(signedOut).deepEquals(['account-a']);
    check(isolation.purgedKeepingRecord).isEmpty();
    check(isolation.purged).isEmpty();
    verifyNever(() => storage.removeAccount(any()));
  });

  // A switch invalidates the account in use, which keeps the one it left
  // as its value until the next resolves.
  test('the plain logout signs out of the account stored as active while '
      'the one in use refreshes', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    final signedOut = <String?>[];
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-b');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-b');
    when(
      () => storage.clearActiveAccountAuthDataIf(
        canClear: any(named: 'canClear'),
      ),
    ).thenAnswer(
      (invocation) async =>
          (invocation.namedArguments[#canClear] as bool Function())(),
    );
    var selected = const ServerConfig(
      id: 'account-a',
      name: 'A',
      url: 'https://a.example',
    );

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => selected),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
        hostSignedOutProvider.overrideWithValue(signedOut.add),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);
    await container.read(activeServerProvider.future);

    await PreferencesStore.put(PreferenceKeys.activeServerId, 'account-b');
    selected = const ServerConfig(
      id: 'account-b',
      name: 'B',
      url: 'https://b.example',
    );
    container.invalidate(activeServerProvider);
    check(container.read(activeServerProvider).value?.id).equals('account-a');
    await container.read(authStateManagerProvider.notifier).logout();

    check(signedOut).deepEquals(['account-b']);
    check(isolation.purgedKeepingRecord).isEmpty();
  });

  test('moving the active account while the plain logout waits for the '
      "server keeps every other account's saved sign-in: the logout clears "
      'only its own account, then the move happens', () async {
    for (final move in ['switch', 'add']) {
      final storage = _Storage();
      var active = 'account-a';
      String? storedToken = _tokenA;
      var cachedUser = _userA;
      var everyAccountCleared = 0;
      final activeCleared = <String>[];
      when(() => storage.getAuthTokenStrict())
          .thenAnswer((_) async => storedToken);
      when(() => storage.getLocalUserWithAvatar())
          .thenAnswer((_) async => cachedUser);
      when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
      when(
        () => storage.saveLocalUserWithAvatar(
          any(),
          avatarUrl: any(named: 'avatarUrl'),
        ),
      ).thenAnswer((_) async {});
      when(() => storage.getActiveServerId()).thenAnswer((_) async => active);
      when(() => storage.getEffectiveActiveServerId())
          .thenAnswer((_) async => active);
      // Every saved account's token and credentials, as a crash recovery
      // clears them.
      when(() => storage.clearAuthData())
          .thenAnswer((_) async => everyAccountCleared++);
      when(
        () => storage.clearActiveAccountAuthDataIf(
          canClear: any(named: 'canClear'),
        ),
      ).thenAnswer((invocation) async {
        final cleared =
            (invocation.namedArguments[#canClear] as bool Function())();
        if (cleared) activeCleared.add(active);
        return cleared;
      });
      when(
        () => storage.switchActiveServer(
          fromServerId: 'account-a',
          toServerId: 'account-b',
        ),
      ).thenAnswer((_) async {
        active = 'account-b';
        storedToken = _tokenB;
        cachedUser = _userB;
        await PreferencesStore.put(PreferenceKeys.activeServerId, 'account-b');
        return true;
      });
      // Adding another server: it becomes the account in use, signed out.
      when(
        () => storage.selectUnauthenticatedServerConfig(
          any(),
          publish: any(named: 'publish'),
          canCommit: any(named: 'canCommit'),
          joins: any(named: 'joins'),
          onRollbackUncertain: any(named: 'onRollbackUncertain'),
          onWriting: any(named: 'onWriting'),
        ),
      ).thenAnswer((invocation) async {
        final canCommit =
            invocation.namedArguments[#canCommit] as bool Function()?;
        if (!(canCommit?.call() ?? true)) return false;
        (invocation.namedArguments[#onWriting] as void Function()?)?.call();
        active = 'account-c';
        storedToken = null;
        await PreferencesStore.put(PreferenceKeys.activeServerId, 'account-c');
        await (invocation.namedArguments[#publish]
            as FutureOr<void> Function())();
        return true;
      });
      final workerManager = WorkerManager();
      final asked = Completer<void>();
      final answered = Completer<void>();
      // The server is asked to end A's session, and answers when told.
      final api = _LoggingOutApi(
        workerManager,
        onLogout: () {
          asked.complete();
          return answered.future;
        },
      );
      addTearDown(() {
        api.dispose();
        workerManager.dispose();
      });
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          activeServerProvider.overrideWith((ref) async => null),
          openWebUiAccountStorageIsolationProvider.overrideWith(
            _RecordingIsolation.new,
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(openWebUiAccountStorageIsolationProvider);
      await _settledAuth(container);
      final auth = container.read(authStateManagerProvider.notifier);

      final loggingOut = auth.logout();
      await asked.future;
      // The account in use moves while the server has not answered yet.
      final moving = move == 'switch'
          ? auth.switchToAccount('account-b')
          : auth.selectUnauthenticatedServerConfig(
              const ServerConfig(
                id: 'account-c',
                name: 'C',
                url: 'https://c.example',
              ),
            );
      await pumpEventQueue();
      answered.complete();
      await loggingOut;
      final moved = await moving;

      check(
        because: '$move: every account signed out',
        everyAccountCleared,
      ).equals(0);
      check(because: move, moved).isTrue();
      // A's sign-in went, and only A's.
      check(because: move, activeCleared).deepEquals(['account-a']);
      if (move == 'switch') {
        final after = await _settledAuth(container);
        check(after.token).equals(_tokenB);
        check(after.status).equals(AuthStatus.authenticated);
      }
      await PreferencesStore.put(PreferenceKeys.activeServerId, 'account-a');
    }
  });

  test('a refresh of the account while its plain logout waits for the server '
      "signs it out without touching any other account's sign-in; started "
      'with the fence set, as after a crash, every sign-in still goes',
      () async {
    final storage = _Storage();
    var everyAccountCleared = 0;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => _tokenA);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => 'account-a');
    when(() => storage.clearAuthData())
        .thenAnswer((_) async => everyAccountCleared++);
    when(
      () => storage.clearActiveAccountAuthDataIf(
        canClear: any(named: 'canClear'),
      ),
    ).thenAnswer(
      (invocation) async =>
          (invocation.namedArguments[#canClear] as bool Function())(),
    );
    final workerManager = WorkerManager();
    final asked = Completer<void>();
    final answered = Completer<void>();
    final api = _LoggingOutApi(
      workerManager,
      onLogout: () {
        asked.complete();
        return answered.future;
      },
    );
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });
    ProviderContainer start() {
      final container = ProviderContainer(
        overrides: [
          optimizedStorageServiceProvider.overrideWithValue(storage),
          apiServiceProvider.overrideWithValue(api),
          activeServerProvider.overrideWith((ref) async => null),
          openWebUiAccountStorageIsolationProvider.overrideWith(
            _RecordingIsolation.new,
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(openWebUiAccountStorageIsolationProvider);
      return container;
    }

    final container = start();
    await _settledAuth(container);
    final auth = container.read(authStateManagerProvider.notifier);
    final loggingOut = auth.logout();
    await asked.future;
    await auth.refresh();
    check(because: 'a refresh signed out every account', everyAccountCleared)
        .equals(0);
    check(container.read(authStateManagerProvider).requireValue.status)
        .equals(AuthStatus.unauthenticated);
    answered.complete();
    await loggingOut;
    check(everyAccountCleared).equals(0);

    // A process that starts with the fence set, as one that died mid-sign-out
    // leaves it: every sign-in goes, as before.
    await PreferencesStore.put(PreferenceKeys.incompleteLogoutFence, true);
    final restarted = start();
    final recovered = await _settledAuth(restarted);
    check(everyAccountCleared).equals(1);
    check(recovered.status).equals(AuthStatus.unauthenticated);
  });

  test('a refresh while a plain logout of no known account waits for the '
      "server signs nobody else out", () async {
    // Nothing is stored as active, and nothing is in use.
    await PreferencesStore.remove(PreferenceKeys.activeServerId);
    final storage = _Storage();
    var everyAccountCleared = 0;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => null);
    when(() => storage.getActiveServerId()).thenAnswer((_) async => null);
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => null);
    when(() => storage.clearAuthData())
        .thenAnswer((_) async => everyAccountCleared++);
    when(
      () => storage.clearActiveAccountAuthDataIf(
        canClear: any(named: 'canClear'),
      ),
    ).thenAnswer(
      (invocation) async =>
          (invocation.namedArguments[#canClear] as bool Function())(),
    );
    final workerManager = WorkerManager();
    final asked = Completer<void>();
    final answered = Completer<void>();
    final api = _LoggingOutApi(
      workerManager,
      onLogout: () {
        asked.complete();
        return answered.future;
      },
    );
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(
          _RecordingIsolation.new,
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await container.read(activeServerProvider.future);
    await _settledAuth(container);
    final auth = container.read(authStateManagerProvider.notifier);

    final loggingOut = auth.logout();
    await asked.future;
    await auth.refresh();
    check(because: 'a refresh signed out every account', everyAccountCleared)
        .equals(0);
    answered.complete();
    await loggingOut;
    check(everyAccountCleared).equals(0);
  });

  test('a sign-out overtaken by a switch leaves the account now in use', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    var active = 'account-a';
    var token = _tokenA;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => token);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => active == 'account-a' ? _userA : _userB);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId()).thenAnswer((_) async => active);
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => active);
    when(() => storage.removeInactiveAccount('account-a'))
        .thenAnswer((_) async => true);
    final workerManager = WorkerManager();
    // A switch to B finishes while the server is asked to end A's session.
    final api = _LoggingOutApi(workerManager, onLogout: () {
      active = 'account-b';
      token = _tokenB;
    });
    addTearDown(() {
      api.dispose();
      workerManager.dispose();
    });

    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    await container
        .read(authStateManagerProvider.notifier)
        .signOutAccount('account-a');

    // B's session was never touched: no boundary, no signed-out B.
    check(isolation.switches).equals(0);
    check(container.read(authStateManagerProvider).requireValue.status)
        .not((it) => it.equals(AuthStatus.unauthenticated));
    check(isolation.purged).deepEquals(['account-a']);
    verify(() => storage.removeInactiveAccount('account-a')).called(1);
  });

  test('a sign-out of an inactive account overtaken by a switch to it '
      'settles tokenless', () async {
    final storage = _Storage();
    final isolation = _RecordingIsolation();
    String? active = 'account-a';
    String? token = _tokenA;
    when(() => storage.getAuthTokenStrict()).thenAnswer((_) async => token);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => active == 'account-b' ? _userB : _userA);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId()).thenAnswer((_) async => active);
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) async => active);
    when(
      () => storage.vaultedSessions(accountIds: any(named: 'accountIds')),
    ).thenAnswer(
      (_) async => [
        (
          config: const ServerConfig(
            id: 'account-b',
            name: 'B',
            url: 'https://b.example',
          ),
          token: _tokenB,
        ),
      ],
    );
    when(
      () => storage.switchActiveServer(
        fromServerId: 'account-a',
        toServerId: 'account-b',
      ),
    ).thenAnswer((_) async {
      active = 'account-b';
      token = _tokenB;
      return true;
    });
    // Storage decides under its own lock whether B is active.
    when(() => storage.removeInactiveAccount('account-b'))
        .thenAnswer((_) async => active != 'account-b');
    when(() => storage.removeAccount('account-b')).thenAnswer((_) async {
      active = null;
      token = null;
      return false;
    });
    late final ProviderContainer container;
    final workerManager = WorkerManager();
    addTearDown(workerManager.dispose);
    // The user switches to B while its vaulted session is ended on the
    // server.
    final api = _LoggingOutApi(
      workerManager,
      serverConfig: const ServerConfig(
        id: 'account-b',
        name: 'B',
        url: 'https://b.example',
      ),
      onLogout: () => container
          .read(authStateManagerProvider.notifier)
          .switchToAccount('account-b'),
    );

    container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
        savedCredentialAuthApiFactoryProvider.overrideWithValue(
          ({required serverConfig, required workerManager}) => api,
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(openWebUiAccountStorageIsolationProvider);
    await _settledAuth(container);

    final signedIn = await container
        .read(authStateManagerProvider.notifier)
        .signOutAccount('account-b');

    // B is gone, so nothing may go on carrying its bearer: the next API
    // client would send it to whichever server is left.
    check(signedIn).isFalse();
    final after = container.read(authStateManagerProvider).requireValue;
    check(after.token).isNull();
    check(after.status).not((it) => it.equals(AuthStatus.authenticated));
    check(container.read(apiAuthTokenMirrorProvider)).isNull();
    check(isolation.switches).equals(2);
    check(isolation.purged).deepEquals(['account-b']);
  });
}

/// The auth state once its first restore has finished. The provider's
/// future resolves on the first published value, which is the restore's own
/// loading state.
/// The auth state once it is no longer loading: awaited as it is
/// published, never polled.
Future<AuthState> _settledAuth(ProviderContainer container) async {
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

final class _Storage extends Mock implements OptimizedStorageService {}

/// Counts the closes of the account database a park asks for.
final class _RecordingDatabaseManager extends DatabaseManager {
  int closes = 0;

  @override
  Future<void> closeActive() async => closes++;
}

final class _RecordingIsolation extends OpenWebUiAccountStorageIsolation {
  int switches = 0;
  final purged = <String>[];
  final purgedKeepingRecord = <String>[];
  final recorded = <String>[];
  bool refusesRecord = false;
  Object? purgeError;

  @override
  Future<void> recordAccountPurge(String accountId) async {
    if (refusesRecord) throw StateError('preferences refused');
    recorded.add(accountId);
  }

  @override
  Future<void> purgeAccount(String accountId, {bool keepsRecord = false}) async {
    (keepsRecord ? purgedKeepingRecord : purged).add(accountId);
    if (purgeError case final error?) throw error;
  }

  /// Follows auth as the real barrier does, so auth telling it about a switch
  /// runs against the same provider graph as in the app.
  @override
  void build() {
    ref.listen(authStateManagerProvider, (_, _) {});
  }

  @override
  void beginAccountSwitch() => switches++;
}

/// An API client whose server logout runs [onLogout] instead of a request.
final class _LoggingOutApi extends ApiService {
  _LoggingOutApi(
    WorkerManager workerManager, {
    required this.onLogout,
    super.serverConfig = const ServerConfig(
      id: 'account-a',
      name: 'A',
      url: 'https://a.example',
    ),
  }) : super(workerManager: workerManager);

  final FutureOr<void> Function() onLogout;

  @override
  Future<void> logout({ApiAuthSnapshot? authSnapshot}) async => onLogout();
}
