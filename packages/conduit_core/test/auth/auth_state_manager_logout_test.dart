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
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/hive_boxes.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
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

  test('a refresh while the sign-out holds the lock, its marker set, clears '
      'nothing more: the marker is read again under the lock', () async {
    await device.twoAccounts();
    final process = await device.start();
    final inHold = device.secure.gate('auth_token_v2');

    final signingOut = process.auth.logout();
    await inHold.reached.future;
    check(device.markerSet).isTrue();
    final refreshing = process.auth.refresh();
    inHold.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;
    await refreshing;

    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    check(device.markerSet).isFalse();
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
    // still asked, once, to end A's session, on a real client built from
    // what was captured: to A, with A's bearer and A's proxy cookie.
    check(device.server.requests).deepEquals([
      (url: 'https://a.example', token: _tokenA, cookie: 'proxy_session=a'),
    ]);
    check(device.server.endpoints).deepEquals(['POST /api/v1/auths/signout']);
    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    check((await process.settled()).token).equals(_tokenB);
    // B's sign-in owns the live session now; A was still signed out here.
    check(device.hostToldSignedOut).deepEquals(['a']);
    await thenRefreshAndSwitchToB(process);
  });

  test('a switch while a renewal is waited for, then a delete failing: every '
      'account is signed out, the marker kept, and the server still told, '
      'with A\'s proxy cookie', () async {
    await device.twoAccounts();
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    await process.auth.switchToAccount('b');
    // A's session is in its vault now; that delete fails.
    device.secure.refusedDeleteKey = 'auth_token_server_v1:a';
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(device.markerSet).isTrue();
    check(process.current.error).isNotNull();
    check(await device.secure.read(key: 'auth_token_v2')).isNull();
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
    check(device.server.requests).deepEquals([
      (url: 'https://a.example', token: _tokenA, cookie: 'proxy_session=a'),
    ]);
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

  test('one delete failing: every saved sign-in is cleared at once, the '
      'marker kept, as a sign-out that cannot finish always ended', () async {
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
    await device.checkSignedOut('a', _tokenA);
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
    check(await device.secure.read(key: 'user_credentials_server_v1:b'))
        .isNull();

    // The next refresh finds the marker: the crash recovery clears (nothing
    // is left) and clears it.
    await process.auth.refresh();
    check((await process.settled()).status).equals(AuthStatus.unauthenticated);
    check(await process.auth.switchToAccount('b')).isFalse();
  });

  test('a full clear that fails partway leaves Tailscale off: its node keys '
      'may be gone, so it never starts again on a copy of them', () async {
    await device.twoAccounts();
    final tailscale = _Tailscale();
    final process = await device.start(tailscale: tailscale);
    await process.container
        .read(tailscaleControllerProvider.notifier)
        .connect();
    check(tailscale.starts).equals(1);
    device.clearAllThrows = true;

    final clearing = process.auth.logoutAndClearAppData(
      keepServerDetails: true,
      beforeClear: () async {},
    );
    await device.server.asked.future;
    device.server.answer.complete();
    await clearing;
    await pumpEventQueue();

    check(tailscale.starts).equals(1);
    check(
      process.container.read(tailscaleControllerProvider).config.enabled,
    ).isFalse();
  });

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

  test('a WebView purge that fails: every saved sign-in is cleared at once, '
      'the marker kept, and the next start purges the WebView', () async {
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
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();

    device.webView.purgeSucceeds = true;
    await device.restart();
    final next = await device.start();
    check(device.webView.pendingPurgesFinished).equals(1);
    check(next.current.status).equals(AuthStatus.unauthenticated);
  });

  test('the process ends inside the sign-out\'s hold, its marker set: the '
      'next start clears every saved sign-in and purges, as a crash in the '
      'clear always did', () async {
    await device.twoAccounts();
    device.webView.holdPurges = Completer<void>();
    final process = await device.start();

    // Inside the hold, the marker set; the process ends here (nothing more
    // of it runs), before the purge, started as the sign-out began, answers.
    final inHold = device.secure.gate('auth_token_v2');
    unawaited(process.auth.logout());
    await inHold.reached.future;
    check(device.markerSet).isTrue();
    check(device.server.endedTokens).isEmpty();

    device.webView.holdPurges = null;
    await device.restart();
    final next = await device.start();
    check(device.webView.pendingPurgesFinished).equals(1);
    check(next.current.status).equals(AuthStatus.unauthenticated);
    check(await device.secure.read(key: 'auth_token_v2')).isNull();
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
  });

  for (final failure in [
    'the purge failing',
    'the purge never answering',
    'a stale copy that will not delete',
    'the saved servers unreadable',
  ]) {
    test('a sign-in that commits during the renewal wait, then $failure: '
        'the sign-out yields to it, as a sign-out always has; it stays '
        'signed in, no marker is left, and A\'s token is ended once', () async {
      await device.twoAccounts();
      if (failure == 'a stale copy that will not delete') {
        await device.secure.write(
          key: 'auth_token_server_v1:a',
          value: _tokenA,
        );
        device.secure.refusedDeleteKey = 'auth_token_server_v1:a';
      }
      final process = await device.start();
      // The purge starts with the sign-out.
      switch (failure) {
        case 'the purge failing':
          device.webView.purgeSucceeds = false;
        case 'the purge never answering':
          device.webView.holdPurges = Completer<void>();
      }
      final renewal = device.holdNextRenewalHold();

      final signingOut = process.auth.logout();
      await renewal.reached.future;
      // A signs in again, with a session of its own.
      check(
        await process.auth.commitPrevalidatedProxySession(
          serverConfig: _serverA,
          token: _tokenNew,
          user: _users[_tokenNew]!,
        ),
      ).isTrue();
      if (failure == 'the saved servers unreadable') {
        device.secure.unreadableKey = 'openwebui_registry_v1';
      }
      renewal.release.complete();
      await device.server.asked.future;
      device.server.answer.complete();
      await signingOut;
      device.secure.unreadableKey = null;

      check(process.current.token).equals(_tokenNew);
      check(process.current.status).equals(AuthStatus.authenticated);
      check(device.markerSet).isFalse();
      check(device.server.endedTokens).deepEquals([_tokenA]);
      await process.auth.refresh();
      final after = await process.settled();
      check(after.token).equals(_tokenNew);
      check(after.status).equals(AuthStatus.authenticated);
      check(await device.secure.read(key: 'auth_token_server_v1:b'))
          .equals(_tokenB);
      // A's own newer sign-in owns the live session: A is signed in here.
      check(device.hostToldSignedOut).isEmpty();
    });
  }

  test('a sign-in to B that commits during the renewal wait: the sign-out '
      'yields to it as main does, touching nothing here, and the server is '
      'still told once', () async {
    await device.twoAccounts();
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    check(
      await process.auth.commitPrevalidatedProxySession(
        serverConfig: _serverB,
        token: _tokenB,
        user: _users[_tokenB]!,
      ),
    ).isTrue();
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(process.current.token).equals(_tokenB);
    check(device.markerSet).isFalse();
    check(device.server.endedTokens).deepEquals([_tokenA]);
    // As main: A's session stays where B's sign-in filed it, and the host is
    // not told A signed out here.
    check(await device.secure.read(key: 'auth_token_server_v1:a'))
        .equals(_tokenA);
    check(device.hostToldSignedOut).isEmpty();
  });

  test('A signs in again during the renewal wait, then Open WebUI is parked: '
      'the old token is ended, and A\'s new sign-in stays', () async {
    await device.twoAccounts();
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    check(
      await process.auth.commitPrevalidatedProxySession(
        serverConfig: _serverA,
        token: _tokenNew,
        user: _users[_tokenNew]!,
      ),
    ).isTrue();
    await process.auth.parkActiveAccount();
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(device.server.endedTokens).deepEquals([_tokenA]);
    check(device.markerSet).isFalse();
    check(await device.secure.read(key: 'auth_token_server_v1:a'))
        .equals(_tokenNew);
    await device.checkKept('b', _tokenB);
  });

  test('a switch already under way when the sign-out begins, then A signs in '
      'again and Open WebUI is parked: A\'s new sign-in stays', () async {
    await device.twoAccounts();
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();
    // The switch holds storage's lock, taking up B's vault: the sign-out
    // begins with no token on the client.
    final inLock = device.secure.gate('auth_token_server_v1:b');

    final switching = process.auth.switchToAccount('b');
    await inLock.reached.future;
    final signingOut = process.auth.logout();
    inLock.release.complete();
    await switching;
    await renewal.reached.future;
    check(
      await process.auth.commitPrevalidatedProxySession(
        serverConfig: _serverA,
        token: _tokenNew,
        user: _users[_tokenNew]!,
      ),
    ).isTrue();
    await process.auth.parkActiveAccount();
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    // The token the switch took off the client, read from A's vault when the
    // sign-out began: ended at the server, and the new one beside it kept.
    check(device.server.endedTokens).deepEquals([_tokenA]);

    check(await device.secure.read(key: 'auth_token_server_v1:a'))
        .equals(_tokenNew);
    check(device.markerSet).isFalse();
  });

  test('B signs in during the renewal wait, then the user switches back to A: '
      'A\'s session, the one the sign-out began with, goes', () async {
    await device.twoAccounts();
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    check(
      await process.auth.commitPrevalidatedProxySession(
        serverConfig: _serverB,
        token: _tokenB,
        user: _users[_tokenB]!,
      ),
    ).isTrue();
    await process.auth.switchToAccount('a');
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a', _tokenA);
    // Nor in memory, though the switch rebuilt the client.
    check(process.current.token).not((it) => it.equals(_tokenA));
    check(process.container.read(apiAuthTokenMirrorProvider))
        .not((it) => it.equals(_tokenA));
    // B's proxy sign-in carries no password; its token is kept.
    final stored = await device.secure.readAll();
    check(
      stored['auth_token_v2'] == _tokenB ||
          stored['auth_token_server_v1:b'] == _tokenB,
    ).isTrue();
    check(device.server.endedTokens).deepEquals([_tokenA]);
  });

  test('a sign-out that could not finish, settled by a later one before its '
      'server answers: it shows no error over the one that finished', () async {
    await device.twoAccounts();
    device.webView.purgeSucceeds = false;
    final process = await device.start();

    final first = process.auth.logout();
    await device.server.asked.future;
    check(device.markerSet).isTrue();
    device.webView.purgeSucceeds = true;
    final secondAsked = device.server.nextCall();
    final second = process.auth.logout();
    (await secondAsked).complete();
    await second;
    check(device.markerSet).isFalse();
    device.server.answer.complete();
    await first;

    check(process.current.error).isNull();
    check(process.current.status).equals(AuthStatus.unauthenticated);
    check(device.markerSet).isFalse();
  });

  test('a sign-out that begins with no client (the server reloading) still '
      'tells the server, from what storage holds for the account', () async {
    await device.twoAccounts();
    final process = await device.start();

    process.container.invalidate(activeServerProvider);
    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(device.server.requests).deepEquals([
      (url: 'https://a.example', token: _tokenA, cookie: 'proxy_session=a'),
    ]);
    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
  });

  test('a sign-out that finishes after one whose purge failed releases the '
      'live cookie fence the failure set', () async {
    await device.twoAccounts();
    device.webView.purgeSucceeds = false;
    final process = await device.start();

    final first = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await first;
    check(process.container.read(incompleteLogoutFenceProvider)).isTrue();

    device.webView.purgeSucceeds = true;
    await process.auth.logout();

    check(device.markerSet).isFalse();
    check(process.container.read(incompleteLogoutFenceProvider)).isFalse();
  });

  test('a switch to B, on another server with the same token string, while A\'s '
      'reply is delayed: B stays signed in, in state, mirror and storage', () async {
    await device.twoAccountsSameToken();
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    await process.auth.switchToAccount('b');
    device.server.answer.complete();
    await signingOut;

    final after = await process.settled();
    check(after.status).equals(AuthStatus.authenticated);
    check(after.token).equals(_tokenA);
    check(process.container.read(apiAuthTokenMirrorProvider)).equals(_tokenA);
    check(await device.storage.getActiveServerId()).equals('b');
    check(await device.secure.read(key: 'auth_token_v2')).equals(_tokenA);
    check(await device.secure.read(key: 'auth_token_server_v1:a')).isNull();
  });

  test('a refresh right after a sign-out finished keeps every other account: '
      'nothing more is written to the marker storage retired', () async {
    await device.twoAccounts();
    final prefs = _GatedPreferences();
    PreferencesStore.debugOverride(prefs);
    // Storage's retirement goes through; any later removal of the marker
    // waits, as a slow preference write would.
    prefs.holdMarkerRemovalsAfter = 1;
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;
    await process.auth.refresh();
    await process.settled();
    prefs.releaseHeld();
    await pumpEventQueue();

    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
  });

  test('a sign-in to B staged, not yet committed, when the sign-out takes the '
      'lock: it is waited for, and B stays signed in', () async {
    await device.twoAccounts();
    final process = await device.start();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    final committing = process.auth
        .commitPrevalidatedProxySession(
          serverConfig: _serverB,
          token: _tokenB,
          user: _users[_tokenB]!,
        )
        .then<Object?>((value) => value, onError: (Object error) => error);
    renewal.release.complete();
    check(await committing).equals(true);
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    final after = await process.settled();
    check(after.status).equals(AuthStatus.authenticated);
    check(after.token).equals(_tokenB);
    check(device.server.endedTokens).deepEquals([_tokenA]);
  });

  test('a host without a WebView has nothing to purge: A goes, and B stays',
      () async {
    await device.twoAccounts();
    device.webView.supported = false;
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(process.current.error).isNull();
    check(device.markerSet).isFalse();
    await device.checkSignedOut('a', _tokenA);
    await device.checkKept('b', _tokenB);
    await thenRefreshAndSwitchToB(process);
  });

  test('a sign-in that commits while the server answers a sign-out that could '
      'not finish keeps its session, and is shown no error', () async {
    await device.twoAccounts();
    device.webView.purgeSucceeds = false;
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.webView.purgeSucceeds = true;
    check(
      await process.auth.commitPrevalidatedProxySession(
        serverConfig: _serverA,
        token: _tokenNew,
        user: _users[_tokenNew]!,
      ),
    ).isTrue();
    device.server.answer.complete();
    await signingOut;

    check(process.current.token).equals(_tokenNew);
    check(process.current.status).equals(AuthStatus.authenticated);
    check(process.current.error).isNull();
    // A's new sign-in owns what the host shows for A: nothing is cleared.
    check(device.hostToldSignedOut).isEmpty();
  });

  test('a sign-out that finds the marker of one before it set clears every '
      'saved sign-in, as the next refresh would have', () async {
    await device.twoAccounts();
    final process = await device.start();
    // A sign-out before this one could not finish.
    await PreferencesStore.put(PreferenceKeys.incompleteLogoutFence, true);

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a', _tokenA);
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
    check(await device.secure.read(key: 'user_credentials_server_v1:b'))
        .isNull();
    check(device.markerSet).isFalse();
    check(device.server.endedTokens).deepEquals([_tokenA]);
  });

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

const _serverA = ServerConfig(
  id: 'a',
  name: 'A',
  url: 'https://a.example',
  // A's proxy session, sent with every request to A.
  customHeaders: {'Cookie': 'proxy_session=a'},
);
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

  /// When set, the next full clear throws once it has cleared.
  var clearAllThrows = false;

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

  /// A and B signed in, A in use, B on another server that issued the same
  /// token string.
  Future<void> twoAccountsSameToken() async {
    await storage.saveServerConfigs([_serverA, _serverB, _serverC]);
    await _signIn(_serverB, _tokenA);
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
  Future<_Process> start({TailscaleRuntimePort? tailscale}) async {
    final container = ProviderContainer(
      overrides: [
        if (tailscale != null)
          tailscaleRuntimePortProvider.overrideWithValue(tailscale),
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
        // The production factories, interceptor and all, with only their
        // transport answered by the server.
        savedCredentialAuthApiFactoryProvider.overrideWith(
          (ref) => _answeredBy(server, savedCredentialAuthApiFactory(ref)),
        ),
        signOutRequestApiFactoryProvider.overrideWith(
          (ref) => _answeredBy(server, signOutRequestApiFactory(ref)),
        ),
        hostSignedOutProvider.overrideWithValue(hostToldSignedOut.add),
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

SavedCredentialAuthApiFactory _answeredBy(
  _Server server,
  SavedCredentialAuthApiFactory factory,
) => ({required serverConfig, required workerManager}) {
  final api = factory(
    serverConfig: serverConfig,
    workerManager: workerManager,
  );
  api.dio.httpClientAdapter = _ServerTransport(server);
  return api;
};

/// Preferences whose removals of the incomplete-sign-out marker after the
/// first [holdMarkerRemovalsAfter] wait until released.
final class _GatedPreferences extends InMemoryKeyValueStore {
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

/// A Tailscale node that counts its starts.
final class _Tailscale implements TailscaleRuntimePort {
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
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() {}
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

  /// Each request a real client sent: its method and path.
  final endpoints = <String>[];

  /// Each sign-out request: where it went, its bearer, and its Cookie.
  final requests = <({String url, String? token, String? cookie})>[];
  Object? failure;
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

  final _Device _device;

  @override
  Future<bool> clearAllIf({
    required bool Function() canClear,
    required bool preserveServerDetails,
  }) async {
    final cleared = await super.clearAllIf(
      canClear: canClear,
      preserveServerDetails: preserveServerDetails,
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
      serverId: serverId,
      webViewPurge: webViewPurge,
      byIdIfNotFound: byIdIfNotFound,
    );
  }
}

/// Browser sign-in, with its first renewal hold held by the device's gate.
final class _Renewals extends BrowserSignInService {
  _Renewals(BrowserAuthPort port, this._device) : super(port: port);

  final _Device _device;

  final _held = <String, Future<void>>{};

  // As the real service: a hold waits for the holds of the same accounts
  // taken before it to be let go.
  @override
  Future<void Function()> holdRenewalsOf(Iterable<String> accountIds) async {
    if (_device.renewalHoldFails) {
      _device.renewalHoldFails = false;
      throw StateError('renewals could not be held');
    }
    final ids = accountIds.toSet();
    final before = [for (final id in ids) ?_held[id]];
    final released = Completer<void>();
    for (final id in ids) {
      _held[id] = released.future;
    }
    final gate = _device._renewalGate;
    _device._renewalGate = null;
    if (gate != null) {
      gate.reached.complete();
      await gate.release.future;
    }
    await Future.wait(before);
    return () {
      if (!released.isCompleted) released.complete();
    };
  }
}

/// The transport of a real client, answered by [_Server]: what the
/// interceptor let through, as sent.
final class _ServerTransport implements HttpClientAdapter {
  _ServerTransport(this._server);

  final _Server _server;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final bearer = options.headers['Authorization'] as String?;
    _server.endpoints.add('${options.method} ${options.uri.path}');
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

/// The secure store, with one read that can be held and one delete that is
/// refused, once.
final class _GatedSecureStore extends InMemorySecureKeyValueStore {
  String? refusedDeleteKey;

  /// Read as failing while set.
  String? unreadableKey;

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
    if (key == unreadableKey) throw StateError('keychain locked');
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

  /// False on a host without a WebView: as the phone's jar, its purge then
  /// answers false, having nothing to clear.
  var supported = true;
  var pendingPurgesFinished = 0;

  /// While set, a full purge does not answer until it completes.
  Completer<void>? holdPurges;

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
