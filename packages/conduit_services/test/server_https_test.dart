@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// `servers.httpsOffer`, `servers.signInHttps` and `servers.useHttps`, against
/// a server that sends http on to https and answers there as Open WebUI.
void main() {
  const http = 'http://chat.example';
  const https = 'https://chat.example';

  late CoreRuntime runtime;
  late AccountsService accounts;
  late AuthService auth;
  late ServersService servers;
  late _RedirectsToHttps network;

  setUp(() async {
    final folder = Directory.systemTemp.createTempSync('server-https-test');
    addTearDown(() => folder.deleteSync(recursive: true));
    network = await _RedirectsToHttps.start();
    final before = HttpOverrides.current;
    HttpOverrides.global = network;
    addTearDown(() => HttpOverrides.global = before);
    runtime = await startTestCore(folder);
    addTearDown(runtime.dispose);
    final events = EventBus();
    accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    servers = ServersService(runtime.container, events: events);
    addTearDown(servers.dispose);
  });

  Future<AccountSummary> add(String url) async {
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: url),
        force: true,
      ),
    );
    return added.accounts.accounts.singleWhere((a) => a.isActive);
  }

  Future<List<String>> urls() async => [
    for (final account in (await accounts.list()).accounts)
      account.connection.url,
  ];

  test(
    'an http address is offered its https one, and nothing else is',
    () async {
      for (final (typed, offered) in [
        (http, https),
        ('$http/', https),
        (https, null),
        ('$http:8080', null),
        ('http://ada:synthetic@chat.example', null),
        ('http://', null),
      ]) {
        final offer = await servers.httpsOffer(
          ServerHttpsOfferRequest(url: typed),
        );
        check(because: typed, offer.address).equals(offered);
      }
    },
  );

  test('a password is sent on to https, where the server then is', () async {
    final account = await add(http);
    for (final ldap in [false, true]) {
      final asked = await servers.signInHttps(
        SignInHttpsRequest(accountId: account.id, ldap: ldap),
      );
      check(because: 'ldap: $ldap', asked.address).equals(https);
    }

    // What the client was shown counts, also where nobody else is.
    await check(
      auth.loginWithPassword(
        const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
      ),
    ).throws<RpcError>();
    network.redirects = false;
    Future<String?> asked({required bool ldap}) async =>
        (await servers.signInHttps(
          SignInHttpsRequest(accountId: account.id, ldap: ldap),
        )).address;
    check(await asked(ldap: false)).equals(https);
    check(await asked(ldap: true)).isNull();
    network.redirects = true;

    final moved = await servers.useHttps(
      ServerUseHttpsRequest(accountId: account.id, address: https),
    );
    check(moved.outcome).equals(ServerAddressChangeOutcome.done);
    check(await urls()).deepEquals([https]);
    check(await asked(ldap: false)).isNull();
    final signedIn = await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    check(signedIn.isAuthenticated).isTrue();
  });

  test(
    'a server added at https joins the one saved with http, which moves',
    () async {
      final first = await add(http);
      final draft = const ServerDraft(name: 'Lab', url: http);
      final moved = await servers.useHttps(
        ServerUseHttpsRequest(server: draft, address: https),
      );
      check(moved.outcome).equals(ServerAddressChangeOutcome.done);
      final second = await add(https);
      check(second.serverId).equals(first.serverId);
      check(await urls()).every((it) => it.equals(https));

      // With nothing saved there, nothing moves.
      final other = await servers.useHttps(
        const ServerUseHttpsRequest(
          server: ServerDraft(name: 'Else', url: 'http://else.example'),
          address: 'https://else.example',
        ),
      );
      check(other.outcome).equals(ServerAddressChangeOutcome.done);
      check(await urls()).every((it) => it.equals(https));
    },
  );

  /// Two addresses of [account]'s server, with [second] beside its own.
  Future<void> save(AccountSummary account, OpenWebUiEndpoint second) => runtime
      .container
      .read(optimizedStorageServiceProvider)
      .editServerEndpoints(
        account.serverId,
        (endpoints) => [endpoints.first, second],
      );

  Future<List<String>> addresses(AccountSummary account) async => [
    for (final address in (await servers.addresses(
      ServerRef(serverId: account.serverId),
    )).addresses)
      address.url,
  ];

  test('without an address, it is the https one of the address in use, saved '
      'or found', () async {
    final account = await add(http);
    final asked = ServerUseHttpsRequest(accountId: account.id);
    check((await servers.useHttps(asked)).outcome)
        .equals(ServerAddressChangeOutcome.done);
    check(await urls()).deepEquals([https]);
    // In use at https already.
    check((await servers.useHttps(asked)).outcome)
        .equals(ServerAddressChangeOutcome.done);
    check(await addresses(account)).deepEquals([https]);

    final other = await add('http://else.example');
    await save(
      other,
      OpenWebUiEndpoint(id: 'secure', url: 'https://else.example'),
    );
    final used = await servers.useHttps(
      ServerUseHttpsRequest(accountId: other.id),
    );
    check(used.outcome).equals(ServerAddressChangeOutcome.done);
    check(await addresses(other))
        .deepEquals(['https://else.example', 'http://else.example']);
    check(await urls()).contains('https://else.example');
  });

  test('another address chosen while the https one is looked for stays, and '
      'nothing is saved', () async {
    final account = await add(http);
    await save(account, OpenWebUiEndpoint(id: 'again', url: http));
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    network.beforeRedirect = () =>
        storage.selectEndpoint(account.serverId, 'again');
    final moved = await servers.useHttps(
      ServerUseHttpsRequest(accountId: account.id),
    );
    check(network.beforeRedirect).isNull();
    check(moved.outcome).equals(ServerAddressChangeOutcome.notSaved);
    check(await addresses(account)).deepEquals([http, http]);
    check(storage.endpointSelection[account.serverId]).equals('again');
  });

  test('without one to be found, nothing is saved', () async {
    network.redirects = false;
    final account = await add(http);
    final moved = await servers.useHttps(
      ServerUseHttpsRequest(accountId: account.id),
    );
    check(moved.outcome).equals(ServerAddressChangeOutcome.notSaved);
    check(moved.problem).equals(ServerAddressProblemCode.unreachable);
    check(await urls()).deepEquals([http]);
  });

  test('the offer for a host with an international name is taken', () async {
    final account = await add('http://b\u00fccher.example');
    // Saved as it was typed before names were written for lookups.
    await runtime.container
        .read(optimizedStorageServiceProvider)
        .editServerEndpoints(
          account.serverId,
          (endpoints) => [
            OpenWebUiEndpoint(
              id: endpoints.single.id,
              url: 'http://b\u00fccher.example',
            ),
          ],
        );
    final offer = await servers.httpsOffer(
      const ServerHttpsOfferRequest(url: 'http://b\u00fccher.example'),
    );
    check(offer.address).isNotNull();
    final moved = await servers.useHttps(
      ServerUseHttpsRequest(accountId: account.id, address: offer.address),
    );
    check(moved.outcome).equals(ServerAddressChangeOutcome.done);
    check((await urls()).single).startsWith('https://');
  });

  test("only the server's own https address is taken", () async {
    final account = await add(http);
    for (final address in [
      'https://else.example',
      'http://chat.example',
      'https://chat.example/elsewhere',
      'https://chat.example:8443',
    ]) {
      await check(
        servers.useHttps(
          ServerUseHttpsRequest(accountId: account.id, address: address),
        ),
      ).throws<RpcError>();
    }
    check(await urls()).deepEquals([http]);
  });
}

/// Any host, on loopback: http is sent on to https, which is an Open WebUI
/// server.
final class _RedirectsToHttps extends HttpOverrides {
  _RedirectsToHttps(this._owui, this._http);

  static Future<_RedirectsToHttps> start() async {
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    late final _RedirectsToHttps network;
    http.listen((request) async {
      final first = network.beforeRedirect;
      network.beforeRedirect = null;
      await first?.call();
      request.response
        ..statusCode = HttpStatus.movedPermanently
        ..headers.set(
          HttpHeaders.locationHeader,
          'https://${request.headers.value(HttpHeaders.hostHeader)}'
          '${request.uri}',
        )
        ..close().ignore();
    });
    return network = _RedirectsToHttps(Uri.parse(owui.url).port, http.port);
  }

  final int _owui;
  final int _http;
  var redirects = true;

  /// Done before the next answer at http.
  Future<void> Function()? beforeRedirect;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (url, _, _) async => ConnectionTask.fromSocket(
          Socket.connect(
            InternetAddress.loopbackIPv4,
            url.isScheme('http') && redirects ? _http : _owui,
          ),
          () {},
        );
}
