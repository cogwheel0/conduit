@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Holds the browser's cookies, which a sign-out of everything clears last.
final class _Secrets extends InMemorySecureKeyValueStore {
  final cookiesAsked = Completer<void>();

  /// Completes once everything is deleted.
  final deleted = Completer<void>();
  Completer<void>? holdsCookies;
  var _cookiesRead = false;

  /// Unread at first, the cookies are written anew as they are cleared.
  @override
  Future<String?> read({required String key}) async {
    if (key == kHermesDashboardCookiesKey && !_cookiesRead) {
      _cookiesRead = true;
      throw StateError('not now');
    }
    return super.read(key: key);
  }

  @override
  Future<void> deleteAll() async {
    await super.deleteAll();
    if (!deleted.isCompleted) deleted.complete();
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    if (key == kHermesDashboardCookiesKey && holdsCookies != null) {
      if (!cookiesAsked.isCompleted) cookiesAsked.complete();
      await holdsCookies!.future;
    }
    return super.write(key: key, value: value);
  }
}

void main() {
  for (final cleared in [false, true]) {
    test('signed in again while a sign-out of everything still '
        '${cleared ? 'ends' : 'begins'}, signing out of everything ends that '
        'sign-in, too', () async {
      final temporary = Directory.systemTemp.createTempSync('sign-out-again');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final secrets = _Secrets();
      final runtime = await startTestCore(temporary, secureStore: secrets);
      addTearDown(runtime.dispose);
      final owui = await FakeOwuiAuthServer.start(
        users: const {
          'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        },
      );
      addTearDown(owui.close);
      final app = runtime.container;
      final accounts = AccountsService(app, events: EventBus());
      addTearDown(accounts.dispose);
      final auth = AuthService(app);
      addTearDown(auth.dispose);
      Future<void> signIn() => auth.loginWithPassword(
        const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
      );
      await accounts.add(
        AddAccount(
          server: ServerDraft(name: 'Lab', url: owui.url),
        ),
      );
      await signIn();

      final cookies = secrets.holdsCookies = Completer<void>();
      final coordinator = app.read(signOutCoordinatorProvider);
      final first = coordinator.signOut(keepServerDetails: true);
      await (cleared ? secrets.deleted : secrets.cookiesAsked).future;
      // Pressed twice: the same sign-out.
      check(coordinator.signOut(keepServerDetails: true)).identicalTo(first);
      await signIn();
      final second = coordinator.signOut(keepServerDetails: true);
      cookies.complete();

      check(await second).equals(SignOutRequestResult.completed);
      check((await app.read(authStateManagerProvider.future)).isAuthenticated)
          .isFalse();
      check(await app.read(optimizedStorageServiceProvider).getAuthToken())
          .isNull();
    });
  }
}
