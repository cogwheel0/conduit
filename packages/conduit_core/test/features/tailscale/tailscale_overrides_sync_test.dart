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
import 'package:conduit_core/features/tailscale/services/always_servers_flag.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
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

  // Capy on #1862, and the maintainer's call: a list that fails to read
  // holds back only while it may hold a server set to Always.
  group('a saved-server list that fails to read', () {
    setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
    tearDown(PreferencesStore.debugReset);

    final own = Uri.parse('https://chat.example.org/api/v1/chats/');

    /// Every list readable but [failing], which reads once [readable] says.
    ({ProviderContainer container, TailscaleRouter router}) withFailing(
      SavedServerList failing,
      bool Function() readable, {
      TailscaleConfig config = const TailscaleConfig(),
      TailscaleStatus status = const TailscaleStatus(),
    }) {
      Future<T> read<T>(SavedServerList list, T value) async {
        if (list == failing && !readable()) {
          throw StateError('the store is unreadable');
        }
        return value;
      }

      final router = TailscaleRouter()
        ..updateState(config: config, status: status, configLoaded: true);
      final container = ProviderContainer(
        overrides: [
          tailscaleRouterProvider.overrideWithValue(router),
          serverConfigsProvider.overrideWith(
            (ref) => read(SavedServerList.openWebUi, const <ServerConfig>[]),
          ),
          libreChatRegistryProvider.overrideWith(
            () => _ReadRegistry(
              () => read(SavedServerList.libreChat, const LibreChatRegistry()),
            ),
          ),
          directConnectionProfilesProvider.overrideWith(
            () => _ReadProfiles(
              () => read(
                SavedServerList.direct,
                const <DirectConnectionProfile>[],
              ),
            ),
          ),
          hermesConnectionsProvider.overrideWithValue(const []),
        ],
      );
      addTearDown(container.dispose);
      container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
      return (container: container, router: router);
    }

    void flag(SavedServerList list, {required bool holdsAlways}) {
      final flag = AlwaysServersFlag(list);
      flag.readFinished(flag.readStarted(), hasAlways: holdsAlways);
    }

    final states = <String, (TailscaleConfig, TailscaleStatus)>{
      'switch off': (const TailscaleConfig(), const TailscaleStatus()),
      'no library': (
        const TailscaleConfig(),
        const TailscaleStatus(state: TailscaleConnectionState.unavailable),
      ),
    };

    for (final list in SavedServerList.values) {
      for (final MapEntry(key: state, value: (config, status))
          in states.entries) {
        test('${list.name}, $state, never held an Always server: nothing '
            'waits or is refused, the account\'s own server included', () {
          fakeAsync((time) {
            flag(list, holdsAlways: false);
            time.flushMicrotasks();
            final (:container, :router) = withFailing(
              list,
              () => false,
              config: config,
              status: status,
            );
            time.elapse(Duration.zero);
            for (final waited in [false, true]) {
              check(
                router.decide(
                  own,
                  explicitOverride: ServerTailscaleRouting.auto,
                  waited: waited,
                ),
              ).isA<TailscaleDirectRoute>();
            }
          });
        });

        test('${list.name}, $state, held an Always server: refused, read '
            'again on its own, then let go', () {
          fakeAsync((time) {
            flag(list, holdsAlways: true);
            time.flushMicrotasks();
            var readable = false;
            final (:container, :router) = withFailing(
              list,
              () => readable,
              config: config,
              status: status,
            );
            final releases = <int>[];
            container.listen(tailscaleReleasesProvider, (_, next) {
              releases.add(next);
            });
            time.elapse(Duration.zero);
            check(
              router.decide(
                own,
                explicitOverride: ServerTailscaleRouting.auto,
                waited: true,
              ),
            ).isA<TailscaleRefusedRoute>();

            readable = true;
            time.elapse(const Duration(seconds: 5));
            check(
              router.decide(own, explicitOverride: ServerTailscaleRouting.auto),
            ).isA<TailscaleDirectRoute>();
            check(releases).length.equals(1);
          });
        });
      }

      test('${list.name}, flag never written: counts as having held one', () {
        fakeAsync((time) {
          final (:container, :router) = withFailing(list, () => false);
          time.elapse(Duration.zero);
          check(
            router.decide(
              own,
              explicitOverride: ServerTailscaleRouting.auto,
              waited: true,
            ),
          ).isA<TailscaleRefusedRoute>();
        });
      });
    }

    test('a list that keeps failing is read again on a lengthening '
        'schedule', () {
      fakeAsync((time) {
        flag(SavedServerList.libreChat, holdsAlways: true);
        time.flushMicrotasks();
        var reads = 0;
        withFailing(SavedServerList.libreChat, () {
          reads++;
          return false;
        });
        time.elapse(Duration.zero);
        check(reads).equals(1);
        for (final (after, total) in [(5, 2), (10, 3), (20, 4), (40, 5)]) {
          time.elapse(Duration(seconds: after));
          check(because: 'after $after s more', reads).equals(total);
        }
      });
    });
  });
}

final class _ReadRegistry extends LibreChatRegistryController {
  _ReadRegistry(this._read);
  final Future<LibreChatRegistry> Function() _read;

  @override
  Future<LibreChatRegistry> build() => _read();
}

final class _ReadProfiles extends DirectConnectionProfilesController {
  _ReadProfiles(this._read);
  final Future<List<DirectConnectionProfile>> Function() _read;

  @override
  Future<List<DirectConnectionProfile>> build() => _read();
}
