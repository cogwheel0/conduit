import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../support/sign_out_device.dart';

/// A plain sign-out of account A while the user refreshes, switches, adds a
/// server, merges a duplicate, parks Open WebUI, signs out of another
/// account, or the app quits: A ends signed out on this device, no other
/// account loses anything, and a crash anywhere ends the same way. Over the
/// real storage, with the server's answer held.
void main() {
  late SignOutDevice device;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open();
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  /// After the sign-out: one more refresh and one more switch, to B, which
  /// is signed in; A's sign-in is still nowhere. (Here every account shares
  /// one database, so B's cached user went with A's cache: B is checked by
  /// its settled state, once its token has been checked again.)
  Future<void> thenRefreshAndSwitchToB(SignOutProcess process) async {
    final auth = process.auth;
    await auth.refresh();
    await auth.switchToAccount('b');
    final onB = await process.settled();
    check(onB.status).equals(AuthStatus.authenticated);
    check(onB.token).equals(tokenB);
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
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

    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
    check(device.server.endedTokens).deepEquals([tokenA]);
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

    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
    check(device.markerSet).isFalse();
    await thenRefreshAndSwitchToB(process);
  });

  test('a switch while the server answers signs in to B', () async {
    await device.twoAccounts();
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    await process.auth.switchToAccount('b');
    check((await process.settled()).token).equals(tokenB);
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
    check(process.current.token).equals(tokenB);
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
    check(device.server.endedTokens).deepEquals([tokenA]);
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
    check((await process.settled()).token).equals(tokenB);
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
      (url: 'https://a.example', token: tokenA, cookie: 'proxy_session=a'),
    ]);
    check(device.server.endpoints).deepEquals(['POST /api/v1/auths/signout']);
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
    check((await process.settled()).token).equals(tokenB);
    // B's sign-in owns the live session now; A was still signed out here.
    check(device.hostToldSignedOut).deepEquals(['a']);
    await thenRefreshAndSwitchToB(process);
  });

  test('a sign-out of A holding no token of A\'s, whose marker cannot be '
      'written, never sends B\'s token anywhere when the user switches to B '
      'meanwhile', () async {
    PreferencesStore.debugOverride(_FenceWritesFail());
    await device.twoAccounts();
    device.clientless = true;
    final process = await device.start();
    for (final key in ['auth_token_v2', 'auth_token_server_v1:a']) {
      await device.secure.delete(key: key);
    }
    device.server.answer.complete();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    await process.auth.switchToAccount('b');
    renewal.release.complete();
    await signingOut;

    check(device.server.requests.where((r) => r.token == tokenB)).isEmpty();
  });

  test('a refusal the start\'s check is still reading the saved sign-in for, '
      'while a sign-in begins, never cancels or signs out that sign-in',
      () async {
    await device.twoAccounts();
    final process = await device.start();
    // The check a start runs, run again over the account it holds.
    final validation = HeldGate();
    device.server.answerUser = (user) async {
      device.server.answerUser = null;
      validation.reached.complete();
      await validation.release.future;
      final asked = RequestOptions(path: '/api/v1/auths/');
      throw DioException(
        requestOptions: asked,
        response: Response(
          requestOptions: asked,
          statusCode: 401,
          data: const {'detail': '401 Unauthorized'},
        ),
      );
    };
    unawaited(process.auth.refresh());
    await validation.reached.future;
    // Refused: the check reads the saved sign-in, and that read is held.
    final read = device.secure.gate('user_credentials_v2');
    validation.release.complete();
    await read.reached.future;
    // A sign-in begins while the check reads.
    final signingIn = process.auth.commitPrevalidatedProxySession(
      serverConfig: serverA,
      token: tokenNew,
      user: users[tokenNew]!,
    );
    await pumpEventQueue();
    read.release.complete();
    check(await signingIn).isTrue();
    await pumpEventQueue();

    final after = await process.settled();
    check(after.token).equals(tokenNew);
    check(after.status).equals(AuthStatus.authenticated);
    check(await device.secure.read(key: 'auth_token_v2')).equals(tokenNew);
  });

  test('a switch while a renewal is waited for, then a delete failing: B stays '
      'signed in, A is signed out, and the server is told, with A\'s proxy '
      'cookie', () async {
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

    check((await process.settled()).token).equals(tokenB);
    check(process.current.error).isNull();
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
    check(device.server.requests).deepEquals([
      (url: 'https://a.example', token: tokenA, cookie: 'proxy_session=a'),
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
        check(await process.auth.selectUnauthenticatedServerConfig(serverC))
            .isTrue();
        renewal?.release.complete();
        await device.server.asked.future;
        device.server.answer.complete();
        await signingOut;

        await device.checkSignedOut('a', tokenA);
        await device.checkKept('b', tokenB);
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
        expectedToken: tokenNew,
      ),
    ).isFalse();
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a-new', tokenNew);
    await device.checkKept('a', tokenA);
    await device.checkKept('b', tokenB);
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

      await device.checkSignedOut('a', tokenA);
      await device.checkKept('b', tokenB);
      check(await process.auth.switchToAccount('a')).isFalse();
      check((await process.settled()).status)
          .equals(AuthStatus.unauthenticated);
      await thenRefreshAndSwitchToB(process);
    });
  }

  test('one delete failing: what A has saved is cleared at once, the marker '
      'kept, and B stays signed in', () async {
    await device.twoAccounts();
    device.secure.refusedDeleteKey = 'auth_token_v2';
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(process.current.status).equals(AuthStatus.unauthenticated);
    check(process.current.error).isNotNull();
    check(device.markerSet).isTrue();
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);

    // The next refresh finds the marker: the crash recovery clears (nothing
    // is left) and clears it.
    await process.auth.refresh();
    check((await process.settled()).status).equals(AuthStatus.unauthenticated);
    check(process.current.error).isNull();
    check(device.markerSet).isFalse();
    await process.auth.switchToAccount('b');
    check((await process.settled()).token).equals(tokenB);
  });

  test('a full clear that fails partway leaves Tailscale off: its node keys '
      'may be gone, so it never starts again on a copy of them', () async {
    await device.twoAccounts();
    final tailscale = CountingTailscale();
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
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
    await thenRefreshAndSwitchToB(next);
  });

  test('a crash in the clear of an earlier version, which didn\'t say whose it '
      'was: the next start clears every saved sign-in, as before', () async {
    await device.twoAccounts();
    await device.markUnfinishedForAll();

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
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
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
            serverConfig: serverA,
            token: tokenA,
            user: users[tokenA]!,
          )
          .then<Object?>((_) => null, onError: (Object error) => error);
      renewal?.release.complete();
      await device.server.asked.future;
      device.server.answer.complete();
      await signingOut;

      check(process.current.token).not((it) => it.equals(tokenA));
      await device.checkSignedOut('a', tokenA);
      await process.auth.refresh();
      final after = await process.settled();
      check(after.token).not((it) => it.equals(tokenA));
      check(device.markerSet).isFalse();
      await thenRefreshAndSwitchToB(process);
    });
  }

  test('a WebView purge that fails: A goes at once, the marker kept, B goes on '
      'meanwhile, and the next start purges the WebView', () async {
    await device.twoAccounts();
    device.webView.purgeSucceeds = false;
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(process.current.error).isNotNull();
    check(device.markerSet).isTrue();
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
    await process.auth.switchToAccount('b');
    check((await process.settled()).token).equals(tokenB);
    check(device.markerSet).isTrue();

    device.webView
      ..purgeSucceeds = true
      ..pendingPurgesFinished = 0;
    await device.restart();
    final next = await device.start();
    check(device.webView.pendingPurgesFinished).equals(1);
    check(next.current.token).equals(tokenB);
    check(device.markerSet).isFalse();
  });

  test('a WebView purge that fails, with the next sign-in page left to clear '
      'the WebViews: only A goes, and B stays through a refresh and a '
      'restart', () async {
    await device.twoAccounts();
    device.webView
      ..purgeSucceeds = false
      ..keepsMark = true;
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(process.current.error).isNull();
    check(device.markerSet).isFalse();
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);

    await process.auth.refresh();
    await device.checkKept('b', tokenB);
    await device.restart();
    await device.start();
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
  });

  for (final (which, id, next, token) in [
    ('the account in use', 'a', 'b', tokenA),
    ('another account', 'b', null, tokenB),
    ('the account in use, with nothing after it', 'a', null, tokenA),
  ]) {
    test('signing out of $which: the next sign-in page is to clear the '
        'WebViews, kept before the account goes, and nothing is cleared '
        'now', () async {
      await device.twoAccounts();
      device.server.answer.complete();
      device.webView
        ..keepsMark = true
        ..heldAtMark = device.secure.readAll;
      final process = await device.start();

      await process.auth.signOutAccount(id, thenActivate: next);

      check(device.webView.marks).length.equals(1);
      check(device.webView.marks.single.values).contains(token);
      check(device.webView.purgeAsked.isCompleted).isFalse();
      await device.checkSignedOut(id, token);
    });
  }

  for (final (which, id, leave) in [
    ('signing out of an account', 'a', false),
    ('leaving an added account that never signed in', 'c', true),
  ]) {
    test('$which while the device cannot keep the mark: the WebViews are '
        'cleared now, and it goes on whatever comes of that', () async {
      await device.twoAccounts();
      if (leave) {
        await device.storage.switchActiveServer(
          fromServerId: 'a',
          toServerId: id,
        );
      }
      device.server.answer.complete();
      device.webView.purgeSucceeds = false;
      final process = await device.start();

      if (leave) {
        await process.auth.abandonPendingAccount(id, thenActivate: 'b');
      } else {
        await process.auth.signOutAccount(id, thenActivate: 'b');
      }

      check(device.webView.purgeAsked.isCompleted).isTrue();
      check(await device.storage.getActiveServerId()).equals('b');
      await device.checkKept('b', tokenB);
    });
  }

  test('leaving an added account that never signed in: the next sign-in page '
      'is to clear the WebViews its own may have used', () async {
    await device.twoAccounts();
    await device.storage.switchActiveServer(
      fromServerId: 'a',
      toServerId: 'c',
    );
    final process = await device.start();

    final left = await process.auth.abandonPendingAccount(
      'c',
      thenActivate: 'a',
    );

    check(left).isTrue();
    check(device.webView.marks).length.equals(1);
    await device.checkKept('a', tokenA);
    await device.checkKept('b', tokenB);
  });

  test('the process ends inside the sign-out\'s hold, its marker set: the '
      'next start clears what A has saved and purges, and B stays signed '
      'in', () async {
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
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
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
          value: tokenA,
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
          serverConfig: serverA,
          token: tokenNew,
          user: users[tokenNew]!,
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

      check(process.current.token).equals(tokenNew);
      check(process.current.status).equals(AuthStatus.authenticated);
      check(device.markerSet).isFalse();
      check(device.server.endedTokens).deepEquals([tokenA]);
      await process.auth.refresh();
      final after = await process.settled();
      check(after.token).equals(tokenNew);
      check(after.status).equals(AuthStatus.authenticated);
      check(await device.secure.read(key: 'auth_token_server_v1:b'))
          .equals(tokenB);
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
        serverConfig: serverB,
        token: tokenB,
        user: users[tokenB]!,
      ),
    ).isTrue();
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(process.current.token).equals(tokenB);
    check(device.markerSet).isFalse();
    check(device.server.endedTokens).deepEquals([tokenA]);
    // As main: A's session stays where B's sign-in filed it, and the host is
    // not told A signed out here.
    check(await device.secure.read(key: 'auth_token_server_v1:a'))
        .equals(tokenA);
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
        serverConfig: serverA,
        token: tokenNew,
        user: users[tokenNew]!,
      ),
    ).isTrue();
    await process.auth.parkActiveAccount();
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    check(device.server.endedTokens).deepEquals([tokenA]);
    check(device.markerSet).isFalse();
    check(await device.secure.read(key: 'auth_token_server_v1:a'))
        .equals(tokenNew);
    await device.checkKept('b', tokenB);
  });

  test('parked only as B, A stays in use and signed in', () async {
    await device.twoAccounts();
    final process = await device.start();

    check(await process.auth.parkActiveAccount(only: 'b')).isFalse();
    check(await process.auth.commitPrevalidatedProxySession(
      serverConfig: serverA,
      token: tokenNew,
      user: users[tokenNew]!,
    )).isTrue();

    check(await process.auth.parkActiveAccount(only: 'a')).isTrue();
    check(await device.secure.read(key: 'auth_token_server_v1:a'))
        .equals(tokenNew);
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
        serverConfig: serverA,
        token: tokenNew,
        user: users[tokenNew]!,
      ),
    ).isTrue();
    await process.auth.parkActiveAccount();
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    // The token the switch took off the client, read from A's vault when the
    // sign-out began: ended at the server, and the new one beside it kept.
    check(device.server.endedTokens).deepEquals([tokenA]);

    check(await device.secure.read(key: 'auth_token_server_v1:a'))
        .equals(tokenNew);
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
        serverConfig: serverB,
        token: tokenB,
        user: users[tokenB]!,
      ),
    ).isTrue();
    await process.auth.switchToAccount('a');
    renewal.release.complete();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a', tokenA);
    // Nor in memory, though the switch rebuilt the client.
    check(process.current.token).not((it) => it.equals(tokenA));
    check(process.container.read(apiAuthTokenMirrorProvider))
        .not((it) => it.equals(tokenA));
    // B's proxy sign-in carries no password; its token is kept.
    final stored = await device.secure.readAll();
    check(
      stored['auth_token_v2'] == tokenB ||
          stored['auth_token_server_v1:b'] == tokenB,
    ).isTrue();
    check(device.server.endedTokens).deepEquals([tokenA]);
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
      (url: 'https://a.example', token: tokenA, cookie: 'proxy_session=a'),
    ]);
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
  });

  test('a sign-out that knows no token of its own (no client, none stored) '
      'never takes a sign-in that commits meanwhile for its own: that '
      'session is never ended at the server', () async {
    await device.twoAccounts();
    device.clientless = true;
    final process = await device.start();
    for (final key in ['auth_token_v2', 'auth_token_server_v1:a']) {
      await device.secure.delete(key: key);
    }
    device.server.answer.complete();
    final renewal = device.holdNextRenewalHold();

    final signingOut = process.auth.logout();
    await renewal.reached.future;
    check(
      await process.auth.commitPrevalidatedProxySession(
        serverConfig: serverA,
        token: tokenNew,
        user: users[tokenNew]!,
      ),
    ).isTrue();
    renewal.release.complete();
    await signingOut;

    check(device.server.endedTokens).not((it) => it.contains(tokenNew));
    check(process.current.token).equals(tokenNew);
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
    check(after.token).equals(tokenA);
    check(process.container.read(apiAuthTokenMirrorProvider)).equals(tokenA);
    check(await device.storage.getActiveServerId()).equals('b');
    check(await device.secure.read(key: 'auth_token_v2')).equals(tokenA);
    check(await device.secure.read(key: 'auth_token_server_v1:a')).isNull();
  });

  test('a refresh right after a sign-out finished keeps every other account: '
      'nothing more is written to the marker storage retired', () async {
    await device.twoAccounts();
    final prefs = GatedPreferences();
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

    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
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
          serverConfig: serverB,
          token: tokenB,
          user: users[tokenB]!,
        )
        .then<Object?>((value) => value, onError: (Object error) => error);
    renewal.release.complete();
    check(await committing).equals(true);
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    final after = await process.settled();
    check(after.status).equals(AuthStatus.authenticated);
    check(after.token).equals(tokenB);
    check(device.server.endedTokens).deepEquals([tokenA]);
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
    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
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
        serverConfig: serverA,
        token: tokenNew,
        user: users[tokenNew]!,
      ),
    ).isTrue();
    device.server.answer.complete();
    await signingOut;

    check(process.current.token).equals(tokenNew);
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

    await device.checkSignedOut('a', tokenA);
    check(await device.secure.read(key: 'auth_token_server_v1:b')).isNull();
    check(await device.secure.read(key: 'user_credentials_server_v1:b'))
        .isNull();
    check(device.markerSet).isFalse();
    check(device.server.endedTokens).deepEquals([tokenA]);
  });

  test('a hold of renewals that fails still lets the clear run', () async {
    await device.twoAccounts();
    device.renewalHoldFails = true;
    final process = await device.start();

    final signingOut = process.auth.logout();
    await device.server.asked.future;
    device.server.answer.complete();
    await signingOut;

    await device.checkSignedOut('a', tokenA);
    await device.checkKept('b', tokenB);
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
    await device.checkSignedOut('a', tokenA);
  });
}

/// Preferences that refuse the incomplete sign-out marker every time.
final class _FenceWritesFail extends InMemoryKeyValueStore {
  @override
  Future<bool> setBool(String key, bool value) {
    if (key == PreferenceKeys.incompleteLogoutFence) {
      throw StateError('preferences unavailable');
    }
    return super.setBool(key, value);
  }
}
