@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/account_storage_isolation.dart'
    show openWebUiAccountUserBindProvider;
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show HttpsOnlyOrigins;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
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

  /// While set, whose account a sign-in was is recorded only once it is done.
  Completer<void>? recordsUser;

  setUp(() async {
    HttpsOnlyOrigins.debugReset();
    addTearDown(HttpsOnlyOrigins.debugReset);
    final folder = Directory.systemTemp.createTempSync('server-https-test');
    addTearDown(() => folder.deleteSync(recursive: true));
    network = await _RedirectsToHttps.start();
    final before = HttpOverrides.current;
    HttpOverrides.global = network;
    addTearDown(() => HttpOverrides.global = before);
    recordsUser = null;
    runtime = await startTestCore(
      folder,
      overrides: [
        openWebUiAccountUserBindProvider.overrideWith((ref) {
          final storage = ref.watch(optimizedStorageServiceProvider);
          return (account, user) async {
            await recordsUser?.future;
            await storage.bindAccountUser(account, user);
          };
        }),
      ],
    );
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
        ('$http:8080', '$https:8080'),
        // Taken there by itself.
        ('chat.example', null),
        ('chat.example:8080', '$https:8080'),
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

  test('at a port of its own, too', () async {
    final account = await add('$http:8080');
    final asked = await servers.signInHttps(
      SignInHttpsRequest(accountId: account.id, ldap: false),
    );
    check(asked.address).equals('$https:8080');
    final moved = await servers.useHttps(
      ServerUseHttpsRequest(accountId: account.id, address: asked.address),
    );
    check(moved.outcome).equals(ServerAddressChangeOutcome.done);
    check(await urls()).deepEquals(['$https:8080']);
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

  for (final typed in ['chat.example', 'chat.example:80']) {
    test('a saved https address typed as $typed is that one, and keeps the '
        'Tailscale setting another window gave it', () async {
      final account = await add(https);
      final storage = runtime.container.read(optimizedStorageServiceProvider);
      Future<OpenWebUiEndpoint> stored() async => (await storage
              .getOpenWebUiRegistryStrict())
          .server(account.serverId)!
          .endpoints
          .single;
      final id = (await stored()).id;
      const filled = ServerAddressForm(url: https);
      await storage.editServerEndpoints(
        account.serverId,
        (_) => [
          OpenWebUiEndpoint(
            id: id,
            url: https,
            tailscaleRouting: ServerTailscaleRouting.never,
          ),
        ],
      );
      final found = await servers.check(
        ServerAddressCheckRequest(
          serverId: account.serverId,
          endpointId: id,
          form: filled.copyWith(url: typed),
          filledWith: filled,
        ),
      );
      check(found.outcome).equals(ServerAddressCheckOutcome.answered);
      await servers.save(ServerAddressSaveRequest(checkId: found.checkId!));
      check(await stored())
        ..has((it) => it.url, 'url').equals(https)
        ..has((it) => it.tailscaleRouting, 'routing')
            .equals(ServerTailscaleRouting.never);
    });
  }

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

  for (final recorded in [true, false]) {
  test('a yes is for the address that was asked about: with another one in use '
      'by then, it is asked again and no session is sent'
      '${recorded ? '' : ', also right after the sign-in'}', () async {
    network.redirects = false;
    final account = await add(http);
    final recording = recordsUser = recorded ? null : Completer<void>();
    addTearDown(() => recording?.complete());
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    network.redirects = true;
    await save(
      account,
      OpenWebUiEndpoint(id: 'else', url: 'http://else.example'),
    );
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    final replies = servers.replies = _Replies();
    // Where the account's session was sent to ask whose it is.
    final FakeOwuiAuthServer(:requests, :headersSeen) = network.server;
    void forget() {
      requests.clear();
      headersSeen.clear();
    }

    Set<String?> sentTo() => {
      for (final (index, request) in requests.indexed)
        if (request == 'GET /api/v1/auths/') headersSeen[index]['host'],
    };
    forget();
    Future<ServerAddressSaveResult> ask({
      String? id,
      bool send = false,
      bool stop = false,
    }) => servers.useHttps(
      ServerUseHttpsRequest(
        accountId: account.id,
        confirmationId: id,
        sendSessionConfirmed: send,
        stopReplies: stop,
      ),
    );
    void asks(
      ServerAddressSaveResult result,
      ServerAddressConfirmation question,
      String host,
    ) {
      check(result.outcome)
          .equals(ServerAddressChangeOutcome.needsConfirmation);
      check(result.confirmation).equals(question);
      check(result.confirmationId).isNotNull();
      if (question == ServerAddressConfirmation.sendSession) {
        check(result.host).equals(host);
      }
    }

    const session = ServerAddressConfirmation.sendSession;
    const reply = ServerAddressConfirmation.replyInProgress;
    final first = await ask();
    asks(first, session, 'chat.example');
    // A yes to nothing.
    asks(await ask(send: true, stop: true), session, 'chat.example');
    check(sentTo()).isEmpty();
    final second = await ask(id: first.confirmationId, send: true);
    asks(second, reply, 'chat.example');
    check(sentTo()).deepEquals({'chat.example'});

    await storage.editServerEndpoints(
      account.serverId,
      (endpoints) => [...endpoints.reversed],
    );
    await storage.selectEndpoint(account.serverId, 'else');
    await runtime.container
        .read(openWebUiRouteResolverProvider.notifier)
        .resolve();
    forget();
    final third = await ask(id: second.confirmationId, send: true, stop: true);
    asks(third, session, 'else.example');
    check(sentTo()).isEmpty();
    // What it was not asked under this one, the answering reply, is asked too.
    final fourth = await ask(id: third.confirmationId, send: true, stop: true);
    asks(fourth, reply, 'else.example');
    check(replies.stopped).equals(0);
    final done = await ask(id: fourth.confirmationId, send: true, stop: true);
    check(done.outcome).equals(ServerAddressChangeOutcome.done);
    check(replies.stopped).equals(1);
    check(sentTo()).deepEquals({'else.example'});
    check(await addresses(account)).deepEquals(['https://else.example', http]);
  });
  }

  for (final from in ['$http:8080', http]) {
    test('a server at $from that sends on to port 8443 moves there, and its '
        'headers, certificate and session only go after a yes', () async {
      network.redirects = false;
      final account = await add(from);
      await auth.loginWithPassword(
        const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
      );
      final (:certificate, :key) = await _clientCertificate();
      await runtime.container
          .read(optimizedStorageServiceProvider)
          .editServerEndpoints(
            account.serverId,
            (endpoints) => [
              OpenWebUiEndpoint(
                id: endpoints.single.id,
                url: from,
                customHeaders: const {'X-API-Key': 'synthetic'},
                mtlsCertificateChainPem: certificate,
                mtlsPrivateKeyPem: key,
              ),
            ],
          );
      await runtime.container
          .read(openWebUiRouteResolverProvider.notifier)
          .resolve();
      network
        ..redirects = true
        ..securePort = 8443
        ..certificatesTo.clear();
      network.server
        ..requests.clear()
        ..headersSeen.clear();
      Set<String?> sentTo(String header) => {
        for (final headers in network.server.headersSeen)
          if (headers[header] != null) headers['host'],
      };
      const there = 'chat.example:8443';

      final asked = await servers.useHttps(
        ServerUseHttpsRequest(accountId: account.id),
      );
      check(asked.outcome)
          .equals(ServerAddressChangeOutcome.needsConfirmation);
      check(asked.confirmation)
          .equals(ServerAddressConfirmation.sendSession);
      check(asked.host).equals(there);
      check(sentTo('host')).not((it) => it.contains(there));
      check(network.certificatesTo).not((it) => it.contains(there));
      check(await addresses(account)).deepEquals([from]);

      final moved = await servers.useHttps(
        ServerUseHttpsRequest(
          accountId: account.id,
          confirmationId: asked.confirmationId,
          sendSessionConfirmed: true,
        ),
      );
      check(moved.outcome).equals(ServerAddressChangeOutcome.done);
      check(await addresses(account)).deepEquals(['$https:8443']);
      for (final header in ['authorization', 'x-api-key']) {
        check(because: header, sentTo(header)).contains(there);
      }
      check(network.certificatesTo).contains(there);
    });

    test('a server at $from uses the https address on another port saved '
        'beside it, though http sends nobody on any more', () async {
      network.redirects = false;
      final account = await add(from);
      await save(account, OpenWebUiEndpoint(id: 'far', url: '$https:8443'));
      final moved = await servers.useHttps(
        ServerUseHttpsRequest(accountId: account.id),
      );
      check(moved.outcome).equals(ServerAddressChangeOutcome.done);
      check(await addresses(account)).deepEquals(['$https:8443', from]);
    });
  }

  test("a yes to stopping a reply stops none of another account's that began "
      'meanwhile', () async {
    network.redirects = false;
    final first = await add(http);
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    network.redirects = true;
    final replies = servers.replies = _Replies();
    Future<ServerAddressSaveResult> ask([String? id]) => servers.useHttps(
      ServerUseHttpsRequest(
        accountId: first.id,
        confirmationId: id,
        sendSessionConfirmed: id != null,
        stopReplies: id != null,
      ),
    );
    void asks(ServerAddressSaveResult result) {
      check(result.confirmation)
          .equals(ServerAddressConfirmation.replyInProgress);
      check(replies.stopped).equals(0);
    }

    final asked = await ask((await ask()).confirmationId);
    asks(asked);
    final second = await add(http);
    check(second.id).not((it) => it.equals(first.id));
    check(second.serverId).equals(first.serverId);
    replies.running = {'second'};
    final again = await ask(asked.confirmationId);
    asks(again);
    // One of those asked about has ended since: the yes still counts.
    replies.running = {'second', 'third'};
    final both = await ask(again.confirmationId);
    asks(both);
    replies.running = {'third'};
    final done = await ask(both.confirmationId);
    check(done.outcome).equals(ServerAddressChangeOutcome.done);
    check(replies.stopped).equals(1);
  });

  test('a server being added moves to the https address saved beside its http '
      'one, though http sends nobody on any more', () async {
    network.redirects = false;
    final account = await add(http);
    await save(account, OpenWebUiEndpoint(id: 'secure', url: https));
    final moved = await servers.useHttps(
      const ServerUseHttpsRequest(
        server: ServerDraft(name: 'Lab', url: http),
      ),
    );
    check(moved.outcome).equals(ServerAddressChangeOutcome.done);
    check(await addresses(account)).deepEquals([https, http]);
    check(await urls()).deepEquals([https]);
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

/// A reply that arrives through the address in use until it is stopped.
final class _Replies implements AddressReplies {
  var stopped = 0;

  /// The answers running now.
  Set<Object> running = {'first'};

  @override
  bool get addressAnswering => stopped == 0;

  @override
  Set<Object> get addressAnswers => running;

  @override
  Future<void> stopAddressAnswers() async => stopped++;
}

/// A client certificate, a real one: an invalid one is shown to nobody.
Future<({String certificate, String key})> _clientCertificate() async {
  final folder = Directory.systemTemp.createTempSync('server-https-tls');
  addTearDown(() => folder.deleteSync(recursive: true));
  final made = await Process.run('openssl', [
    ...['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1'],
    ...['-subj', '/CN=ada', '-keyout', '${folder.path}/key.pem'],
    ...['-out', '${folder.path}/certificate.pem'],
  ]);
  check(because: '${made.stderr}', made.exitCode).equals(0);
  return (
    certificate: File('${folder.path}/certificate.pem').readAsStringSync(),
    key: File('${folder.path}/key.pem').readAsStringSync(),
  );
}

/// Any host, on loopback: http is sent on to https, which is an Open WebUI
/// server.
final class _RedirectsToHttps extends HttpOverrides {
  _RedirectsToHttps(this.server, this._http);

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
      final host = request.headers.value(HttpHeaders.hostHeader)!;
      final port = network.securePort;
      request.response
        ..statusCode = HttpStatus.movedPermanently
        ..headers.set(
          HttpHeaders.locationHeader,
          'https://${port == null ? host : '${host.split(':').first}:$port'}'
          '${request.uri}',
        )
        ..close().ignore();
    });
    return network = _RedirectsToHttps(owui, http.port);
  }

  /// What answers at https.
  final FakeOwuiAuthServer server;
  final int _http;
  var redirects = true;

  /// Where connections were made with a client certificate to show.
  final certificatesTo = <String>[];

  /// The port it sends on to; null for the one asked.
  int? securePort;

  /// Done before the next answer at http.
  Future<void> Function()? beforeRedirect;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (url, _, _) async {
          if (context != null) certificatesTo.add(url.authority);
          return ConnectionTask.fromSocket(
            Socket.connect(
              InternetAddress.loopbackIPv4,
              url.isScheme('http') && redirects
                  ? _http
                  : Uri.parse(server.url).port,
            ),
            () {},
          );
        };
}
