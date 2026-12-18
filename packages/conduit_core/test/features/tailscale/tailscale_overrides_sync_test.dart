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
import 'package:conduit_core/features/tailscale/services/always_servers_flag.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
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

final class _Reads extends LibreChatRegistryController {
  _Reads(this._read);

  final Future<LibreChatRegistry> Function() _read;

  @override
  Future<LibreChatRegistry> build() => _read();
}

final class _Profiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

void main() {
  final always = Uri.parse('https://ai.internal.lan/api/models');
  final elsewhere = Uri.parse('https://pictures.example.org/tide.png');

  ({ProviderContainer container, TailscaleRouter router}) start(
    Future<List<ServerConfig>> Function() saved, {
    Future<LibreChatRegistry> Function()? libreChat,
  }) {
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
        libreChatRegistryProvider.overrideWith(
          libreChat == null ? _Registry.new : () => _Reads(libreChat),
        ),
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

  // CodeRabbit on #1862: a list read only in part, its value kept for the
  // screens, is not read; it is read again as a failed one is.
  test('a list read only in part leaves such requests refused, and is read '
      'again until it reads whole', () {
    fakeAsync((time) {
      var whole = false;
      final (:container, :router) = start(
        () async => const <ServerConfig>[],
        libreChat: () async {
          final read = LibreChatRegistry(
            accounts: List.unmodifiable(<LibreChatAccount>[]),
          );
          return whole ? read : AlwaysServersFlag.readInPart(read);
        },
      );
      time.elapse(Duration.zero);

      check(router.decide(elsewhere, waited: true))
          .isA<TailscaleRefusedRoute>()
          .has((it) => it.pending, 'pending')
          .isFalse();

      whole = true;
      time.elapse(const Duration(seconds: 5));
      check(router.decide(elsewhere)).isA<TailscaleDirectRoute>();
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
      AlwaysServersFlag(list).reading(() async => 0, (_) => holdsAlways);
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

    // CodeRabbit on #1862: a list being read again (after a save, say)
    // keeps its last value; only a settled read says what it holds now.
    test('a list read again, or whose new read failed, holds back while it '
        'may hold an Always server, and not otherwise', () {
      fakeAsync((time) {
        for (final holdsAlways in [true, false]) {
          flag(SavedServerList.openWebUi, holdsAlways: holdsAlways);
          time.flushMicrotasks();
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
          container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
          time.elapse(Duration.zero);
          check(
            router.decide(own, explicitOverride: ServerTailscaleRouting.auto),
          ).isA<TailscaleDirectRoute>();

          container.invalidate(serverConfigsProvider);
          time.elapse(Duration.zero);
          final whileReading = router.decide(
            own,
            explicitOverride: ServerTailscaleRouting.auto,
          );
          pending!.completeError(StateError('the store is unreadable'));
          time.elapse(Duration.zero);
          final afterFailing = router.decide(
            own,
            explicitOverride: ServerTailscaleRouting.auto,
            waited: true,
          );
          if (holdsAlways) {
            check(whileReading).isA<TailscaleRefusedRoute>();
            check(afterFailing).isA<TailscaleRefusedRoute>();
          } else {
            check(whileReading).isA<TailscaleDirectRoute>();
            check(afterFailing).isA<TailscaleDirectRoute>();
          }
          container.dispose();
        }
      });
    });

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
