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

/// The Mac's sign-in while an earlier sign-out is unfinished on this
/// computer, when no proxy cookie is sent: `auth.beginWebSignIn`, which says
/// which window opens, then what that window brings back.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;
  late _Keychain keychain;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('unfinished-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    keychain = _Keychain();
    runtime = await startTestCore(temporary, secureStore: keychain);
    addTearDown(runtime.dispose);
    accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await auth.status();
    await accounts.list();
  });

  /// A server in use, behind a proxy or not, with [cookie] saved for it and
  /// another account's session left on the computer.
  Future<void> leftOn({required bool proxied, String? cookie}) async {
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
      proxyCookie: proxied ? '_gate=open' : null,
    );
    addTearDown(owui.close);
    await accounts.add(
      AddAccount(
        server: ServerDraft(
          name: 'Gate',
          url: owui.url,
          customHeaders: {'Cookie': ?cookie},
        ),
      ),
    );
    await keychain.write(key: _leftover, value: 'left-over');
    await runtime.container
        .read(incompleteLogoutFenceProvider.notifier)
        .persist(true);
    owui.headersSeen.clear();
  }

  Future<String?> beginRefusedFor() async {
    try {
      await auth.beginWebSignIn(const WebSignInStart());
      return null;
    } on RpcError catch (error) {
      expect(error.code, ConduitErrorCodes.signInFailed);
      return error.args['reason'];
    }
  }

  Future<AuthSnapshot> windowBrings({
    Map<String, String> cookies = const {'_gate': 'open'},
    String? token,
  }) => auth.completeExternal(
    ExternalAuthCompletion(origin: owui.url, cookies: cookies, token: token),
  );

  Future<bool> signsInWithPassword() async => (await auth.loginWithPassword(
    const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
  )).isAuthenticated;

  Future<String?> savedCookie() async =>
      (await runtime.container
              .read(optimizedStorageServiceProvider)
              .getServerConfigsStrict())
          .single
          .customHeaders['Cookie'];

  test('the begin finishes it and asks for the proxy\'s window, whose cookie '
      'the password sign-in passes the proxy with', () async {
    await leftOn(proxied: true, cookie: '_gate=old');
    expect(await beginRefusedFor(), 'proxySignInRequired');
    expect(await keychain.read(key: _leftover), isNull);
    expect((await windowBrings()).isAuthenticated, isFalse);
    expect(await signsInWithPassword(), isTrue);
  });

  test('from 0.14.2 the window leaves the proxy\'s cookie alone, and the next '
      'begin reaches the server\'s own sign-in', () async {
    await leftOn(proxied: true, cookie: '_gate=old');
    owui.version = '0.14.2';
    expect(await beginRefusedFor(), 'proxySignInRequired');
    final token = owui.sessionFor('ada@example.com');
    final after = await windowBrings(
      cookies: {'_gate': 'open', 'token': token},
      token: token,
    );
    expect(after.isAuthenticated, isFalse);
    expect(await savedCookie(), '_gate=open');
    owui.requests.clear();
    // The fake server has no such sign-in: its own refusal, past the proxy.
    expect(await beginRefusedFor(), 'refused');
    expect(owui.requests, contains('POST /api/v1/auths/sessions/requests'));
  });

  test('that cannot be finished is what the begin says, and what a window '
      'brings back clears nothing and is refused', () async {
    await leftOn(proxied: true);
    keychain.refuses = true;
    expect(await beginRefusedFor(), 'signOutUnfinished');
    keychain.refuses = false;
    final token = owui.sessionFor('ada@example.com');
    for (final token in [null, token]) {
      await expectLater(
        windowBrings(token: token),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.signInFailed)
              .having((e) => e.args['reason'], 'reason', 'signOutUnfinished'),
        ),
      );
    }
    expect(await keychain.read(key: _leftover), 'left-over');
    expect(await beginRefusedFor(), 'proxySignInRequired');
    await windowBrings();
    expect(await signsInWithPassword(), isTrue);
  });

  for (final withToken in [false, true]) {
    test('that cannot be finished lets a server with no proxy sign in, '
        '${withToken ? 'in the window' : 'with a password after it'}, and '
        'never sends the old cookie', () async {
      await leftOn(proxied: false, cookie: '_gate=old');
      keychain.refuses = true;
      final came = await windowBrings(
        cookies: withToken ? const {'extra': 'any'} : const {},
        token: withToken ? owui.sessionFor('ada@example.com') : null,
      );
      expect(came.isAuthenticated, withToken);
      expect(
        owui.headersSeen.map((headers) => headers['cookie']).nonNulls,
        isEmpty,
      );
      keychain.refuses = false;
      if (!withToken) expect(await signsInWithPassword(), isTrue);
    });
  }
}

const _leftover = 'auth_token_server_v1:another';

/// Secure storage that can refuse to delete what an earlier account left.
final class _Keychain extends InMemorySecureKeyValueStore {
  var refuses = false;

  @override
  Future<void> delete({required String key}) => refuses && key == _leftover
      ? throw StateError('refused')
      : super.delete(key: key);
}
