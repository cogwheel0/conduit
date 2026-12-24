@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/database/account_storage_isolation.dart'
    show openWebUiAccountUserBindProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// The sign-in page's notice for an account last signed in with a pasted
/// token, on a server that takes none any more (Open WebUI 0.14.2 and
/// later): `auth.status` says it, and nothing else does.
///
/// One daemon for the file, and the tests run in order: `PreferencesStore`
/// and Hive are process-wide.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;
  late String account;

  /// Each account whose signed-in user storage has bound.
  final bound = StreamController<String>.broadcast();

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('pasted-token-notice');
    runtime = await startTestCore(
      temporary,
      overrides: [
        // The real binding, told to the test as each one finishes.
        openWebUiAccountUserBindProvider.overrideWith(
          (ref) => (accountId, userId) async {
            await ref
                .read(optimizedStorageServiceProvider)
                .bindAccountUser(accountId, userId);
            bound.add(accountId);
          },
        ),
      ],
    );
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'robin@example.com': (id: 'user-robin', name: 'Robin', password: 'pw'),
      },
    );
    accounts = AccountsService(runtime.container, events: EventBus());
    auth = AuthService(runtime.container);
  });

  tearDownAll(() async {
    await bound.close();
    accounts.dispose();
    await owui.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  // What the server said is kept by its address, which every case shares.
  setUp(OpenWebUiServerVersions.debugReset);
  tearDown(OpenWebUiServerVersions.debugReset);

  /// A new account on the server as it says [version], signed out, last
  /// signed in with [authType] (the saved sign-in filed under [owner], the
  /// account itself when null). The server has been checked
  /// (`servers.status`), as the Mac checks it with every session refresh.
  Future<void> addedAs(String version, String authType, {String? owner}) async {
    owui.version = version;
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Harbour $version $authType', url: owui.url),
      ),
    );
    account = added.accounts.activeAccountId!;
    await runtime.container
        .read(optimizedStorageServiceProvider)
        .saveCredentials(
          serverId: owner ?? account,
          username: authType == AuthTypes.token ? 'jwt_user' : 'robin',
          password: 'invented-saved-secret',
          authType: authType,
        );
    final servers = ServersService(runtime.container);
    await servers.status();
    servers.dispose();
  }

  for (final (version, authType, notice) in [
    ('0.14.3', AuthTypes.token, 'pastedTokenRetired'),
    ('0.14.2', AuthTypes.token, 'pastedTokenRetired'),
    ('0.14.1', AuthTypes.token, null),
    ('0.14.3', AuthTypes.credentials, null),
  ]) {
    test('an account on $version last signed in with $authType: '
        '${notice ?? 'no notice'}', () async {
      await addedAs(version, authType);
      final status = await auth.status();
      check(status.isAuthenticated).isFalse();
      check(status.notice).equals(notice);
    });
  }

  test('a saved pasted-token sign-in filed under another account says '
      'nothing about this one', () async {
    await addedAs('0.14.3', AuthTypes.token, owner: 'another-account');
    check((await auth.status()).notice).isNull();
  });

  test('a server whose version nothing has heard yet: no notice, and '
      'auth.status does not wait to ask it', () async {
    await addedAs('0.14.3', AuthTypes.token);
    OpenWebUiServerVersions.debugReset();
    int configReads() =>
        owui.requests.where((r) => r == 'GET /api/config').length;
    final asked = configReads();
    check((await auth.status()).notice).isNull();
    check(configReads()).equals(asked);
  });

  /// A token the server issues for Robin's password, as one copied from
  /// Open WebUI on the web would be.
  Future<String> issuedToken() async {
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('${owui.url}/api/v1/auths/signin'),
      );
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({'email': 'robin@example.com', 'password': 'pw'}),
      );
      final response = await request.close();
      final body = jsonDecode(await utf8.decodeStream(response)) as Map;
      return body['token'] as String;
    } finally {
      client.close();
    }
  }

  Future<void> serverChecked() async {
    final servers = ServersService(runtime.container);
    await servers.status();
    servers.dispose();
  }

  /// A new account on [owui] signed in with a pasted token while the server
  /// says 0.14.1, which takes one; then the server upgraded to 0.14.2,
  /// which takes no token from before it. The sign-in is over by then: its
  /// user is bound, and the version on record is 0.14.1.
  Future<String> signedInWithTokenThenUpgraded(String name) async {
    owui.version = '0.14.1';
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: name, url: owui.url),
      ),
    );
    // The account of Robin's earlier sign-in to this server, when there is
    // one: the core takes the new one for it.
    final signedInTo = bound.stream.first;
    final signedIn = await auth.loginWithApiKey(
      ApiKeyLogin(apiKey: await issuedToken()),
    );
    check(signedIn.isAuthenticated).isTrue();
    final accountId = await signedInTo;
    await serverChecked();
    check(OpenWebUiServerVersions.versionOf(owui.url)).equals('0.14.1');
    owui
      ..version = '0.14.2'
      ..revokeSessions();
    return accountId;
  }

  /// The session shown is no longer.
  Future<void> refused() async {
    final gone = Completer<void>();
    final auth = runtime.container.listen(authStateManagerProvider, (_, next) {
      final now = next.value;
      if (now == null || now.isLoading || now.isAuthenticated) return;
      if (!gone.isCompleted) gone.complete();
    }, fireImmediately: true);
    await gone.future;
    auth.close();
  }

  Future<Map<String, String>?> savedSignIn() => runtime.container
      .read(optimizedStorageServiceProvider)
      .getSavedCredentials();

  // Either way the account's kept session is shown until the server refuses
  // it, which is no sign-in.
  for (final again in ['a switch away and back', 'another start']) {
    test('a saved pasted token the server refuses on 0.14.2 at start-up: the '
        'core clears it, and the notice stays after $again', () async {
      final tokenAccount = await signedInWithTokenThenUpgraded('Harbour start');
      // A sign-in and a refusal each make the core read `/api/config` on its
      // own: none of those reads is answered before the first `auth.status`.
      final config = owui.holdConfig = Completer<void>();
      addTearDown(() {
        owui.holdConfig = null;
        if (!config.isCompleted) config.complete();
      });
      // The restore with the saved token is refused (401), and the core
      // deletes the saved sign-in.
      await auth.silentLogin();
      check(await savedSignIn()).isNull();
      // The Mac's order: `auth.status` first, while the version on record is
      // still 0.14.1, then `servers.status`, which hears 0.14.2; the Mac then
      // reads `auth.status` again.
      check((await auth.status()).notice).isNull();
      check(OpenWebUiServerVersions.versionOf(owui.url)).equals('0.14.1');
      owui.holdConfig = null;
      config.complete();
      await serverChecked();
      final status = await auth.status();
      check(status.isAuthenticated).isFalse();
      check(status.notice).equals('pastedTokenRetired');

      final Future<String> shown;
      if (again == 'another start') {
        shown = bound.stream.first;
        runtime.container.invalidate(authStateManagerProvider);
      } else {
        // Another account on the same server says nothing of the kind.
        await addedAs('0.14.2', AuthTypes.credentials);
        check((await auth.status()).notice).isNull();
        shown = bound.stream.first;
        await accounts.switchTo(AccountRef(accountId: tokenAccount));
      }
      check(await shown).equals(tokenAccount);
      await refused();
      await serverChecked();
      check((await auth.status()).notice).equals('pastedTokenRetired');
    });
  }

  test('a pasted token the server stops taking while signed in: the retry '
      'after the refusal clears it, and the notice stays', () async {
    final tokenAccount = await signedInWithTokenThenUpgraded('Harbour retry');
    await runtime.container
        .read(authStateManagerProvider.notifier)
        .onTokenInvalidated();
    check(await savedSignIn()).isNull();
    await serverChecked();
    final status = await auth.status();
    check(status.isAuthenticated).isFalse();
    check(status.notice).equals('pastedTokenRetired');

    // Signed in again another way: the fact goes with that sign-in.
    final boundAgain = bound.stream.firstWhere((id) => id == tokenAccount);
    final signedIn = await auth.loginWithPassword(
      const PasswordLogin(username: 'robin@example.com', password: 'pw'),
    );
    check(signedIn.isAuthenticated).isTrue();
    await boundAgain;
    check(
      await runtime.container
          .read(optimizedStorageServiceProvider)
          .lastSignedInWithPastedToken(tokenAccount),
    ).isFalse();
  });
}
