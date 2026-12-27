import 'package:checks/checks.dart';
import 'package:conduit_core/features/artifacts/made_item.dart';
import 'package:conduit_core/features/artifacts/made_item_opening.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _id = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';

void main() {
  ProviderContainer containerFor(
    String? url, {
    ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
    bool notes = true,
    TailscaleRouter? router,
  }) {
    final api = url == null
        ? null
        : ApiService(
            serverConfig: ServerConfig(
              id: 'harbour',
              name: 'Harbour',
              url: url,
              tailscaleRouting: routing,
            ),
            workerManager: WorkerManager(),
          );
    if (api != null) addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        tailscaleRouterProvider.overrideWithValue(router ?? TailscaleRouter()),
        notesFeatureEnabledProvider.overrideWithBuild((_, _) => notes),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  MadeItemOpening opening(
    String? url, {
    ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
    bool notes = true,
  }) => containerFor(
    url,
    routing: routing,
    notes: notes,
  ).read(madeItemOpeningProvider);

  test('a canvas opens at its page on the server, with nothing else of the '
      'saved address', () {
    final found = opening('https://ada:tide@chat.example.com:8443/ai/?key=1#x');
    check(found.opens(MadeItemKind.canvas)).isTrue();
    check('${found.canvasAddress(_id)}')
        .equals('https://chat.example.com:8443/ai/canvases/$_id');
    check('${found.canvasAddress('../a b?c')}').not((it) => it.contains('?'));
  });

  test('a canvas is its title alone where no browser reaches the server', () {
    for (final found in [
      opening(null),
      opening(
        'https://chat.example.com',
        routing: ServerTailscaleRouting.always,
      ),
    ]) {
      check(found.opens(MadeItemKind.canvas)).isFalse();
      check(found.canvasAddress(_id)).isNull();
      check(found.opens(MadeItemKind.note)).isTrue();
    }
  });

  test("a canvas follows whether Conduit's own Tailscale carries a server on "
      'Automatic', () async {
    void set(
      TailscaleRouter router,
      TailscaleConnectionState state, {
      bool enabled = true,
    }) => router.updateState(
      config: TailscaleConfig(enabled: enabled),
      status: TailscaleStatus(
        state: state,
        magicDnsSuffix: 'tail1234.ts.net',
        selfIp: '100.64.0.1',
        proxyPort: 41641,
        proxyUsername: 'u-session',
        proxyTailnetUsername: 'u-session-tailnet',
        proxyPassword: 'synthetic',
      ),
    );

    final router = TailscaleRouter();
    set(router, TailscaleConnectionState.disabled, enabled: false);
    final container = containerFor(
      'http://chat.tail1234.ts.net',
      router: router,
    );
    final seen = <bool>[];
    container.listen(
      madeItemOpeningProvider,
      (_, now) => seen.add(now.opens(MadeItemKind.canvas)),
      fireImmediately: true,
    );
    check(seen).deepEquals([true]);

    for (final (state, enabled) in [
      (TailscaleConnectionState.connected, true),
      // Not up again yet: still no route the browser has.
      (TailscaleConnectionState.needsLogin, true),
      (TailscaleConnectionState.disabled, false),
    ]) {
      set(router, state, enabled: enabled);
      await pumpEventQueue();
    }
    check(seen).deepEquals([true, false, true]);
  });

  test('a note opens only for an account with notes', () {
    final found = opening('https://chat.example.com', notes: false);
    check(found.opens(MadeItemKind.note)).isFalse();
    check(found.opens(MadeItemKind.canvas)).isTrue();
  });
}
