@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/server_version_warning_controller.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/fake_owui_auth_server.dart';
import 'support/core.dart';

/// `servers.update` on the signed-in account, against a fake Open WebUI with
/// one synthetic user: an edit that keeps the server's identity keeps the
/// session, and one that moves it to another address ends the session
/// before anything is sent there.
///
/// One daemon for the file, and the tests run in order: `PreferencesStore`
/// and Hive are process-wide.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late HttpServer elsewhere;
  late AccountsService accounts;
  late AuthService auth;
  late ServersService servers;
  late String account;
  // The Authorization header of every request the other address received.
  final sentElsewhere = <String?>[];

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('servers-test');
    runtime = await startTestCore(temporary);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    elsewhere.listen((request) {
      sentElsewhere.add(request.headers.value('authorization'));
      request.response
        ..statusCode = HttpStatus.notFound
        ..close();
    });
    accounts = AccountsService(runtime.container, events: EventBus());
    auth = AuthService(runtime.container);
    servers = ServersService(runtime.container);

    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Fake', url: owui.url),
      ),
    );
    account = added.accounts.activeAccountId!;
    final signedIn = await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    expect(signedIn.isAuthenticated, isTrue);
  });

  tearDownAll(() async {
    accounts.dispose();
    await elsewhere.close(force: true);
    await owui.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  test('a rename keeps the session', () async {
    final renamed = await servers.update(
      ServerDraft(id: account, name: 'Renamed', url: owui.url),
    );
    expect(renamed.name, 'Renamed');
    expect(renamed.hasStoredSession, isTrue);
    expect((await auth.status()).isAuthenticated, isTrue);
  });

  test('a newer server is used all the same, and said until that is put '
      'away, for each version', () async {
    addTearDown(() => owui.version = '0.13.1');
    Future<ServerStatus> says(String version) {
      owui.version = version;
      return servers.status();
    }

    expect((await says('0.13.1')).versionNotice, isFalse);
    final newer = await says('99.0.0');
    expect(newer.reachability, ServerReachability.reachable);
    expect(newer.isVersionSupported, isFalse);
    expect(newer.versionNotice, isTrue);
    expect((await auth.status()).isAuthenticated, isTrue);

    await servers.dismissVersionNotice(
      ServerVersionRef(
        serverId: newer.activeServerId!,
        version: newer.version,
      ),
    );
    expect((await says('99.0.0')).versionNotice, isFalse);
    // As after another start, from what was stored.
    runtime.container.invalidate(serverVersionWarningDismissedProvider);
    expect((await says('99.0.0')).versionNotice, isFalse);
    expect((await says('99.0.1')).versionNotice, isTrue);
  });

  test('an address with a user or password in it is refused', () async {
    for (final url in <String>[
      'https://someone:made-up-pass@example.com',
      'https://:made-up-pass@example.com',
      'https://someone@example.com',
    ]) {
      await expectLater(
        servers.update(ServerDraft(id: account, name: 'Fake', url: url)),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.invalidParams)
              .having((e) => '$e', 'text', isNot(contains('made-up-pass'))),
        ),
        reason: url,
      );
    }
  });

  test('an edit at the server\'s other address answers that address, and '
      'keeps the cookie stored there only when it names no headers', () async {
    const lan = 'http://10.0.0.2:3000';
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    final registry = await storage.getOpenWebUiRegistryStrict();
    final saved = registry.server(registry.account(account)!.serverId)!;
    await storage.saveServer(
      OpenWebUiServer(
        id: saved.id,
        name: saved.name,
        endpoints: [
          ...saved.endpoints,
          OpenWebUiEndpoint(id: 'lan', url: lan),
        ],
      ),
    );
    for (final (headers, names) in [
      (const {'Cookie': 'proxy=lan'}, ['Cookie']),
      (null, ['Cookie']),
      (const <String, String>{}, <String>[]),
    ]) {
      final summary = await servers.update(
        ServerDraft(
          id: account,
          name: 'Fake',
          url: lan,
          customHeaders: headers,
        ),
      );
      expect(summary.url, lan);
      expect(summary.customHeaderNames, names, reason: '$headers');
    }
  });

  test('moving to another address ends the session first', () async {
    final moved = 'http://127.0.0.1:${elsewhere.port}';
    final summary = await servers.update(
      ServerDraft(id: account, name: 'Moved', url: moved),
    );
    expect(summary.hasStoredSession, isFalse);
    final status = await servers.status();
    expect(status.activeServerId, account);
    expect(sentElsewhere, isNotEmpty, reason: 'the status asks the new one');
    // The session belongs to the old address; its bearer never goes to the
    // new one.
    expect(sentElsewhere.whereType<String>(), isEmpty);
    expect((await auth.status()).isAuthenticated, isFalse);
  });

  test('a rename leaves an international address as saved; a typed one is '
      'converted', () async {
    // Loopback, on a port nothing answers.
    const before = 'http://b\u00fccher.localhost:1';
    await runtime.container
        .read(optimizedStorageServiceProvider)
        .editServerConfig(account, (stored) => stored.copyWith(url: before));
    final renamed = await servers.update(
      ServerDraft(id: account, name: 'Renamed again', url: before),
    );
    expect(renamed.name, 'Renamed again');
    expect(renamed.url, before);
    final moved = await servers.update(
      ServerDraft(id: account, name: 'Moved', url: '$before/base'),
    );
    expect(moved.url, 'http://xn--bcher-kva.localhost:1/base');
  });
}
