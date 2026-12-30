import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_failure.dart';
import 'package:conduit_core/auth/browser_sign_in/browser_sign_in_service.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/browser_auth_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

/// The system's browser, open until [answer].
final class _Browser extends BrowserSignInService {
  _Browser() : super(port: const NullBrowserAuthPort());

  final opened = Completer<void>();
  final answer = Completer<BrowserSignInGrant?>();

  @override
  Future<BrowserSignInGrant?> authorize({
    required ApiService api,
    required BrowserSignInConfig config,
    required String serverId,
    String? prompt,
    String? loginHint,
    bool Function()? stopped,
  }) {
    opened.complete();
    return answer.future;
  }
}

/// Signing in while a sign-out of everything still clears the web views'
/// store: that is not waited for, and the sign-out's end does the sign-in no
/// harm. On fake time.
void main() {
  late SignOutDevice device;
  late FakeOpenWebUiSessions server;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
    device.webView.keepsMark = true;
    server = FakeOpenWebUiSessions()
      ..users['a@example.test'] = (id: 'user-a', password: 'invented-a')
      ..users['b@example.test'] = (id: 'user-b', password: 'invented-b');
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  final plain = serverA.copyWith(customHeaders: const {});

  /// Signed in as A.
  Future<SignOutProcess> signedIn({bool proxied = false}) async {
    await device.storage.saveServerConfigs([proxied ? serverA : plain]);
    await device.storage.setActiveServerId('a');
    final process = await device.start(openWebUi: server);
    check(await process.auth.login('a@example.test', 'invented-a')).isTrue();
    server.signInCookies.clear();
    return process;
  }

  Future<Object?> signOut(SignOutProcess process, {required bool keeps}) =>
      process.auth.logoutAndClearAppData(
        keepServerDetails: keeps,
        beforeClear: () async {},
      );

  Future<void> later(int seconds) =>
      Future<void>.delayed(Duration(seconds: seconds));

  /// [signIn] ends after [seconds], neither sooner nor later: a moment before,
  /// it hasn't, and a moment after, it has.
  Future<bool> endsAfter(int seconds, Future<bool> signIn) async {
    var over = false;
    signIn.whenComplete(() => over = true).ignore();
    const moment = Duration(milliseconds: 1);
    await Future<void>.delayed(Duration(seconds: seconds) - moment);
    check(over).isFalse();
    await Future<void>.delayed(moment * 2);
    check(over).isTrue();
    return signIn;
  }

  final ways = <String, Future<bool> Function(AuthStateManager)>{
    'a password': (auth) => auth.login('b@example.test', 'invented-b'),
    'LDAP': (auth) => auth.ldapLogin('b@example.test', 'invented-b'),
  };

  for (final MapEntry(key: way, value: signIn) in ways.entries) {
    // Where the device can't keep that the store is to be cleared, the
    // sign-out waits for the clearing, and so does adding the server again.
    for (final (keeps, noted) in [(true, true), (true, false), (false, true)]) {
      // The clearing ends so long after the sign-in began, whose answer takes
      // four seconds; or not at all.
      for (final (clearing, ends) in [
        ('never ends', null),
        ('ends as the server is asked', 0),
        ('ends while the server is answering', 2),
        ('ends once signed in', 9),
      ]) {
        fakeTimeTest(
          'with $way, the server ${keeps ? 'kept' : 'added again'}'
          '${noted ? '' : ', nothing noted'}: signed in '
          'as soon as the server answers when the clearing $clearing',
          () async {
            final process = await signedIn();
            device.webView.keepsMark = noted;
            final cleared = Completer<void>();
            device.webView
              ..holdPurges = cleared
              ..holdPending = cleared;
            final signedOut = signOut(process, keeps: keeps);
            unawaited(signedOut);
            await later(1);
            if (!keeps) {
              await process.auth.selectUnauthenticatedServerConfig(plain);
            }
            final answer = server.holdSignIns = Completer<void>();
            Timer(const Duration(seconds: 4), answer.complete);
            if (ends != null) Timer(Duration(seconds: ends), cleared.complete);
            check(await endsAfter(4, signIn(process.auth))).isTrue();
            await later(20);
            check(process.current.isAuthenticated).isTrue();
            check(process.current.user?.id).equals('user-b');
            check(device.markerSet).isFalse();
            check((await device.secure.readAll())['auth_token_v2'])
                .equals(process.current.token);
            check(device.webView.marksForAll).isGreaterThan(0);
          },
        );
      }
    }
  }

  fakeTimeTest('no cookie of the old account\'s proxy is sent', () async {
    final process = await signedIn(proxied: true);
    check(server.cookies).contains('proxy_session=a');
    final cleared = Completer<void>();
    device.webView
      ..holdPurges = cleared
      ..holdPending = cleared;
    unawaited(signOut(process, keeps: false));
    await later(1);
    server.cookies.clear();
    await process.auth.selectUnauthenticatedServerConfig(plain);
    check(await process.auth.login('b@example.test', 'invented-b')).isTrue();
    cleared.complete();
    await later(20);
    await process.container
        .read(apiServiceProvider)!
        .getModels()
        .then<void>((_) {}, onError: (Object _) {});
    check(server.cookies).isNotEmpty();
    check(server.cookies).every((it) => it.isNull());
  });

  fakeTimeTest('the device keeps that the store is to be cleared before '
      'anything goes', () async {
    final process = await signedIn();
    device.webView
      ..holdPurges = Completer<void>()
      ..heldAtMark = device.secure.readAll;
    final token = process.current.token;
    unawaited(signOut(process, keeps: false));
    await later(1);
    check(device.webView.marksForAll).equals(1);
    check(device.webView.marks.first['auth_token_v2']).equals(token);
    check((await device.secure.readAll())['auth_token_v2']).isNull();
  });

  fakeTimeTest('where the device cannot keep that, a sign-in waits for the '
      'clearing, ten seconds at most', () async {
    final process = await signedIn();
    device.webView
      ..keepsMark = false
      ..holdPurges = Completer<void>()
      ..holdPending = Completer<void>();
    unawaited(signOut(process, keeps: false));
    await later(1);
    await process.auth.selectUnauthenticatedServerConfig(plain);
    check(
      await endsAfter(10, process.auth.login('b@example.test', 'invented-b')),
    ).isTrue();
  });

  for (final (how, ends)
      in <(String, void Function(Completer<BrowserSignInGrant?>))>[
        ('is closed', (browser) => browser.complete(null)),
        (
          'comes back with an error',
          (browser) => browser.completeError(
            const BrowserSignInException(BrowserSignInFailure.network),
          ),
        ),
      ]) {
    fakeTimeTest(
      'the page does not go on loading once the browser of a sign-in '
      'begun meanwhile $how',
      () async {
        const config = BrowserSignInConfig(provider: 'oidc', clientId: 'demo');
        final browser = _Browser();
        device.browserSignIn = browser;
        final process = await signedIn();
        device.webView.keepsMark = false;
        final cleared = device.webView.holdPurges = Completer<void>();
        await process.auth.saveBrowserSignInConfig(
          accountId: 'a',
          config: config,
        );
        unawaited(signOut(process, keeps: true));
        await later(1);
        final signingIn = process.auth
            .loginWithBrowser(config: config)
            .then<Object?>((it) => it, onError: (Object error) => error);
        await browser.opened.future;
        cleared.complete();
        await later(1);
        check(process.current.isLoading).isFalse();

        ends(browser.answer);
        check(await signingIn).not((it) => it.equals(true));
        await later(1);
        check(process.current.isLoading).isFalse();
        check(process.current.status).equals(AuthStatus.unauthenticated);
        check(process.current.hasValidToken).isFalse();
      },
    );
  }

  for (final noted in [true, false]) {
    fakeTimeTest(
      'a clearing that never ends does not keep the sign-out of '
      'everything from ending${noted ? '' : ', where nothing is noted, too'}',
      () async {
        final process = await signedIn();
        device.webView
          ..keepsMark = noted
          ..holdPurges = Completer<void>();
        await signOut(process, keeps: false);
        await later(1);
        check(process.current.isLoading).isFalse();
        check(process.current.hasValidToken).isFalse();
        check(device.markerSet).equals(!noted);
      },
    );
  }

  fakeTimeTest('signing out of everything ends a sign-in under way', () async {
    final process = await signedIn();
    await signOut(process, keeps: true);
    final answer = server.holdSignIns = Completer<void>();
    final signingIn = process.auth
        .login('b@example.test', 'invented-b')
        .then<Object?>((it) => it, onError: (Object error) => error);
    await later(1);
    await signOut(process, keeps: true);
    answer.complete();
    check(await signingIn).not((it) => it.equals(true));
    await later(20);
    check(process.current.isAuthenticated).isFalse();
    check((await device.secure.readAll())['auth_token_v2']).isNull();
    check(device.markerSet).isFalse();
  });

  fakeTimeTest('a wrong password while the sign-out ends is told, and the '
      'next try signs in', () async {
    final process = await signedIn();
    final cleared = Completer<void>();
    device.webView
      ..holdPurges = cleared
      ..holdPending = cleared;
    unawaited(signOut(process, keeps: true));
    await later(1);
    final answer = server.holdSignIns = Completer<void>();
    Timer(const Duration(seconds: 2), cleared.complete);
    Timer(const Duration(seconds: 4), answer.complete);
    await check(process.auth.login('b@example.test', 'wrong')).throws();
    check(process.current.isLoading).isFalse();
    check(process.current.hasValidToken).isFalse();
    check(await process.auth.login('b@example.test', 'invented-b')).isTrue();
  });
}
