import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/misc.dart' show Override;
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

  // Pullfrog on #1862: at launch, a request to a server saved as Always
  // went out before its list was read. It waits for the lists, and is
  // decided again when they arrive.
  test('a request naming no routing made while the saved servers load '
      'waits, and takes their route when they arrive', () {
    fakeAsync((time) {
      final saved = Completer<List<ServerConfig>>();
      final (:container, :router) = start(() => saved.future);
      time.elapse(Duration.zero);
      final (:client, :dialed) = clientFor(router);

      Object? failure;
      client
          .getUrl(always)
          .then<void>((_) {}, onError: (Object e) => failure = e);
      time.elapse(const Duration(seconds: 2));
      check(failure).isNull();

      saved.complete(const [
        ServerConfig(
          id: 'lab',
          name: 'Lab',
          url: 'https://ai.internal.lan',
          tailscaleRouting: ServerTailscaleRouting.always,
        ),
      ]);
      time.elapse(Duration.zero);
      check(failure)
          .isA<TailscaleRouteRefused>()
          .has((it) => it.reason, 'reason')
          .equals(TailscaleRefusalReason.needsLogin);
      check(dialed).isEmpty();
    });
  });

  // The maintainer's call on #1862: the wait ends on the routes known by
  // then. A list that never loads holds nothing back (#1864).
  test('a request naming no routing still waiting for a list at its '
      'deadline goes on the routes known then', () {
    fakeAsync((time) {
      final (:container, :router) = start(
        () => Completer<List<ServerConfig>>().future,
      );
      time.elapse(Duration.zero);
      final (:client, :dialed) = clientFor(router);

      Object? failure;
      client
          .getUrl(elsewhere)
          .then<void>((_) {}, onError: (Object e) => failure = e);
      time.elapse(const Duration(seconds: 9));
      check(dialed).isEmpty();
      time.elapse(const Duration(seconds: 2));
      check(dialed).deepEquals(['pictures.example.org']);
      check(failure).isA<SocketException>();
    });
  });

  // Pullfrog on #1862: a server saved as Automatic on another port of a
  // host whose other server is set to Always keeps its own setting; only a
  // port no saved server owns is Always too.
  group('an Automatic server beside an Always one on its host', () {
    const host = 'http://192.168.40.7';
    final sibling = Uri.parse('$host:11434/api/tags');
    final unsaved = Uri.parse('$host:8443/');
    final always = <ServerConfig>[
      const ServerConfig(
        id: 'lab',
        name: 'Lab',
        url: '$host:3000',
        tailscaleRouting: ServerTailscaleRouting.always,
      ),
    ];

    final lists = <String, List<Override>>{
      'Open WebUI': [
        serverConfigsProvider.overrideWith(
          (ref) async => [
            ...always,
            const ServerConfig(id: 'tide', name: 'Tide', url: '$host:11434'),
          ],
        ),
        libreChatRegistryProvider.overrideWith(_Registry.new),
        directConnectionProfilesProvider.overrideWith(_Profiles.new),
        hermesConnectionsProvider.overrideWithValue(const []),
      ],
      'LibreChat': [
        serverConfigsProvider.overrideWith((ref) async => always),
        libreChatRegistryProvider.overrideWith(
          () => _ReadRegistry(
            () async => const LibreChatRegistry(
              accounts: [
                LibreChatAccount(
                  id: 'lc-1',
                  server: LibreChatServer(baseUrl: '$host:11434'),
                  userId: 'u-1',
                ),
              ],
            ),
          ),
        ),
        directConnectionProfilesProvider.overrideWith(_Profiles.new),
        hermesConnectionsProvider.overrideWithValue(const []),
      ],
      'Direct connections': [
        serverConfigsProvider.overrideWith((ref) async => always),
        libreChatRegistryProvider.overrideWith(_Registry.new),
        directConnectionProfilesProvider.overrideWith(
          () => _ReadProfiles(
            () async => [
              DirectConnectionProfile(
                id: 'tide-ollama',
                name: 'Tide Ollama',
                adapterKey: 'ollama',
                baseUrl: '$host:11434',
              ),
            ],
          ),
        ),
        hermesConnectionsProvider.overrideWithValue(const []),
      ],
      'Hermes': [
        serverConfigsProvider.overrideWith((ref) async => always),
        libreChatRegistryProvider.overrideWith(_Registry.new),
        directConnectionProfilesProvider.overrideWith(_Profiles.new),
        hermesConnectionsProvider.overrideWithValue(const [
          HermesConnectionProfile(
            id: 'tide-hermes',
            name: 'Tide Hermes',
            documentTrustPrincipalId: 'tide-hermes',
            baseUrl: '$host:11434',
          ),
        ]),
      ],
    };

    for (final MapEntry(key: list, value: overrides) in lists.entries) {
      test('saved in $list: keeps Automatic; an unsaved port is Always', () {
        fakeAsync((time) {
          final router = TailscaleRouter()
            ..updateState(
              config: const TailscaleConfig(),
              status: const TailscaleStatus(),
              configLoaded: true,
            );
          final container = ProviderContainer(
            overrides: [
              tailscaleRouterProvider.overrideWithValue(router),
              ...overrides,
            ],
          );
          addTearDown(container.dispose);
          container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
          time.elapse(Duration.zero);

          check(router.decide(sibling)).isA<TailscaleDirectRoute>();
          check(router.decide(unsaved)).isA<TailscaleRefusedRoute>();
        });
      });
    }
  });

  // CodeRabbit on #1862: with the built-in switch turned off, a tailnet
  // address set to Automatic is the system Tailscale app's to carry.
  test('turning the built-in switch off lets what it held go', () {
    fakeAsync((time) {
      final router = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(
            state: TailscaleConnectionState.needsLogin,
          ),
          configLoaded: true,
        );
      final container = ProviderContainer(
        overrides: [
          tailscaleRouterProvider.overrideWithValue(router),
          tailscaleReadyProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      final releases = <int>[];
      container.listen(tailscaleReleasesProvider, (_, next) {
        releases.add(next);
      });
      time.elapse(Duration.zero);

      router.updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
        configLoaded: true,
      );
      time.elapse(Duration.zero);
      check(releases).length.equals(1);
    });
  });

  // Capy on #1862, and the maintainer's call: a list that fails to read
  // counts as read, and holds nothing back (#1864).
  group('a saved-server list that fails to read', () {
    final own = Uri.parse('https://chat.example.org/api/v1/chats/');

    /// Every list readable but [failing], which throws [failure].
    TailscaleRouter withFailing(
      String failing, {
      required Object failure,
      required TailscaleConfig config,
      required TailscaleStatus status,
    }) {
      Future<T> read<T>(String list, T value) async {
        if (list == failing) throw failure;
        return value;
      }

      final router = TailscaleRouter()
        ..updateState(config: config, status: status, configLoaded: true);
      final container = ProviderContainer(
        overrides: [
          tailscaleRouterProvider.overrideWithValue(router),
          serverConfigsProvider.overrideWith(
            (ref) => read('Open WebUI', const <ServerConfig>[]),
          ),
          libreChatRegistryProvider.overrideWith(
            () => _ReadRegistry(
              () => read('LibreChat', const LibreChatRegistry()),
            ),
          ),
          directConnectionProfilesProvider.overrideWith(
            () => _ReadProfiles(
              () => read('Direct', const <DirectConnectionProfile>[]),
            ),
          ),
          hermesConnectionsProvider.overrideWithValue(const []),
        ],
      );
      addTearDown(container.dispose);
      container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
      return router;
    }

    final states = <String, (TailscaleConfig, TailscaleStatus)>{
      'switch off': (const TailscaleConfig(), const TailscaleStatus()),
      'no library': (
        const TailscaleConfig(),
        const TailscaleStatus(state: TailscaleConnectionState.unavailable),
      ),
    };

    // CodeRabbit on #1862: Riverpod retries an Exception (not an Error),
    // and reports the list loading while it waits to: that is a failed
    // list too.
    final failures = <String, Object>{
      'an error': StateError('the store is unreadable'),
      'a retried exception': const FormatException('the store is unreadable'),
    };

    for (final list in ['Open WebUI', 'LibreChat', 'Direct']) {
      for (final MapEntry(key: state, value: (config, status))
          in states.entries) {
        for (final MapEntry(key: kind, value: failure) in failures.entries) {
          test('$list, $state, $kind: nothing waits or is refused, the '
              'account\'s own server included', () {
            fakeAsync((time) {
              final router = withFailing(
                list,
                failure: failure,
                config: config,
                status: status,
              );
              for (final after in [Duration.zero, const Duration(seconds: 1)]) {
                time.elapse(after);
                for (final waited in [false, true]) {
                  check(
                    because: 'after $after',
                    router.decide(
                      own,
                      explicitOverride: ServerTailscaleRouting.auto,
                      waited: waited,
                    ),
                  ).isA<TailscaleDirectRoute>();
                }
              }
            });
          });
        }
      }
    }

    // CodeRabbit on #1862: a list being read again (after a save, say)
    // keeps its last value, which may lack a server just saved as Always.
    test('a list read again waits like one loading, and once its read has '
        'failed holds nothing back', () {
      fakeAsync((time) {
        var reads = 0;
        Completer<List<ServerConfig>>? pending;
        final router = TailscaleRouter()
          ..updateState(
            config: const TailscaleConfig(),
            status: const TailscaleStatus(),
            configLoaded: true,
          );
        final container = ProviderContainer(
          overrides: [
            tailscaleRouterProvider.overrideWithValue(router),
            serverConfigsProvider.overrideWith((ref) {
              reads++;
              return reads == 1
                  ? Future.value(const <ServerConfig>[])
                  : (pending = Completer<List<ServerConfig>>()).future;
            }),
            libreChatRegistryProvider.overrideWith(_Registry.new),
            directConnectionProfilesProvider.overrideWith(_Profiles.new),
            hermesConnectionsProvider.overrideWithValue(const []),
          ],
        );
        addTearDown(container.dispose);
        container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
        time.elapse(Duration.zero);
        check(router.decide(own, explicitOverride: ServerTailscaleRouting.auto))
            .isA<TailscaleDirectRoute>();

        container.invalidate(serverConfigsProvider);
        time.elapse(Duration.zero);
        check(router.decide(own, explicitOverride: ServerTailscaleRouting.auto))
            .isA<TailscaleRefusedRoute>()
            .has((it) => it.pending, 'pending')
            .isTrue();

        pending!.completeError(StateError('the store is unreadable'));
        time.elapse(Duration.zero);
        check(router.decide(own, explicitOverride: ServerTailscaleRouting.auto))
            .isA<TailscaleDirectRoute>();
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
