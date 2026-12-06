import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _users = {
  'account-a': User(
    id: 'user-a',
    username: 'a',
    email: 'a@example.test',
    role: 'user',
  ),
  'account-b': User(
    id: 'user-b',
    username: 'b',
    email: 'b@example.test',
    role: 'user',
  ),
};

// Shaped like JWTs so the stored-token fast path accepts them.
const _tokenA = 'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImEifQ.signature-for-account-a';
const _tokenB = 'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImIifQ.signature-for-account-b';

/// A plain logout (one account) that waits for the server's answer while
/// the account in use moves, or is refreshed: it signs out the account it was
/// asked for and no other, and its incomplete-logout fence is never taken for
/// a crash, then or after.
void main() {
  setUpAll(() {
    registerFallbackValue(_users['account-a']!);
    registerFallbackValue(
      const ServerConfig(id: 'fallback', name: 'F', url: 'https://f.example'),
    );
  });

  setUp(() {
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({PreferenceKeys.activeServerId: 'account-a'}),
    );
  });

  tearDown(PreferencesStore.debugReset);

  for (final move in ['switch while held', 'switch already started', 'add']) {
    test('moving the account in use during a plain logout ($move) signs out '
        'only the account asked for; the one moved to stays as it was; and '
        'after the logout no read takes its fence for a crash', () async {
      final rig = _Rig()
        ..tokens.addAll({'account-a': _tokenA, 'account-b': _tokenB});
      // For the switch already started: its first read of the account in use
      // waits until the logout has begun.
      final switchRead = Completer<void>();
      if (move == 'switch already started') rig.heldActiveRead = switchRead;
      final container = rig.start();
      await _settledAuth(container);
      final auth = container.read(authStateManagerProvider.notifier);

      Future<bool>? moving;
      if (move == 'switch already started') {
        moving = auth.switchToAccount('account-b');
        await pumpEventQueue();
      }
      final loggingOut = auth.logout();
      await rig.asked.future;
      if (move == 'switch already started') {
        switchRead.complete();
      } else if (move == 'switch while held') {
        moving = auth.switchToAccount('account-b');
      } else {
        moving = auth.selectUnauthenticatedServerConfig(
          const ServerConfig(
            id: 'account-c',
            name: 'C',
            url: 'https://c.example',
          ),
        );
      }
      await pumpEventQueue();
      rig.answered.complete();
      await loggingOut;
      check(because: move, await moving!).isTrue();

      check(
        because: '$move: every account signed out',
        rig.everyAccountCleared,
      ).equals(0);
      // A's sign-in went, and only A's: B's is still saved.
      check(because: move, rig.tokens.keys).deepEquals(['account-b']);
      if (move != 'add') {
        final after = await _settledAuth(container);
        check(after.token).equals(_tokenB);
        check(after.status).equals(AuthStatus.authenticated);
      }

      // After the logout: one more refresh, and one more switch to a saved
      // account. Neither takes the fence for a crash.
      check(because: '$move: fence left set', _fenceSet(container)).isFalse();
      await auth.refresh();
      check(await auth.switchToAccount('account-b')).isTrue();
      check(
        because: '$move: a later read took the fence for a crash',
        rig.everyAccountCleared,
      ).equals(0);
      check(rig.tokens.keys).deepEquals(['account-b']);
    });
  }

  test('a refresh of the account while its plain logout waits for the server '
      "signs it out without touching any other account's sign-in, and after "
      'the logout no read takes its fence for a crash; started with the fence '
      'set, as after a crash, every sign-in still goes', () async {
    final rig = _Rig()
      ..tokens.addAll({'account-a': _tokenA, 'account-b': _tokenB});
    final container = rig.start();
    await _settledAuth(container);
    final auth = container.read(authStateManagerProvider.notifier);

    final loggingOut = auth.logout();
    await rig.asked.future;
    await auth.refresh();
    check(
      because: 'a refresh signed out every account',
      rig.everyAccountCleared,
    ).equals(0);
    check(container.read(authStateManagerProvider).requireValue.status)
        .equals(AuthStatus.unauthenticated);
    rig.answered.complete();
    await loggingOut;
    check(rig.tokens.keys).deepEquals(['account-b']);

    check(because: 'fence left set', _fenceSet(container)).isFalse();
    await auth.refresh();
    check(await auth.switchToAccount('account-b')).isTrue();
    check(
      because: 'a later read took the fence for a crash',
      rig.everyAccountCleared,
    ).equals(0);
    check(rig.tokens.keys).deepEquals(['account-b']);

    // A process that starts with the fence set, as one that died mid-sign-out
    // leaves it: every sign-in goes, as before.
    await PreferencesStore.put(PreferenceKeys.incompleteLogoutFence, true);
    final recovered = await _settledAuth(rig.start());
    check(rig.everyAccountCleared).equals(1);
    check(recovered.status).equals(AuthStatus.unauthenticated);
  });

  test('a refresh while a plain logout of no known account waits for the '
      'server signs nobody out, and after it no read takes its fence for a '
      'crash', () async {
    // Nothing is stored as active, and nothing is in use.
    await PreferencesStore.remove(PreferenceKeys.activeServerId);
    final rig = _Rig()..active = null;
    rig.tokens['account-b'] = _tokenB;
    final container = rig.start();
    await container.read(activeServerProvider.future);
    await _settledAuth(container);
    final auth = container.read(authStateManagerProvider.notifier);

    final loggingOut = auth.logout();
    await rig.asked.future;
    await auth.refresh();
    check(
      because: 'a refresh signed out every account',
      rig.everyAccountCleared,
    ).equals(0);
    rig.answered.complete();
    await loggingOut;

    check(because: 'fence left set', _fenceSet(container)).isFalse();
    await auth.refresh();
    check(await auth.switchToAccount('account-b')).isTrue();
    check(
      because: 'a later read took the fence for a crash',
      rig.everyAccountCleared,
    ).equals(0);
    check(rig.tokens.keys).deepEquals(['account-b']);
  });
}

/// Storage holding one saved token per account, and a server whose answer to
/// the logout is held until [answered] completes.
final class _Rig {
  final storage = _Storage();
  final tokens = <String, String>{};
  String? active = 'account-a';
  var everyAccountCleared = 0;
  final asked = Completer<void>();
  final answered = Completer<void>();

  /// While set, the next read of the account in use waits for it.
  Completer<void>? heldActiveRead;

  _Rig() {
    Future<String?> activeRead() async {
      final held = heldActiveRead;
      if (held != null) {
        heldActiveRead = null;
        await held.future;
      }
      return active;
    }

    when(() => storage.getAuthTokenStrict())
        .thenAnswer((_) async => tokens[active]);
    when(() => storage.getLocalUserWithAvatar())
        .thenAnswer((_) async => _users[active]);
    when(() => storage.saveLocalUser(any())).thenAnswer((_) async {});
    when(
      () => storage.saveLocalUserWithAvatar(
        any(),
        avatarUrl: any(named: 'avatarUrl'),
      ),
    ).thenAnswer((_) async {});
    when(() => storage.getActiveServerId()).thenAnswer((_) async => active);
    when(() => storage.getEffectiveActiveServerId())
        .thenAnswer((_) => activeRead());
    // Every saved account's token and credentials, as a crash recovery
    // clears them.
    when(() => storage.clearAuthData()).thenAnswer((_) async {
      everyAccountCleared++;
      tokens.clear();
    });
    when(
      () => storage.clearAccountAuthDataIf(
        accountId: any(named: 'accountId'),
        canClear: any(named: 'canClear'),
      ),
    ).thenAnswer((invocation) async {
      final account = invocation.namedArguments[#accountId] as String;
      final canClear =
          invocation.namedArguments[#canClear] as bool Function(bool);
      if (!canClear(account == active)) return false;
      tokens.remove(account);
      return true;
    });
    when(
      () => storage.clearActiveAccountAuthDataIf(
        canClear: any(named: 'canClear'),
      ),
    ).thenAnswer((invocation) async {
      if (!(invocation.namedArguments[#canClear] as bool Function())()) {
        return false;
      }
      tokens.remove(active);
      return true;
    });
    when(
      () => storage.switchActiveServer(
        fromServerId: any(named: 'fromServerId'),
        toServerId: any(named: 'toServerId'),
      ),
    ).thenAnswer((invocation) async {
      active = invocation.namedArguments[#toServerId] as String;
      await PreferencesStore.put(PreferenceKeys.activeServerId, active!);
      return tokens.containsKey(active);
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
      final config = invocation.positionalArguments.first as ServerConfig;
      active = config.id;
      await PreferencesStore.put(PreferenceKeys.activeServerId, config.id);
      await (invocation.namedArguments[#publish]
          as FutureOr<void> Function())();
      return true;
    });
  }

  /// A process: a fresh container over the same storage and server.
  ProviderContainer start() {
    final workerManager = WorkerManager();
    final api = _LoggingOutApi(
      workerManager,
      onLogout: () {
        if (!asked.isCompleted) asked.complete();
        return answered.future;
      },
    );
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
      ],
    );
    addTearDown(() {
      container.dispose();
      api.dispose();
      workerManager.dispose();
    });
    container.read(openWebUiAccountStorageIsolationProvider);
    return container;
  }
}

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

/// Whether the incomplete-logout fence is set, in memory or stored: what a
/// later read would take for a crash.
bool _fenceSet(ProviderContainer container) =>
    container.read(incompleteLogoutFenceProvider) ||
    container.read(incompleteLogoutFenceProvider.notifier).desiredSuppressed ||
    PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence) == true;

final class _Storage extends Mock implements OptimizedStorageService {}

/// Follows auth as the real barrier does.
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

/// An API client whose server logout runs [onLogout] instead of a request.
final class _LoggingOutApi extends ApiService {
  _LoggingOutApi(WorkerManager workerManager, {required this.onLogout})
    : super(
        workerManager: workerManager,
        serverConfig: const ServerConfig(
          id: 'account-a',
          name: 'A',
          url: 'https://a.example',
        ),
      );

  final FutureOr<void> Function() onLogout;

  @override
  Future<void> logout({ApiAuthSnapshot? authSnapshot}) async => onLogout();
}
