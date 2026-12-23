@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/tailscale_service.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// The Tailscale rule of the window a proxy's sign-in page opens in, while a
/// saved server's address is changed.
void main() {
  test(
    'the sign-in window of a proxy follows what is saved: the edit of an '
    'address set to Always is refused, and leaves the host at Always',
    () async {
      final temporary = Directory.systemTemp.createTempSync(
        'proxy-window-test',
      );
      addTearDown(() => temporary.deleteSync(recursive: true));
      final runtime = await startTestCore(temporary);
      addTearDown(runtime.dispose);
      const users = {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      };
      final owui = await FakeOwuiAuthServer.start(users: users);
      addTearDown(owui.close);
      final proxied = await FakeOwuiAuthServer.start(
        users: users,
        proxyCookie: '_lab_proxy=let-in',
      );
      addTearDown(proxied.close);
      // The app-wide client, as a host installs it at start.
      final before = HttpOverrides.current;
      HttpOverrides.global = TailscaleHttpOverrides(
        router: TailscaleRouter.instance,
      );
      addTearDown(() => HttpOverrides.global = before);
      final events = EventBus();
      final accounts = AccountsService(runtime.container, events: events);
      addTearDown(accounts.dispose);
      final servers = ServersService(runtime.container, events: events);
      addTearDown(servers.dispose);
      final tailscale = TailscaleService(runtime.container, events: events);
      addTearDown(TailscaleRouter.instance.reset);
      addTearDown(tailscale.close);

      final added = await accounts.add(
        AddAccount(
          server: ServerDraft(name: 'Lab', url: owui.url),
          force: true,
        ),
      );
      final serverId = added.accounts.accounts
          .singleWhere((a) => a.id == added.accounts.activeAccountId)
          .serverId;
      final storage = runtime.container.read(optimizedStorageServiceProvider);
      Future<void> routingAt(String id, ServerTailscaleRouting routing) =>
          storage.editServerEndpoints(
            serverId,
            (saved) => [
              ...saved.where((address) => address.id != id),
              OpenWebUiEndpoint(
                id: id,
                url: proxied.url,
                tailscaleRouting: routing,
              ),
            ],
          );
      // As a save's own path does.
      Future<void> addressesRead() async {
        runtime.container.invalidate(openWebUiSavedAddressesProvider);
        await readSettled(
          runtime.container,
          openWebUiSavedAddressesProvider.future,
        );
        // The router follows on a later turn, which a request from the app
        // always comes after.
        runtime.container.read(tailscaleServerOverridesSyncProvider);
      }

      Future<List<String>> refused() async => (await tailscale.webviewProxy(
        TailscaleWebViewProxyRequest(
          targetUrl: '${proxied.url}/',
          routing: 'never',
        ),
      )).matchDomains;
      Future<ServerAddressCheckResult> check(String routing) => servers.check(
        ServerAddressCheckRequest(
          serverId: serverId,
          endpointId: 'gate',
          form: ServerAddressForm(url: proxied.url, tailscaleRouting: routing),
        ),
      );
      await routingAt('gate', ServerTailscaleRouting.always);
      await runtime.container.read(serverConfigsProvider.future);
      await addressesRead();
      expect(await refused(), contains('127.0.0.1'));

      for (final routing in ['never', 'auto']) {
        final found = await check(routing);
        expect(found.outcome, ServerAddressCheckOutcome.unusable);
        expect(
          found.problem,
          ServerAddressProblemCode.tailscaleAlwaysNotInBuild,
        );
        expect(await refused(), contains('127.0.0.1'));
      }

      // Set to Always by another window while the proxy's sign-in is open, the
      // address is not asked past it with what the sign-in captured.
      await routingAt('gate', ServerTailscaleRouting.auto);
      await addressesRead();
      final open = await check('auto');
      expect(open.outcome, ServerAddressCheckOutcome.behindProxy);
      await routingAt('gate', ServerTailscaleRouting.always);
      await addressesRead();
      final asked = proxied.requests.length;
      final saved = await servers.save(
        ServerAddressSaveRequest(
          checkId: open.checkId!,
          proxy: ExternalAuthCompletion(
            origin: proxied.url,
            cookies: const {'_lab_proxy': 'let-in'},
          ),
        ),
      );
      expect(saved.problem, ServerAddressProblemCode.tailscaleAlwaysNotInBuild);
      expect(proxied.requests, hasLength(asked));

      // A window's rule goes by host: an address set to Always on another port
      // keeps this one's shut too, so its check says why.
      await routingAt('gate', ServerTailscaleRouting.auto);
      await storage.editServerEndpoints(
        serverId,
        (saved) => [
          ...saved,
          OpenWebUiEndpoint(
            id: 'beside',
            url: 'http://127.0.0.1:9',
            tailscaleRouting: ServerTailscaleRouting.always,
          ),
        ],
      );
      await addressesRead();
      expect(await refused(), contains('127.0.0.1'));
      expect(
        (await check('auto')).problem,
        ServerAddressProblemCode.tailscaleAlwaysNotInBuild,
      );
    },
  );

  test('an address saved from a window opened before another one changed it '
      'keeps what that one set', () async {
    final temporary = Directory.systemTemp.createTempSync('address-edit-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    final before = HttpOverrides.current;
    HttpOverrides.global = TailscaleHttpOverrides(
      router: TailscaleRouter.instance,
    );
    addTearDown(() => HttpOverrides.global = before);
    addTearDown(TailscaleRouter.instance.reset);
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    final servers = ServersService(runtime.container, events: EventBus());
    addTearDown(servers.dispose);
    final tailscale = TailscaleService(runtime.container, events: EventBus());
    addTearDown(tailscale.close);
    await tailscale.webviewProxy(const TailscaleWebViewProxyRequest());
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    final serverId = added.accounts.accounts.last.serverId;
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    Future<OpenWebUiEndpoint> stored() async => (await storage
            .getOpenWebUiRegistryStrict())
        .server(serverId)!
        .endpoints
        .single;
    final id = (await stored()).id;
    Future<void> elsewhere({
      String? url,
      ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
      Map<String, String> headers = const {},
    }) => storage.editServerEndpoints(
      serverId,
      (_) => [
        OpenWebUiEndpoint(
          id: id,
          url: url ?? owui.url,
          label: 'Named elsewhere',
          customHeaders: headers,
          allowSelfSignedCertificates: true,
          tailscaleRouting: routing,
        ),
      ],
    );
    // The window opened first, on the address as it was, and adds a header.
    final opened = ServerAddressForm(
      url: owui.url,
      headers: const [ServerAddressHeader(name: 'X-Gone')],
    );
    Future<ServerAddressCheckResult> check() => servers.check(
      ServerAddressCheckRequest(
        serverId: serverId,
        endpointId: id,
        form: opened.copyWith(
          headers: [
            ...opened.headers,
            const ServerAddressHeader(name: 'X-Mine', value: 'typed'),
          ],
        ),
        filledWith: opened,
      ),
    );

    // Set to Always meanwhile: not even the check asks the server directly.
    await elsewhere(routing: ServerTailscaleRouting.always);
    final asked = owui.requests.length;
    expect(
      (await check()).problem,
      ServerAddressProblemCode.tailscaleAlwaysNotInBuild,
    );
    expect(owui.requests, hasLength(asked));

    // Moved to another host meanwhile: what was typed for the old one does
    // not go there, and the move is not undone.
    await elsewhere(url: 'https://moved.example');
    expect((await check()).problem, ServerAddressProblemCode.serverMissing);

    // Anything else set there stays, beside what this window changed.
    await elsewhere(
      routing: ServerTailscaleRouting.never,
      headers: const {'X-Theirs': 'kept'},
    );
    final found = await check();
    expect(found.outcome, ServerAddressCheckOutcome.answered);
    await servers.save(
      ServerAddressSaveRequest(
        checkId: found.checkId!,
        sendSessionConfirmed: true,
      ),
    );
    final after = await stored();
    expect(after.tailscaleRouting, ServerTailscaleRouting.never);
    expect(after.label, 'Named elsewhere');
    expect(after.allowSelfSignedCertificates, isTrue);
    expect(after.customHeaders, {'X-Theirs': 'kept', 'X-Mine': 'typed'});
  });
}
