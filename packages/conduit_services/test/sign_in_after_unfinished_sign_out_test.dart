@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A sign-in proxy's window (`auth.completeExternal`) while an earlier
/// sign-out is unfinished on this computer, when no proxy cookie is sent.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AuthService auth;
  late _Keychain keychain;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('unfinished-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    keychain = _Keychain();
    runtime = await startTestCore(temporary, secureStore: keychain);
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
      proxyCookie: '_gate=open',
    );
    addTearDown(owui.close);
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await auth.status();
    await accounts.list();
    await accounts.add(
      AddAccount(server: ServerDraft(name: 'Gate', url: owui.url)),
    );
    await runtime.container
        .read(incompleteLogoutFenceProvider.notifier)
        .persist(true);
  });

  Future<AuthSnapshot> through() => auth.completeExternal(
    ExternalAuthCompletion(origin: owui.url, cookies: const {'_gate': 'open'}),
  );

  test('is finished first, and the password sign-in that follows passes the '
      'proxy', () async {
    await through();
    final signedIn = await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    expect(signedIn.isAuthenticated, isTrue);
  });

  test('and that cannot be finished is what the window is told, not a form '
      'whose sign-in could only fail', () async {
    keychain.refuses = true;
    await expectLater(
      through(),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.signInFailed)
            .having((e) => e.args['reason'], 'reason', 'signOutUnfinished'),
      ),
    );
    keychain.refuses = false;
    await through();
    final signedIn = await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    expect(signedIn.isAuthenticated, isTrue);
  });
}

/// Secure storage that can refuse every delete.
final class _Keychain extends InMemorySecureKeyValueStore {
  var refuses = false;

  @override
  Future<void> delete({required String key}) =>
      refuses ? throw StateError('refused') : super.delete(key: key);
}
