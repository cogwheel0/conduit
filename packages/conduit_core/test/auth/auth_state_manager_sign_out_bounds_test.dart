import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import '../support/fake_openwebui_sessions.dart';
import '../support/openwebui_session_tokens.dart';
import '../support/sign_out_device.dart';

/// A sign-out, an account's removal and the wipe of the app's data finish
/// on the device in bounded time when the server never answers: for an
/// account signed in with a password before sessions (not yet moved to
/// one), for one with a session, and with a renewal of it under way. On
/// fake time, over the real storage, every box in memory.
void main() {
  late SignOutDevice device;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    device = await SignOutDevice.open(inMemory: true);
  });

  tearDown(() async {
    await device.close();
    PreferencesStore.debugReset();
  });

  /// Runs [body] on fake time and answers how long it took there; fails
  /// when it has not finished after [limit].
  Duration onFakeTime(
    Future<void> Function() body, {
    Duration limit = const Duration(minutes: 3),
  }) {
    var done = false;
    Object? error;
    StackTrace? stackTrace;
    late Duration took;
    fakeAsync((async) {
      body().then(
        (_) => done = true,
        onError: (Object e, StackTrace s) {
          error = e;
          stackTrace = s;
          done = true;
        },
      );
      while (!done && async.elapsed < limit) {
        async.elapse(const Duration(milliseconds: 100));
      }
      took = async.elapsed;
    });
    if (error != null) Error.throwWithStackTrace(error!, stackTrace!);
    check(because: 'still waiting after $limit', done).isTrue();
    return took;
  }

  // Each wait has its own bound: the server's answer 5 s, a renewal under
  // way 10 s. Nothing waits for the network beyond them.
  const bound = Duration(seconds: 40);

  final ways =
      <String, Future<void> Function(SignOutProcess process)>{
        'a sign-out': (process) => process.auth.logout(),
        'the account\'s removal': (process) =>
            process.auth.signOutAccount('a', thenActivate: 'b'),
        // As the sign-out flow runs it: every account's renewals held until
        // the wipe is done.
        'the wipe of the app\'s data': (process) async {
          final wiped = Completer<void>();
          await process.auth.browserSignInSessionsForRevocation(
            holdRenewalsUntil: wiped.future,
          );
          await process.auth
              .logoutAndClearAppData(
                keepServerDetails: false,
                beforeClear: () async {},
              )
              .whenComplete(wiped.complete);
        },
      };

  for (final MapEntry(key: way, value: signOut) in ways.entries) {
    for (final (kind, token) in [
      ('signed in with a password before sessions', tokenA),
      (
        'with a session',
        sessionToken(user: 'user-a', session: 'session-a'),
      ),
    ]) {
      test('$way of an account $kind ends on the device while the server '
          'never answers', () async {
        late SignOutProcess process;
        final took = onFakeTime(() async {
          await device.twoAccounts(a: token);
          process = await device.start();
          // The server's sign-out answer never comes.
          await signOut(process);
        });

        check(took).isLessThan(bound);
        check(device.server.endedTokens).contains(token);
        final stored = await device.secure.readAll();
        check(stored.values.contains(token)).isFalse();
      });
    }

    test('$way ends on the device while a renewal of the account\'s session '
        'waits for a server that never answers', () async {
      const account = ServerConfig(
        id: 'a',
        name: 'A',
        url: 'https://a.example',
      );
      final server = FakeOpenWebUiSessions()
        ..users['a@example.test'] = (id: 'user-a', password: 'invented-a');
      late String signedIn;
      final took = onFakeTime(() async {
        await device.storage.saveServerConfigs([account, serverB]);
        await device.storage.setActiveServerId('a');
        final process = await device.start(openWebUi: server);
        await process.auth.login(
          'a@example.test',
          'invented-a',
          rememberCredentials: true,
        );
        signedIn = process.current.token!;
        server.hangs = true;
        unawaited(process.auth.renewOpenWebUiSession(signedIn));
        await signOut(process);
      });

      check(took).isLessThan(bound);
      final stored = await device.secure.readAll();
      check(stored.values.any((v) => v == signedIn)).isFalse();
      check(stored['user_credentials_v2']).isNull();
    });
  }
}
