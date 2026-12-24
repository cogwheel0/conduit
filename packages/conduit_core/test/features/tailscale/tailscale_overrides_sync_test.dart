import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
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

/// The accounts' addresses, read once the accounts are: none is unused.
final _addressesOfAccounts = openWebUiSavedAddressesProvider.overrideWith(
  (ref) async => [
    for (final account in await ref.watch(serverConfigsProvider.future))
      (
        serverId: account.id,
        endpointId: account.id,
        url: account.url,
        routing: account.tailscaleRouting,
      ),
  ],
);

/// Sets each saved-server list's marker: null leaves it absent.
void _markers(bool? mayHold, [Iterable<SavedServerList>? lists]) {
  for (final list in lists ?? SavedServerList.values) {
    final key = SavedServersAlwaysMarker.keyOf(list);
    if (mayHold == null) {
      PreferencesStore.instance.remove(key);
    } else {
      PreferencesStore.instance.setBool(key, mayHold);
    }
  }
}

void main() {
  final always = Uri.parse('https://ai.internal.lan/api/models');
  final elsewhere = Uri.parse('https://pictures.example.org/tide.png');

  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    SavedServersAlwaysMarker.debugReset();
  });
  tearDown(PreferencesStore.debugReset);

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
        _addressesOfAccounts,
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

  test('a request naming no routing still waiting for a list at its '
      'deadline goes on the routes known then, when its marker says no', () {
    _markers(false);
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
        _addressesOfAccounts,
        libreChatRegistryProvider.overrideWith(_Registry.new),
        directConnectionProfilesProvider.overrideWith(_Profiles.new),
        hermesConnectionsProvider.overrideWithValue(const []),
      ],
      'LibreChat': [
        serverConfigsProvider.overrideWith((ref) async => always),
        _addressesOfAccounts,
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
        _addressesOfAccounts,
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
        _addressesOfAccounts,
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

  // With the built-in switch off, a tailnet address set to Automatic is
  // the system Tailscale app's to carry.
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

      _markers(false);
      final router = TailscaleRouter()
        ..updateState(config: config, status: status, configLoaded: true);
      final container = ProviderContainer(
        overrides: [
          tailscaleRouterProvider.overrideWithValue(router),
          serverConfigsProvider.overrideWith(
            (ref) => read('Open WebUI', const <ServerConfig>[]),
          ),
          _addressesOfAccounts,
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

    // Riverpod retries an Exception (not an Error), and reports the list
    // loading while it waits to: that is a failed list too.
    final failures = <String, Object>{
      'an error': StateError('the store is unreadable'),
      'a retried exception': const FormatException('the store is unreadable'),
    };

    for (final list in ['Open WebUI', 'LibreChat', 'Direct']) {
      for (final MapEntry(key: state, value: (config, status))
          in states.entries) {
        for (final MapEntry(key: kind, value: failure) in failures.entries) {
          test('$list, $state, $kind, marker no: nothing waits or is '
              'refused, the account\'s own server included', () {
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

    // A list being read again (after a save, say) keeps its last value,
    // which may lack a server just saved as Always.
    // An address set to Always that no account uses is named by nothing else.
    for (final failed in [false, true]) {
      test('Open WebUI addresses ${failed ? 'failed' : 'loading'}, the '
          'accounts read: held back unless the marker says no', () {
        for (final mayHold in [true, false]) {
          fakeAsync((time) {
            _markers(false);
            _markers(mayHold, [SavedServerList.openWebUi]);
            final router = TailscaleRouter()
              ..updateState(
                config: const TailscaleConfig(),
                status: const TailscaleStatus(),
                configLoaded: true,
              );
            final container = ProviderContainer(
              overrides: [
                tailscaleRouterProvider.overrideWithValue(router),
                serverConfigsProvider.overrideWith((ref) async => const []),
                openWebUiSavedAddressesProvider.overrideWith(
                  (ref) => failed
                      ? Future.error(StateError('the store is unreadable'))
                      : Completer<List<SavedAddress>>().future,
                ),
                libreChatRegistryProvider.overrideWith(_Registry.new),
                directConnectionProfilesProvider.overrideWith(_Profiles.new),
                hermesConnectionsProvider.overrideWithValue(const []),
              ],
            );
            container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
            time.elapse(const Duration(milliseconds: 1));

            final first = router.decide(own);
            final waited = router.decide(own, waited: true);
            if (mayHold) {
              check(first).isA<TailscaleRefusedRoute>();
              check(waited).isA<TailscaleRefusedRoute>();
            } else {
              check(waited).isA<TailscaleDirectRoute>();
              if (failed) check(first).isA<TailscaleDirectRoute>();
            }
            container.dispose();
            time.elapse(const Duration(minutes: 10));
          });
        }
      });
    }

    test('a list read again waits like one loading, and once its read has '
        'failed holds nothing back, when its marker says no', () {
      _markers(false);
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
            _addressesOfAccounts,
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

  group('a saved-server list unread, by its marker (#1864)', () {
    /// How [list] reads: its value (with an Always server or not), a
    /// failure, or never; the other lists read empty.
    TailscaleRouter boot(
      SavedServerList list,
      String Function() read, {
      Iterable<SavedServerList> others = const [],
      void Function()? onRead,
      void Function(ProviderContainer container)? onContainer,
    }) {
      Future<T> reading<T>(SavedServerList which, T none, T withAlways) {
        if (which != list) return Future.value(none);
        onRead?.call();
        return switch (read()) {
          'holds Always' => Future.value(withAlways),
          'holds none' => Future.value(none),
          'failed' => Future.error(StateError('the store is unreadable')),
          _ => Completer<T>().future,
        };
      }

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
          serverConfigsProvider.overrideWith(
            (ref) =>
                reading(SavedServerList.openWebUi, const <ServerConfig>[], [
                  const ServerConfig(
                    id: 'lab',
                    name: 'Lab',
                    url: 'https://ai.internal.lan',
                    tailscaleRouting: ServerTailscaleRouting.always,
                  ),
                ]),
          ),
          _addressesOfAccounts,
          libreChatRegistryProvider.overrideWith(
            () => _ReadRegistry(
              () => reading(
                SavedServerList.libreChat,
                const LibreChatRegistry(),
                const LibreChatRegistry(
                  accounts: [
                    LibreChatAccount(
                      id: 'reef',
                      userId: 'u1',
                      server: LibreChatServer(
                        baseUrl: 'https://ai.internal.lan',
                        tailscaleRouting: ServerTailscaleRouting.always,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          directConnectionProfilesProvider.overrideWith(
            () => _ReadProfiles(
              () => reading(
                SavedServerList.direct,
                const <DirectConnectionProfile>[],
                [
                  DirectConnectionProfile(
                    id: 'harbor',
                    name: 'Harbor',
                    adapterKey: 'openai-compatible',
                    baseUrl: 'https://ai.internal.lan',
                    tailscaleRouting: ServerTailscaleRouting.always,
                  ),
                ],
              ),
            ),
          ),
          hermesConnectionsProvider.overrideWithValue(const []),
        ],
      );
      addTearDown(container.dispose);
      container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
      onContainer?.call(container);
      return router;
    }

    /// What a request naming no routing to a host no list names gets,
    /// before and after its wait: going, waiting, or refused.
    String unnamed(TailscaleRouter router) {
      String of(TailscaleRouteDecision decision) => switch (decision) {
        TailscaleDirectRoute() => 'goes',
        TailscaleRefusedRoute(pending: true) => 'waits',
        TailscaleRefusedRoute(:final reason, :final always) =>
          'refused ${reason.name}${always ? ' always' : ''}',
        TailscaleProxyRoute() => 'node',
      };
      return '${of(router.decide(elsewhere, waited: false))}, then '
          '${of(router.decide(elsewhere, waited: true))}';
    }

    // (how the list reads, its marker) -> a request naming no routing.
    final rows = <(String, bool?), String>{
      ('holds Always', true): 'goes, then goes',
      ('holds none', true): 'goes, then goes',
      ('holds none', null): 'goes, then goes',
      ('failed', true): 'waits, then refused savedServersUnread',
      ('failed', null): 'waits, then refused savedServersUnread',
      ('failed', false): 'goes, then goes',
      ('loading', true): 'waits, then refused savedServersUnread',
      ('loading', null): 'waits, then refused savedServersUnread',
      ('loading', false): 'waits, then goes',
    };

    for (final list in SavedServerList.values) {
      for (final MapEntry(key: (read, marker), value: expected)
          in rows.entries) {
        test(
          '${list.name} $read, marker ${switch (marker) {
            true => 'yes',
            false => 'no',
            null => 'absent',
          }}: $expected',
          () {
            fakeAsync((time) {
              _markers(true);
              _markers(marker, [list]);
              final router = boot(list, () => read);
              time.elapse(Duration.zero);
              check(unnamed(router)).equals(expected);
              // Its own routing is its own, held back or not.
              check(
                router.decide(
                  elsewhere,
                  explicitOverride: ServerTailscaleRouting.never,
                ),
              ).isA<TailscaleDirectRoute>();
              if (read == 'holds Always') {
                check(router.decide(always, waited: true))
                    .isA<TailscaleRefusedRoute>()
                    .has((it) => it.always, 'always')
                    .isTrue();
              }
            });
          },
        );
      }

      test('${list.name} failed, marker no: another list\'s marker yes, read '
          'whole, holds nothing back', () {
        fakeAsync((time) {
          _markers(true);
          _markers(false, [list]);
          final router = boot(list, () => 'failed');
          time.elapse(Duration.zero);
          check(unnamed(router)).equals('goes, then goes');
        });
      });
    }

    // What an answer waiting for its server says; while a list still
    // loads, it may only be slow.
    test('an Automatic server refused for a list that failed is told so, not '
        'while one loads', () {
      fakeAsync((time) {
        String? told(String read, [ServerTailscaleRouting? routing]) {
          final router = boot(SavedServerList.libreChat, () => read);
          time.elapse(Duration.zero);
          return router.alwaysRefusalFor(elsewhere, routing: routing)?.name;
        }

        check(told('failed')).equals('savedServersUnread');
        check(told('failed', ServerTailscaleRouting.auto))
            .equals('savedServersUnread');
        check(told('failed', ServerTailscaleRouting.never)).isNull();
        check(told('loading')).isNull();
        check(told('holds none')).isNull();
      });
    });

    test('held back, a request the node carries still goes through it', () {
      fakeAsync((time) {
        final router = boot(SavedServerList.direct, () => 'failed');
        time.elapse(Duration.zero);
        router.updateState(
          config: const TailscaleConfig(enabled: true),
          status: const TailscaleStatus(
            state: TailscaleConnectionState.connected,
            backendState: 'Running',
            proxyPort: 50000,
            proxyUsername: 'u',
            proxyTailnetUsername: 'u-tailnet',
            proxyPassword: 'p',
          ),
        );
        check(router.decide(Uri.parse('http://100.64.1.20/'), waited: true))
            .isA<TailscaleProxyRoute>();
        check(unnamed(router)).equals('waits, then refused savedServersUnread');
      });
    });

    test('a hold goes with the container that read the lists: nothing '
        'else would let go of it', () {
      fakeAsync((time) {
        late ProviderContainer container;
        final router = boot(
          SavedServerList.openWebUi,
          () => 'failed',
          onContainer: (it) => container = it,
        );
        time.elapse(Duration.zero);
        check(unnamed(router)).equals('waits, then refused savedServersUnread');
        container.dispose();
        check(unnamed(router)).equals('goes, then goes');
      });
    });

    test('a read under way decides the next retry: one asked for before it '
        'is not made', () {
      fakeAsync((time) {
        var reads = 0;
        late ProviderContainer container;
        boot(
          SavedServerList.direct,
          () => 'failed',
          onRead: () => reads++,
          onContainer: (it) => container = it,
        );
        time.elapse(const Duration(seconds: 2));
        check(reads).equals(1);
        // Another path reads the list again before the retry is due.
        container.invalidate(directConnectionProfilesProvider);
        time.elapse(Duration.zero);
        check(reads).equals(2);
        time.elapse(const Duration(seconds: 4));
        check(because: 'the earlier retry is not made', reads).equals(2);
        time.elapse(const Duration(seconds: 2));
        check(reads).equals(3);
      });
    });

    test('a failed list whose marker drops to no is not read again', () {
      fakeAsync((time) {
        var reads = 0;
        late ProviderContainer container;
        boot(
          SavedServerList.direct,
          () => 'failed',
          onRead: () => reads++,
          onContainer: (it) => container = it,
        );
        time.elapse(const Duration(seconds: 1));
        _markers(false, [SavedServerList.direct]);
        container.invalidate(tailscaleServerOverridesSyncProvider);
        time.elapse(const Duration(minutes: 10));
        check(reads).equals(1);
      });
    });

    // The real store: a document it cannot decode whole is read in part,
    // and its marker comes from the stored document itself.
    final libreChatDocuments = <String, (String, String)>{
      'does not parse': (
        '{"version":1,"accounts":[',
        'waits, then refused savedServersUnread',
      ),
      // What it drops, named set to Always, is refused as such; nothing
      // else is held back.
      'drops an Always account': (
        jsonEncode({
          'version': 1,
          'accounts': [
            {
              'id': 'reef',
              'userId': 'u1',
              'server': {
                'baseUrl': 'https://ai.internal.lan/',
                'tailscaleRouting': 'always',
              },
            },
          ],
        }),
        'goes, then goes; Always refused',
      ),
      'is another version naming an Always server': (
        jsonEncode({
          'version': 2,
          'servers': [
            {'url': 'https://ai.internal.lan', 'tailscale_routing': 'always'},
          ],
        }),
        'goes, then goes; Always refused',
      ),
      'sets Always with no address beside it': (
        jsonEncode({
          'version': 2,
          'routes': [
            {'tailscaleRouting': 'always'},
          ],
        }),
        'waits, then refused savedServersUnread',
      ),
      'names an Always server at an address with no host': (
        jsonEncode({
          'version': 2,
          'servers': [
            {'url': 'https://', 'tailscaleRouting': 'always'},
          ],
        }),
        'waits, then refused savedServersUnread',
      ),
      'drops an Automatic account': (
        jsonEncode({
          'version': 1,
          'accounts': [
            {
              'id': 'reef',
              'userId': 'u1',
              'server': {'baseUrl': 'https://ai.internal.lan/'},
            },
          ],
        }),
        'goes, then goes',
      ),
      'reads whole': (
        jsonEncode({'version': 1, 'accounts': <Object>[]}),
        'goes, then goes',
      ),
    };
    for (final MapEntry(key: name, value: (raw, expected))
        in libreChatDocuments.entries) {
      test('LibreChat\'s stored document $name: $expected', () {
        fakeAsync((time) {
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
              serverConfigsProvider.overrideWith(
                (ref) async => const <ServerConfig>[],
              ),
              _addressesOfAccounts,
              libreChatRegistryStoreProvider.overrideWithValue(
                LibreChatRegistryStore(
                  InMemorySecureKeyValueStore({
                    LibreChatRegistryStore.key: raw,
                  }),
                ),
              ),
              directConnectionProfilesProvider.overrideWith(_Profiles.new),
              hermesConnectionsProvider.overrideWithValue(const []),
            ],
          );
          addTearDown(container.dispose);
          container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
          time.elapse(Duration.zero);
          final alwaysRefused = switch (router.decide(always, waited: true)) {
            TailscaleRefusedRoute(always: true) => '; Always refused',
            _ => '',
          };
          check('${unnamed(router)}$alwaysRefused').equals(expected);
        });
      });
    }

    // The secure store says null for absent and unreadable alike: where the
    // document last stored held an Always server, finding none is unread.
    for (final (marker, gone) in [
      (true, false),
      (true, true),
      (null, false),
      (false, false),
    ]) {
      final name = switch (marker) {
        true => 'yes',
        false => 'no',
        null => 'absent',
      };
      test('LibreChat\'s stored document not found, marker $name'
          '${gone ? ', still gone at the re-read' : ''}', () {
        fakeAsync((time) {
          _markers(marker, [SavedServerList.libreChat]);
          final store = _CountingStore();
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
              serverConfigsProvider.overrideWith(
                (ref) async => const <ServerConfig>[],
              ),
              _addressesOfAccounts,
              libreChatRegistryStoreProvider.overrideWithValue(
                LibreChatRegistryStore(store),
              ),
              directConnectionProfilesProvider.overrideWith(_Profiles.new),
              hermesConnectionsProvider.overrideWithValue(const []),
            ],
          );
          addTearDown(container.dispose);
          container.listen(tailscaleServerOverridesSyncProvider, (_, _) {});
          time.elapse(Duration.zero);
          check(unnamed(router)).equals(
            marker == true
                ? 'waits, then refused savedServersUnread'
                : 'goes, then goes',
          );
          if (marker != true) return;

          // Still gone at every re-read: it stays held (null may be an
          // unreadable store), read again ever less often, never lowered.
          if (gone) {
            for (final (after, expectedReads) in [
              (const Duration(seconds: 5), 2),
              (const Duration(seconds: 10), 3),
              (const Duration(seconds: 20), 4),
              // Then 40 s, 80 s, 160 s, and every 5 minutes after.
              (const Duration(minutes: 30), 12),
            ]) {
              time.elapse(after);
              check(because: 'after $after', store.reads).equals(expectedReads);
              check(unnamed(router))
                  .equals('waits, then refused savedServersUnread');
            }
            check(
              PreferencesStore.getBool(
                SavedServersAlwaysMarker.keyOf(SavedServerList.libreChat),
              ),
            ).equals(true);
            return;
          }

          // Readable again: the list is read again, and holds its server.
          store.write(
            key: LibreChatRegistryStore.key,
            value: jsonEncode({
              'version': 1,
              'accounts': [
                {
                  'id': 'reef',
                  'userId': 'u1',
                  'server': {
                    'baseUrl': 'https://ai.internal.lan',
                    'tailscaleRouting': 'always',
                  },
                },
              ],
            }),
          );
          time.elapse(const Duration(seconds: 5));
          check(unnamed(router)).equals('goes, then goes');
          check(router.decide(always, waited: true))
              .isA<TailscaleRefusedRoute>()
              .has((it) => it.always, 'always')
              .isTrue();
        });
      });
    }

    test('a client naming no routing is refused, dialling nothing, while a '
        'list that may hold an Always server is still loading at the '
        'deadline', () {
      fakeAsync((time) {
        final router = boot(SavedServerList.libreChat, () => 'loading');
        time.elapse(Duration.zero);
        final (:client, :dialed) = clientFor(router);
        Object? failure;
        client
            .getUrl(elsewhere)
            .then<void>((_) {}, onError: (Object e) => failure = e);
        time.elapse(const Duration(seconds: 11));
        check(dialed).isEmpty();
        check(failure).isA<TailscaleRouteRefused>()
          ..has((it) => it.pending, 'pending').isFalse()
          ..has((it) => it.always, 'always').isFalse();
      });
    });

    test('a failed list that may hold an Always server is read again, ever '
        'less often, and lets requests go once it reads', () {
      fakeAsync((time) {
        var reads = 0;
        var state = 'failed';
        final router = boot(
          SavedServerList.openWebUi,
          () => state,
          onRead: () => reads++,
        );
        time.elapse(Duration.zero);
        check(reads).equals(1);
        time.elapse(const Duration(seconds: 4));
        check(reads).equals(1);
        time.elapse(const Duration(seconds: 1));
        check(reads).equals(2);
        time.elapse(const Duration(seconds: 9));
        check(reads).equals(2);
        time.elapse(const Duration(seconds: 1));
        check(reads).equals(3);
        check(unnamed(router)).equals('waits, then refused savedServersUnread');
        state = 'holds none';
        time.elapse(const Duration(seconds: 20));
        check(reads).equals(4);
        check(unnamed(router)).equals('goes, then goes');
        time.elapse(const Duration(minutes: 10));
        check(reads).equals(4);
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

/// A secure store that counts the reads of LibreChat's registry.
final class _CountingStore extends InMemorySecureKeyValueStore {
  int reads = 0;

  @override
  Future<String?> read({required String key}) {
    if (key == LibreChatRegistryStore.key) reads++;
    return super.read(key: key);
  }
}
