import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/browser_auth_port.dart';
import 'package:conduit_core/ports/cookie_jar_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:drift/native.dart';
import 'package:hive_ce/hive.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A plain sign-out of account A while the user refreshes, switches, adds a
/// server, merges a duplicate, parks Open WebUI, signs out of another
/// account, or the app quits: A ends signed out on this device, no other
/// account loses anything, and a crash anywhere ends the same way. Over the
/// real storage, with the server's answer held.
void main() {
  late _Device device;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await _Device.open();
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  /// After the sign-out: one more refresh and one more switch, to B, which
  /// is signed in; A's sign-in is still nowhere. (Here every account shares
  /// one database, so B's cached user went with A's cache: B is checked by
  /// its settled state, once its token has been checked again.)
  Future<void> thenRefreshAndSwitchToB(_Process process) async {
    final auth = process.auth;
    await auth.refresh();
    await auth.switchToAccount('b');
    final onB = await process.settled();
    check(onB.status).equals(AuthStatus.authenticated);
    check(onB.token).equals(_tokenB);
    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
  }

  test('a refresh while the server answers keeps A signed out', () async {
    await device.twoAccounts();
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    await process.auth.refresh();
    check((await process.settled()).status).equals(AuthStatus.unauthenticated);
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    check(device.server.endedTokens).deepEquals([_tokenA]);
    await thenRefreshAndSwitchToB(process);
  });

  test('a switch while the server answers signs in to B', () async {
    await device.twoAccounts();
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    await process.auth.switchToAccount('b');
    check((await process.settled()).token).equals(_tokenB);
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    check(process.current.token).equals(_tokenB);
    await thenRefreshAndSwitchToB(process);
  });

  test('a switch already under way when the sign-out begins: A goes from '
      'where the switch filed it, and B stays signed in', () async {
    await device.twoAccounts();
    final process = await device.start();
    // The switch holds storage's lock, taking up B's vault.
    final inLock = device.secure.gate('auth_token_server_v1:b');

    final switching = process.auth.switchToAccount('b');
    await inLock.reached.future;
    final signingOut = process.auth.logout();
    inLock.release.complete();
    await switching;
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    // The switch had taken the token off the client: storage's is ended.
    check(device.server.endedTokens).deepEquals([_tokenA]);
    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    check((await process.settled()).token).equals(_tokenB);
    await thenRefreshAndSwitchToB(process);
  });

  test('a switch while a renewal is waited for, before the clear: A goes '
      'from where the switch filed it', () async {
    await device.twoAccounts();
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    await process.auth.switchToAccount('b');
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    // The switch closed the client the sign-out began with: the server is
    // still asked, once, to end A's token.
    check(device.server.endedTokens).deepEquals([_tokenA]);
    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    check((await process.settled()).token).equals(_tokenB);
    await thenRefreshAndSwitchToB(process);
  });

  for (final beforeClear in [true, false]) {
    test(
      'a server added ${beforeClear ? 'before the clear' : 'while the '
                'server answers'}: it is in use, signed out, and A goes',
      () async {
        await device.twoAccounts();
        final process = await device.start();
        final renewal = beforeClear ? device.holdNextRenewalHold() : null;

        final signingOut = process.auth.logout();
        if (renewal != null) {
          await renewal.reached.future;
        } else {
          await device.server.asked.future;
        }
        check(await process.auth.selectUnauthenticatedServerConfig(_serverC))
            .isTrue();
        renewal?.release.complete();
        await device.server.asked.future;
        device.server.answer.complete();
        await signingOut;

        await device.checkSignedOut('a', _tokenA);
        await device.checkKept('b', _tokenB);
        check(await device.storage.getActiveServerId()).equals('c');
        await thenRefreshAndSwitchToB(process);
      },
    );
  }

  test('a merge before the clear: the session goes from the account it was '
      'merged into, and nothing of B', () async {
    await device.duplicateAccounts();
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    check(
      await process.auth.mergeActiveAccountInto(
        'a',
        expectedSourceAccountId: 'a-new',
        expectedToken: _tokenNew,
      ),
    ).isTrue();
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a', _tokenNew);
    await device.checkKept('b', _tokenB);
    check(device.server.endedTokens).deepEquals([_tokenNew]);
    await process.auth.refresh();
    await process.auth.switchToAccount('b');
    check((await process.settled()).token).equals(_tokenB);
    await device.checkSignedOut('a', _tokenNew);
  });

  test('a merge after the clear moves nothing: the account it would merge '
      'into keeps its own session', () async {
    await device.duplicateAccounts();
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    check(
      await process.auth.mergeActiveAccountInto(
        'a',
        expectedSourceAccountId: 'a-new',
        expectedToken: _tokenNew,
      ),
    ).isFalse();
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a-new', _tokenNew);
    await device.checkKept('a', _tokenA);
    await device.checkKept('b', _tokenB);
  });

  for (final beforeClear in [true, false]) {
    test('Open WebUI parked ${beforeClear ? 'before the clear' : 'while the '
                  'server answers'}: A goes, and coming back to A it is signed '
        'out', () async {
      await device.twoAccounts();
      final process = await device.start();
      final renewal = beforeClear ? device.holdNextRenewalHold() : null;

      final signingOut = process.auth.logout();
      if (renewal != null) {
        await renewal.reached.future;
      } else {
        await device.server.asked.future;
      }
      await process.auth.parkActiveAccount();
      renewal?.release.complete();
      await device.server.asked.future;
      device.server.answer.complete();
      await signingOut;

      await device.checkSignedOut('a', _tokenA);
      await device.checkKept('b', _tokenB);
      check(await process.auth.switchToAccount('a')).isFalse();
      check((await process.settled()).status)
          .equals(AuthStatus.unauthenticated);
      await thenRefreshAndSwitchToB(process);
    });
  }

  test('one delete failing: A stays signed out here, nothing else is '
      'cleared, and the next start finishes the clear', () async {
    await device.twoAccounts();
    device.secure.refusedDeleteKey = 'auth_token_server_v1:a';
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(process.current.status).equals(AuthStatus.unauthenticated);
    check(process.current.error).isNotNull();
    check(device.markerSet).isTrue();
    await process.auth.refresh();
    check((await process.settled()).status).equals(AuthStatus.unauthenticated);
    await process.auth.switchToAccount('b');
    check((await process.settled()).token).equals(_tokenB);
    check(await process.auth.switchToAccount('a')).isFalse();
    check((await process.settled()).status).equals(AuthStatus.unauthenticated);
    await device.checkKept('b', _tokenB);

    await device.restart();
    await device.start();
    check(await device.secure.read(key: 'auth_token_server_v1:a')).isNull();
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
    check(device.markerSet).isFalse();
  });

  for (final failedFirst in [true, false]) {
    test('two sign-outs overlapping, the first failing to clear '
        '(${failedFirst ? 'it ends first' : 'the other ends first'}): the '
        'marker stays, this process clears nothing else, and the next start '
        'finishes the clear', () async {
      await device.twoAccounts();
      device.secure.refusedDeleteKey = 'auth_token_server_v1:a';
      final process = await device.start();

      final signingOutA = process.auth.logout();
      await device.server.asked.future;
      if (failedFirst) {
        device.server.answer.complete();
        await signingOutA;
      }
      await process.auth.switchToAccount('b');
      check((await process.settled()).token).equals(_tokenB);
      final asked = device.server.nextCall();
      final signingOutB = process.auth.logout();
      final answerB = await asked;
      answerB.complete();
      await signingOutB;
      if (!failedFirst) {
        device.server.answer.complete();
        await signingOutA;
      }

      check(device.markerSet).isTrue();
      await device.checkSignedOut('b', _tokenB);
      await process.auth.refresh();
      check(await process.auth.switchToAccount('a')).isFalse();
      check((await process.settled()).status)
          .equals(AuthStatus.unauthenticated);

      await device.restart();
      await device.start();
      check(await device.secure.read(key: 'auth_token_server_v1:a')).isNull();
      check(device.markerSet).isFalse();
    });
  }

  test('a crash after the clear, before the server answers: the next start '
      'finds A signed out and B as it was', () async {
    await device.twoAccounts();
    final process = await device.start();

    unawaited(process.auth.logout());
    await device.server.asked.future;
    await device.restart();
    final next = await device.start();

    check(next.current.status).equals(AuthStatus.unauthenticated);
    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    await thenRefreshAndSwitchToB(next);
  });

  test('a crash in the clear: the next start clears every saved sign-in, '
      'as before', () async {
    await device.twoAccounts();
    await PreferencesStore.put(PreferenceKeys.incompleteLogoutFence, true);

    final next = await device.start();

    check(next.current.status).equals(AuthStatus.unauthenticated);
    check(await device.secure.read(key: 'auth_token_v2')).isNull();
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
    check(device.markerSet).isFalse();
  });

  test('a server that cannot be reached changes nothing here: A is signed '
      'out, and B as it was', () async {
    await device.twoAccounts();
    device.server.failure = const SocketException('unreachable');
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(process.current.status).equals(AuthStatus.unauthenticated);
    check(process.current.error).isNull();
    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    check(device.markerSet).isFalse();
    await thenRefreshAndSwitchToB(process);
  });

  for (final beforeClear in [true, false]) {
    test('a sign-in that commits the same token '
        '${beforeClear ? 'before the clear' : 'while the server answers'} '
        'is not left stored: the server has ended it', () async {
      await device.twoAccounts();
      final process = await device.start();
      final renewal = beforeClear ? device.holdNextRenewalHold() : null;

      final signingOut = process.auth.logout();
      if (renewal != null) {
        await renewal.reached.future;
      } else {
        await device.server.asked.future;
      }
      // A server that issues the same bearer again, to the same user.
      await process.auth
          .commitPrevalidatedProxySession(
            serverConfig: _serverA,
            token: _tokenA,
            user: _users[_tokenA]!,
          )
          .then<Object?>((_) => null, onError: (Object error) => error);
      renewal?.release.complete();
      await device.server.asked.future;
      device.server.answer.complete();
      await signingOut;

      check(process.current.token).not((it) => it.equals(_tokenA));
      await device.checkSignedOut('a', _tokenA);
      await process.auth.refresh();
      final after = await process.settled();
      check(after.token).not((it) => it.equals(_tokenA));
      check(device.markerSet).isFalse();
      await thenRefreshAndSwitchToB(process);
    });
  }

  test('a clear that failed is not forgotten when another account signs in: '
      'after a restart, A cannot come back', () async {
    await device.twoAccounts();
    // A copy of A's session left in its vault by a move cut short, and A's
    // browser sign-in session, which the Keychain will not let go of in
    // this process.
    await device.secure.write(key: 'auth_token_server_v1:a', value: _tokenA);
    device.secure.alwaysRefusedDeleteKey = 'browser_sign_in_session_v1:a';
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;
    check(device.markerSet).isTrue();

    // B signs in afresh.
    await process.auth.switchToAccount('b');
    check(
      await process.auth.commitPrevalidatedProxySession(
        serverConfig: _serverB,
        token: _tokenB,
        user: _users[_tokenB]!,
      ),
    ).isTrue();
    check(process.current.token).equals(_tokenB);
    check(
      because: 'the marker went with A unfinished',
      device.markerSet,
    ).isTrue();

    device.secure.alwaysRefusedDeleteKey = null;
    await device.restart();
    final next = await device.start();
    check(next.current.token).not((it) => it.equals(_tokenA));
    check(await next.auth.switchToAccount('a')).isFalse();
    check((await next.settled()).token).not((it) => it.equals(_tokenA));
    check(await device.secure.read(key: 'auth_token_server_v1:a')).isNull();
  });

  test(
    'a clear that failed is finished by another account signing in once '
    'it can be: the marker goes, and after a restart B is kept and A gone',
    () async {
      await device.twoAccounts();
      await device.secure.write(key: 'auth_token_server_v1:a', value: _tokenA);
      device.secure.alwaysRefusedDeleteKey = 'browser_sign_in_session_v1:a';
      final process = await device.start();

      final signingOut = process.auth.logout();
      await device.server.asked.future;
      device.server.answer.complete();
      await signingOut;
      check(device.markerSet).isTrue();

      // The Keychain lets go; B signs in afresh, and its commit finishes A's.
      device.secure.alwaysRefusedDeleteKey = null;
      await process.auth.switchToAccount('b');
      check(
        await process.auth.commitPrevalidatedProxySession(
          serverConfig: _serverB,
          token: _tokenB,
          user: _users[_tokenB]!,
        ),
      ).isTrue();
      check(device.markerSet).isFalse();

      await device.restart();
      final next = await device.start();
      check(next.current.token).equals(_tokenB);
      await device.checkSignedOut('a', _tokenA);
    },
  );

  test('a WebView purge that fails keeps the marker: the next start purges '
      'the WebView before anything, and clears', () async {
    await device.twoAccounts();
    device.webView.purgeSucceeds = false;
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(process.current.error).isNotNull();
    check(device.markerSet).isTrue();
    await device.checkSignedOut('a', _tokenA);

    device.webView.purgeSucceeds = true;
    await device.restart();
    final next = await device.start();
    check(device.webView.pendingPurgesFinished).equals(1);
    check(next.current.status).equals(AuthStatus.unauthenticated);
    // Cleared as after a crash: every saved sign-in, B's too.
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
  });

  test('a purge that fails, then another sign-out whose purge succeeds: a '
      'refresh then keeps every other account signed in', () async {
    await device.twoAccounts();
    device.webView.purgeSucceeds = false;
    final process = await device.start();

    final first = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await first;
    check(device.markerSet).isTrue();

    // A, signed out, is signed out of again; this time the purge succeeds.
    device.webView.purgeSucceeds = true;
    final asked = device.server.nextCall();
    final second = process.auth.logout();
    (await asked).complete();
    await second;
    await process.auth.refresh();
    await process.settled();

    await device.checkKept('b', _tokenB);
    await process.auth.switchToAccount('b');
    check((await process.settled()).token).equals(_tokenB);
  });

  for (final lets in [false, true]) {
    test('the account signing in again keeps nothing its failed clear left '
        '(${lets ? 'the Keychain lets go' : 'still refused'})', () async {
      await device.twoAccounts();
      // A stale copy of A's saved password in its vault, which the Keychain
      // will not let go of.
      await device.secure.write(
        key: 'user_credentials_server_v1:a',
        value: await device.secure.read(key: 'user_credentials_v2'),
      );
      device.secure.alwaysRefusedDeleteKey = 'user_credentials_server_v1:a';
      final process = await device.start();

      final signingOut = process.auth.logout();
      await device.server.asked.future;
      device.server.answer.complete();
      await signingOut;
      check(device.markerSet).isTrue();

      // A signs in again, with no password saved this time.
      if (lets) device.secure.alwaysRefusedDeleteKey = null;
      check(
        await process.auth.commitPrevalidatedProxySession(
          serverConfig: _serverA,
          token: _tokenNew,
          user: _users[_tokenNew]!,
        ),
      ).isTrue();
      check(
        because: 'the leftover still stands',
        device.markerSet,
      ).equals(!lets);

      device.secure.alwaysRefusedDeleteKey = null;
      await device.restart();
      await device.start();
      check(await device.secure.read(key: 'user_credentials_server_v1:a'))
          .isNull();
    });
  }

  test('a hold of renewals that fails still lets the clear run', () async {
    await device.twoAccounts();
    device.renewalHoldFails = true;
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    await thenRefreshAndSwitchToB(process);
  });

  test('a storage call that gives way fails safe: the marker is kept, and a '
      'refresh does not sign A back in', () async {
    await device.twoAccounts();
    device.signOutThrows = true;
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(device.markerSet).isTrue();
    await process.auth.refresh();
    final after = await process.settled();
    check(after.status).not((it) => it.equals(AuthStatus.authenticated));
    await device.checkSignedOut('a', _tokenA);
  });
}

// Shaped like JWTs so the stored-token fast path accepts them.
const _tokenA = 'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImEifQ.signature-for-account-a';
const _tokenB = 'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImIifQ.signature-for-account-b';
const _tokenNew =
    'eyJhbGciOiJIUzI1NiJ9.eyJpZCI6ImEyIn0.signature-for-a-second-sign-in';

const _users = {
  _tokenA: User(
    id: 'user-a',
    username: 'a',
    email: 'a@example.test',
    role: 'user',
  ),
  _tokenNew: User(
    id: 'user-a',
    username: 'a',
    email: 'a@example.test',
    role: 'user',
  ),
  _tokenB: User(
    id: 'user-b',
    username: 'b',
    email: 'b@example.test',
    role: 'user',
  ),
};

const _serverA = ServerConfig(id: 'a', name: 'A', url: 'https://a.example');
const _serverB = ServerConfig(id: 'b', name: 'B', url: 'https://b.example');
const _serverC = ServerConfig(id: 'c', name: 'C', url: 'https://c.example');
// A second account on A's server, signed in to as A's user again.
const _serverANew = ServerConfig(
  id: 'a-new',
  name: 'A',
  url: 'https://a.example',
);

/// One device: its stores outlive a process, its storage service does not.
final class _Device {
  _Device._(this._dir, this._boxes, this._database, this._workers);

  final Directory _dir;
  final HiveBoxes _boxes;
  final AppDatabase _database;
  final WorkerManager _workers;
  final secure = _GatedSecureStore();
  final server = _Server();
  final _processes = <ProviderContainer>[];
  late OptimizedStorageService storage = _newStorage();
  _Gate? _renewalGate;

  static Future<_Device> open() async {
    final dir = await Directory.systemTemp.createTemp('logout-test');
    Hive.init(dir.path);
    final boxes = HiveBoxes(
      preferences: await Hive.openBox<dynamic>(HiveBoxNames.preferences),
      caches: await Hive.openBox<dynamic>(HiveBoxNames.caches),
      attachmentQueue: await Hive.openBox<dynamic>(
        HiveBoxNames.attachmentQueue,
      ),
      metadata: await Hive.openBox<dynamic>(HiveBoxNames.metadata),
    );
    return _Device._(
      dir,
      boxes,
      AppDatabase(NativeDatabase.memory()),
      WorkerManager(maxConcurrentTasks: 1),
    );
  }

  /// The shared WebView's cookie store; one per device, across processes.
  final webView = _WebView();

  /// When set, the next sign-out's storage call throws before it clears.
  var signOutThrows = false;

  /// When set, the next hold of browser renewals fails.
  var renewalHoldFails = false;

  OptimizedStorageService _newStorage() => _Storage(
    this,
    database: () => _database,
    secureStorage: secure,
    boxes: _boxes,
    workerManager: _workers,
  );

  bool get markerSet =>
      PreferencesStore.getBool(PreferenceKeys.incompleteLogoutFence) == true;

  /// The next hold of browser renewals waits until released: a renewal
  /// running when the sign-out began.
  _Gate holdNextRenewalHold() => _renewalGate = _Gate();

  Future<void> _signIn(ServerConfig server, String token) async {
    await storage.setActiveServerId(server.id);
    await storage.saveAuthToken(token);
    await storage.saveCredentials(
      serverId: server.id,
      username: 'user-${server.id}',
      password: 'pw-${server.id}',
    );
    await storage.bindAccountUser(server.id, _users[token]!.id);
    await storage.saveLocalUser(_users[token]);
  }

  /// A and B signed in, each with a saved password; A in use. (The start-up
  /// sweep drops a browser sign-in session no browser sign-in saved; storage's
  /// own tests cover those sessions.)
  Future<void> twoAccounts() async {
    await storage.saveServerConfigs([_serverA, _serverB, _serverC]);
    await _signIn(_serverB, _tokenB);
    await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
    await _signIn(_serverA, _tokenA);
  }

  /// A signed in, B signed in, and A's user signed in to again as a new
  /// account on A's server, in use: a duplicate to merge into A.
  Future<void> duplicateAccounts() async {
    await storage.saveServerConfigs([_serverA, _serverB, _serverANew]);
    await _signIn(_serverB, _tokenB);
    await storage.switchActiveServer(fromServerId: 'b', toServerId: 'a');
    await _signIn(_serverA, _tokenA);
    await storage.switchActiveServer(fromServerId: 'a', toServerId: 'a-new');
    await _signIn(_serverANew, _tokenNew);
  }

  /// A process: a fresh container over this device's storage.
  Future<_Process> start() async {
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        apiServiceProvider.overrideWith((ref) {
          final active = ref.watch(activeServerProvider).asData?.value;
          if (active == null) return null;
          final api = _Api(
            active,
            _workers,
            server,
            authToken: ref.watch(apiAuthTokenMirrorProvider),
          );
          ref.onDispose(api.dispose);
          return api;
        }),
        savedCredentialAuthApiFactoryProvider.overrideWithValue(
          ({required serverConfig, required workerManager}) =>
              _Api(serverConfig, workerManager, server),
        ),
        browserSignInServiceProvider.overrideWith(
          (ref) => _Renewals(ref.watch(browserAuthPortProvider), this),
        ),
        openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
        databaseManagerProvider.overrideWithValue(_Databases()),
        cookieJarProvider.overrideWithValue(webView),
      ],
    );
    _processes.add(container);
    container.read(openWebUiAccountStorageIsolationProvider);
    final process = _Process(container);
    await process.settled();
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

final class _Process {
  _Process(this.container);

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

/// A point a test waits to be reached, and holds until released.
final class _Gate {
  final reached = Completer<void>();
  final release = Completer<void>();
}

/// The server: its sign-out answer is held until [answer] completes, then
/// fails with [failure] if one is set.
final class _Server {
  final asked = Completer<void>();
  final answer = Completer<void>();
  final endedTokens = <String?>[];
  Object? failure;
  Completer<Completer<void>>? _next;

  /// The answer of the next sign-out call after the first, once asked.
  Future<Completer<void>> nextCall() => (_next = Completer()).future;

  Future<void> signOut(String? token) async {
    endedTokens.add(token);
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
/// to [_Server], without a network.
final class _Api extends ApiService {
  _Api(
    ServerConfig config,
    WorkerManager workers,
    this._server, {
    super.authToken,
  }) : super(serverConfig: config, workerManager: workers);

  final _Server _server;

  @override
  Future<User> getCurrentUser({
    bool suppressAuthFailureNotification = false,
    String? candidateAuthToken,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final user = _users[candidateAuthToken ?? authToken];
    if (user == null) throw StateError('unknown token');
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
    return _server.signOut(authToken);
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

  final _Device _device;

  @override
  Future<SignOutSessionResult> signOutSession({
    required String? accountId,
    required String? token,
    required bool Function() newerSessionCommitted,
    required Future<bool> Function() markIncomplete,
    required Future<bool> Function() retireMarker,
    bool byIdIfNotFound = true,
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
      byIdIfNotFound: byIdIfNotFound,
    );
  }
}

/// Browser sign-in, with its first renewal hold held by the device's gate.
final class _Renewals extends BrowserSignInService {
  _Renewals(BrowserAuthPort port, this._device) : super(port: port);

  final _Device _device;

  @override
  Future<void Function()> holdRenewalsOf(Iterable<String> accountIds) async {
    if (_device.renewalHoldFails) {
      _device.renewalHoldFails = false;
      throw StateError('renewals could not be held');
    }
    final gate = _device._renewalGate;
    _device._renewalGate = null;
    if (gate != null) {
      gate.reached.complete();
      await gate.release.future;
    }
    return () {};
  }
}

/// The secure store, with one read that can be held and one delete that is
/// refused, once.
final class _GatedSecureStore extends InMemorySecureKeyValueStore {
  String? refusedDeleteKey;

  /// Refused every time, until cleared.
  String? alwaysRefusedDeleteKey;
  String? _gatedKey;
  _Gate? _gate;

  _Gate gate(String key) {
    _gatedKey = key;
    return _gate = _Gate();
  }

  @override
  Future<String?> read({required String key}) async {
    final gate = _gate;
    if (gate != null && key == _gatedKey) {
      _gate = null;
      gate.reached.complete();
      await gate.release.future;
    }
    return super.read(key: key);
  }

  @override
  Future<void> delete({required String key}) {
    if (key == alwaysRefusedDeleteKey) {
      throw StateError('keychain refused $key');
    }
    if (key == refusedDeleteKey) {
      refusedDeleteKey = null;
      throw StateError('keychain refused $key');
    }
    return super.delete(key: key);
  }
}

/// The shared WebView's cookie store, whose purge can fail.
final class _WebView implements CookieJarPort {
  var purgeSucceeds = true;
  var pendingPurgesFinished = 0;

  @override
  bool get isSupported => true;

  @override
  Future<bool> clearAll() async => purgeSucceeds;

  @override
  Future<bool> completePendingClear() async {
    pendingPurgesFinished++;
    return purgeSucceeds;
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
