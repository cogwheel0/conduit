import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Registry extends LibreChatRegistryController {
  @override
  Future<LibreChatRegistry> build() async =>
      const LibreChatRegistry(accounts: <LibreChatAccount>[]);
}

final class _Profiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

void main() {
  final always = Uri.parse('https://ai.internal.lan/api/models');
  final elsewhere = Uri.parse('https://pictures.example.org/tide.png');

  ({ProviderContainer container, TailscaleRouter router}) start(
    Future<List<ServerConfig>> Function() saved,
  ) {
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(enabled: true),
        status: const TailscaleStatus(
          state: TailscaleConnectionState.needsLogin,
        ),
      );
    final container = ProviderContainer(
      overrides: [
        tailscaleRouterProvider.overrideWithValue(router),
        serverConfigsProvider.overrideWith((ref) => saved()),
        libreChatRegistryProvider.overrideWith(_Registry.new),
        directConnectionProfilesProvider.overrideWith(_Profiles.new),
        hermesConnectionsProvider.overrideWithValue(const []),
      ],
    );
    addTearDown(container.dispose);
    container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
    return (container: container, router: router);
  }

  /// A client as the app-wide one is made, naming no routing; it dials
  /// nothing real.
  ({HttpClient client, List<String> dialed}) clientFor(TailscaleRouter router) {
    final client = TailscaleHttpOverrides(router: router)
        .createHttpClient(null);
    addTearDown(() => client.close(force: true));
    final dialed = <String>[];
    client.connectionFactory = (uri, proxyHost, proxyPort) {
      dialed.add(uri.host);
      return Future.error(const SocketException('test stops here'));
    };
    return (client: client, dialed: dialed);
  }

  test('a request naming no routing waits while the saved servers are '
      'read, then takes the route they give', () async {
    final saved = Completer<List<ServerConfig>>();
    final (:container, :router) = start(() => saved.future);
    await container.read(libreChatRegistryProvider.future);
    await container.read(directConnectionProfilesProvider.future);
    container.read(tailscaleServerOverridesSyncProvider);

    check(router.decide(always)).isA<TailscaleRefusedRoute>()
      ..has((it) => it.reason, 'reason').equals(TailscaleRefusalReason.starting)
      ..has((it) => it.pending, 'pending').isTrue();

    saved.complete(const [
      ServerConfig(
        id: 'lab',
        name: 'Lab',
        url: 'https://ai.internal.lan',
        tailscaleRouting: ServerTailscaleRouting.always,
      ),
    ]);
    await container.read(serverConfigsProvider.future);
    container.read(tailscaleServerOverridesSyncProvider);

    check(router.decide(always)).isA<TailscaleRefusedRoute>()
      ..has(
        (it) => it.reason,
        'reason',
      ).equals(TailscaleRefusalReason.needsLogin)
      ..has((it) => it.pending, 'pending').isFalse();
    check(router.decide(elsewhere)).isA<TailscaleDirectRoute>();
  });

  // #1860, the maintainer's call: until every saved server's routing is
  // read, a request that names none is refused, never guessed.
  test('a request naming no routing is refused when the saved servers are '
      'still unread at the end of its wait, and goes once they are read', () {
    fakeAsync((time) {
      final saved = Completer<List<ServerConfig>>();
      final (:container, :router) = start(() => saved.future);
      final releases = <int>[];
      container.listen(tailscaleReleasesProvider, (_, next) {
        releases.add(next);
      });
      time.elapse(Duration.zero);
      final (:client, :dialed) = clientFor(router);

      Object? failure;
      client
          .getUrl(elsewhere)
          .then<void>((_) {}, onError: (Object e) => failure = e);
      time.elapse(const Duration(seconds: 11));
      check(failure).isA<TailscaleRouteRefused>()
        ..has(
          (it) => it.reason,
          'reason',
        ).equals(TailscaleRefusalReason.starting)
        ..has((it) => it.pending, 'pending').isFalse();
      check(dialed).isEmpty();
      check(releases).isEmpty();

      saved.complete(const []);
      time.elapse(Duration.zero);
      check(releases).length.equals(1);

      client
          .getUrl(elsewhere)
          .then<void>((_) {}, onError: (Object e) => failure = e);
      time.elapse(Duration.zero);
      check(dialed).deepEquals(['pictures.example.org']);

      // Read again: nothing was held meanwhile, nothing more to release.
      container.invalidate(serverConfigsProvider);
      time.elapse(Duration.zero);
      check(releases).length.equals(1);
    });
  });

  test('a list that fails to read leaves such requests refused until it '
      'reads', () {
    fakeAsync((time) {
      var readable = false;
      final (:container, :router) = start(
        () async => readable
            ? const <ServerConfig>[]
            : throw StateError('the store is unreadable'),
      );
      final releases = <int>[];
      container.listen(tailscaleReleasesProvider, (_, next) {
        releases.add(next);
      });
      time.elapse(Duration.zero);

      check(router.decide(elsewhere, waited: true))
          .isA<TailscaleRefusedRoute>()
          .has((it) => it.pending, 'pending')
          .isFalse();

      readable = true;
      container.invalidate(serverConfigsProvider);
      time.elapse(Duration.zero);
      check(router.decide(elsewhere)).isA<TailscaleDirectRoute>();
      check(releases).length.equals(1);
    });
  });
}
