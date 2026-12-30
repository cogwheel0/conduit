import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/on_fake_time.dart';
import '../support/sign_out_device.dart';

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

  final ways = <String, Future<bool> Function(AuthStateManager)>{
    'a password': (auth) => auth.login('b@example.test', 'invented-b'),
    'LDAP': (auth) => auth.ldapLogin('b@example.test', 'invented-b'),
  };

  for (final MapEntry(key: way, value: signIn) in ways.entries) {
    for (final keeps in [true, false]) {
      // The clearing ends so long after the sign-in began, whose answer takes
      // four seconds; or not at all.
      for (final (clearing, ends) in [
        ('never ends', null),
        ('ends as the server is asked', 0),
        ('ends while the server is answering', 2),
        ('ends once signed in', 9),
      ]) {
        fakeTimeTest(
          'with $way, the server ${keeps ? 'kept' : 'added again'}: signed in '
          'as soon as the server answers when the clearing $clearing',
          () async {
            final process = await signedIn();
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
            final began = clock.now();

            check(await signIn(process.auth)).isTrue();

            check(clock.now().difference(began))
                .equals(const Duration(seconds: 4));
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
    final began = clock.now();
    check(await process.auth.login('b@example.test', 'invented-b')).isTrue();
    check(clock.now().difference(began)).equals(const Duration(seconds: 10));
  });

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
