import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  const rule = "default-src 'none'";

  Future<(ProviderContainer, _Config)> start(
    BackendConfig? config, {
    bool account = true,
    PrimaryAccountKind inCharge = PrimaryAccountKind.openWebUi,
  }) async {
    final notifier = _Config(config);
    final container = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith(
          (ref) async => account
              ? const ServerConfig(
                  id: 'harbour',
                  name: 'Harbour',
                  url: 'https://chat.example.test',
                )
              : null,
        ),
        primaryAccountKindProvider.overrideWithValue(inCharge),
        backendConfigProvider.overrideWith(() => notifier),
        isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(webEmbedServerRuleProvider, (_, _) {});
    await container.read(activeServerProvider.future);
    await container.read(backendConfigProvider.future);
    await pumpEventQueue();
    return (container, notifier);
  }

  test("is the active server's, and not known where it said none or is "
      'another', () async {
    for (final (config, known) in [
      (null, null),
      (const BackendConfig(serverId: 'harbour'), null),
      (const BackendConfig(serverId: 'harbour', embedRule: ''), ''),
      (const BackendConfig(serverId: 'harbour', embedRule: rule), rule),
      (const BackendConfig(serverId: 'quay', embedRule: ''), null),
      (const BackendConfig(embedRule: ''), null),
    ]) {
      final (container, _) = await start(config);
      check(container.read(webEmbedServerRuleProvider)).equals(known);
    }
  });

  test(
    'is none on a server from before the setting, as nobody or signed in',
    () async {
      for (final said in <Map<String, dynamic>>[
        {'version': '0.5.20', 'features': <String, dynamic>{}},
        {'version': '0.6.5', 'permissions': <String, dynamic>{}},
      ]) {
        final (container, _) = await start(
          BackendConfig.fromJson(said).copyWith(serverId: 'harbour'),
        );
        check(container.read(webEmbedServerRuleProvider)).equals('');
      }
    },
  );

  test('is none where no Open WebUI account is in charge', () async {
    final (alone, _) = await start(null, account: false);
    check(alone.read(webEmbedServerRuleProvider)).equals('');
    final (libreChat, _) = await start(
      const BackendConfig(serverId: 'harbour', embedRule: rule),
      inCharge: PrimaryAccountKind.libreChat,
    );
    check(libreChat.read(webEmbedServerRuleProvider)).equals('');
  });

  test('is not known before the account is', () {
    final container = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith(
          (ref) => Completer<ServerConfig?>().future,
        ),
        backendConfigProvider.overrideWith(() => _Config(null)),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        isOnlineProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    check(container.read(webEmbedServerRuleProvider)).isNull();
  });

  test(
    "is not the last account's while another is read, or can't be",
    () async {
      final container = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith((ref) => ref.watch(_reading)),
          backendConfigProvider.overrideWith(
            () => _Config(
              const BackendConfig(serverId: 'harbour', embedRule: ''),
            ),
          ),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          isOnlineProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      container.listen(webEmbedServerRuleProvider, (_, _) {});
      await container.read(activeServerProvider.future);
      await container.read(backendConfigProvider.future);
      check(container.read(webEmbedServerRuleProvider)).equals('');

      final next = Completer<ServerConfig?>();
      container.read(_reading.notifier).set(next.future);
      await pumpEventQueue();
      check(container.read(activeServerProvider).value?.id).equals('harbour');
      check(container.read(webEmbedServerRuleProvider)).isNull();
      next.completeError(StateError('not read'));
      await pumpEventQueue();
      check(container.read(webEmbedServerRuleProvider)).isNull();
    },
  );

  group('while a page waits, the rule', () {
    /// Asks as [body] has it on fake time, and gives the seconds of each try.
    List<int> tries(
      void Function(
        FakeAsync async,
        ProviderContainer container,
        _Config config,
      )
      body, {
      Future<void> Function()? answer,
    }) {
      final at = <int>[];
      fakeAsync((async) {
        late final _Config config;
        config = _Config(null)
          ..onAsked = () {
            at.add(async.elapsed.inSeconds);
            return answer?.call() ?? Future.value();
          };
        final container = ProviderContainer(
          overrides: [
            activeServerProvider.overrideWith(
              (ref) async => ServerConfig(
                id: ref.watch(_server),
                name: 'Harbour',
                url: 'https://chat.example.test',
              ),
            ),
            openWebUiAuthSessionEpochProvider.overrideWith(
              (ref) => ref.watch(_server),
            ),
            primaryAccountKindProvider.overrideWithValue(
              PrimaryAccountKind.openWebUi,
            ),
            backendConfigProvider.overrideWith(() => config),
            isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
          ],
        );
        container
          ..listen(webEmbedServerRuleProvider, (_, _) {})
          ..read(_online.notifier).set(true);
        async.flushMicrotasks();
        body(async, container, config);
        container.dispose();
        async.flushMicrotasks();
        check(async.pendingTimers).isEmpty();
      });
      return at;
    }

    void Function() page(ProviderContainer container) =>
        container.read(webEmbedServerRuleWaitProvider).begin();
    const known = BackendConfig(serverId: 'harbour', embedRule: rule);

    test('is asked for again and again, until it is there', () {
      final at = tries((async, container, config) {
        page(container);
        async.elapse(const Duration(seconds: 85));
        config.said = known;
        async.elapse(const Duration(minutes: 10));
        check(container.read(webEmbedServerRuleProvider)).equals(rule);
      });
      check(at).deepEquals([0, 2, 7, 22, 52, 82, 112]);
    });

    test('is there after one request that got no answer in its 30 seconds', () {
      var first = true;
      final at = tries(
        (async, container, config) {
          page(container);
          async.elapse(const Duration(seconds: 10));
          config.said = known;
          async.elapse(const Duration(seconds: 21));
          check(container.read(webEmbedServerRuleProvider)).isNull();
          async.elapse(const Duration(seconds: 1));
          check(container.read(webEmbedServerRuleProvider)).equals(rule);
        },
        answer: () {
          final timesOut = first;
          first = false;
          return timesOut
              ? Future.delayed(
                  const Duration(seconds: 30),
                  () => throw TimeoutException('no answer'),
                )
              : Future.value();
        },
      );
      check(at).deepEquals([0, 32]);
    });

    test('is there after a server that was gone for two seconds', () {
      final at = tries((async, container, config) {
        page(container);
        async.elapse(const Duration(milliseconds: 1900));
        config.said = known;
        async.elapse(const Duration(milliseconds: 200));
        check(container.read(webEmbedServerRuleProvider)).equals(rule);
      });
      check(at).deepEquals([0, 2]);
    });

    test('counts as unanswered only once a try came to nothing, or without a '
        'connection', () {
      final said = <String>[];
      tries(
        (async, container, config) {
          final wait = container.read(webEmbedServerRuleWaitProvider);
          void now(String when) {
            async.elapse(Duration.zero);
            said.add('$when: ${wait.unanswered}');
          }

          var told = 0;
          final hears = wait.changes.listen((_) => told++);
          final gone = page(container);
          now('asking');
          async.elapse(const Duration(seconds: 5));
          now('no answer');
          async.elapse(const Duration(seconds: 3));
          now('asking again');
          container.read(_server.notifier).set('quay');
          now('another account');
          async.elapse(const Duration(seconds: 5));
          container.read(_online.notifier).set(false);
          now('offline');
          container.read(_online.notifier).set(true);
          now('back');
          async.elapse(const Duration(seconds: 5));
          now('no answer');
          gone();
          page(container);
          now('a page after the last one went');
          final before = told;
          config.said = const BackendConfig(serverId: 'quay', embedRule: rule);
          async.elapse(const Duration(seconds: 5));
          now("known, so a page that still waits is another's");
          check(told).isGreaterThan(before);
          hears.cancel();
        },
        answer: () => Future.delayed(const Duration(seconds: 4)),
      );
      check(said).deepEquals([
        'asking: false',
        'no answer: true',
        'asking again: true',
        'another account: false',
        'offline: true',
        'back: false',
        'no answer: true',
        'a page after the last one went: false',
        "known, so a page that still waits is another's: true",
      ]);
    });

    for (final (how, unread) in [('comes', false), ('cannot be read', true)]) {
      test('is still being asked for until the server in use $how: there is '
          'nobody to ask before', () {
        fakeAsync((async) {
          final server = Completer<ServerConfig?>();
          var asked = 0;
          // As the real one without a client: it ends at once.
          final config = _Config(null)
            ..onAsked = () {
              asked++;
              return Future.value();
            };
          final container = ProviderContainer(
            retry: (_, _) => null,
            overrides: [
              activeServerProvider.overrideWith((ref) => server.future),
              openWebUiAuthSessionEpochProvider.overrideWithValue('harbour'),
              primaryAccountKindProvider.overrideWithValue(
                PrimaryAccountKind.openWebUi,
              ),
              backendConfigProvider.overrideWith(() => config),
              isOnlineProvider.overrideWithValue(true),
            ],
          );
          final wait = container.read(webEmbedServerRuleWaitProvider);
          page(container);
          async.elapse(const Duration(seconds: 1));
          check(asked).equals(1);
          check(wait.unanswered).isFalse();
          // Nor by the tries that follow.
          async.elapse(const Duration(seconds: 2));
          check(asked).equals(2);
          check(wait.unanswered).isFalse();

          unread
              ? server.completeError(StateError('not read'))
              : server.complete(
                  const ServerConfig(
                    id: 'harbour',
                    name: 'Harbour',
                    url: 'https://chat.example.test',
                  ),
                );
          async.elapse(Duration.zero);
          check(asked).equals(3);
          check(wait.unanswered).isTrue();
          container.dispose();
          async.flushMicrotasks();
        });
      });
    }

    test('is asked for by nobody without a page', () {
      final at = tries((async, container, config) {
        async.elapse(const Duration(minutes: 5));
        container.read(webEmbedServerRuleWaitProvider).askNow();
        container.read(_online.notifier)
          ..set(false)
          ..set(true);
        async.elapse(const Duration(minutes: 5));
        final gone = page(container);
        async.elapse(const Duration(seconds: 3));
        gone();
        async.elapse(const Duration(minutes: 5));
      });
      check(at).deepEquals([600, 602]);
    });

    test('is asked for at once for another page, by Sync Now and once the '
        'connection is back, by one for all', () {
      final at = tries((async, container, config) {
        page(container);
        async.elapse(const Duration(seconds: 30));
        page(container);
        async.elapse(const Duration(seconds: 1));
        readOffersAgain(container);
        async.elapse(const Duration(seconds: 1));
        container.read(_online.notifier).set(false);
        async.elapse(const Duration(minutes: 1));
        container.read(_online.notifier).set(true);
        async.elapse(const Duration(seconds: 3));
      });
      check(at).deepEquals([0, 2, 7, 22, 30, 31, 92, 94]);
    });

    test("is another account's own once that is in use, whatever a late answer "
        'says', () {
      final at = tries((async, container, config) {
        page(container);
        async.elapse(const Duration(seconds: 1));
        container.read(_server.notifier).set('quay');
        async.flushMicrotasks();
        config.said = known;
        async.elapse(const Duration(seconds: 2));
        check(container.read(webEmbedServerRuleProvider)).isNull();
        config.said = const BackendConfig(serverId: 'quay', embedRule: '');
        async.elapse(const Duration(seconds: 10));
        check(container.read(webEmbedServerRuleProvider)).equals('');
      });
      check(at.first).equals(0);
      check(at.skip(1)).contains(1);
    });
  });
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

class _Online extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool online) => state = online;
}

final _server = NotifierProvider<_Server, String>(_Server.new);

class _Server extends Notifier<String> {
  @override
  String build() => 'harbour';
  void set(String id) => state = id;
}

final _reading = NotifierProvider<_Reading, Future<ServerConfig?>>(
  _Reading.new,
);

class _Reading extends Notifier<Future<ServerConfig?>> {
  @override
  Future<ServerConfig?> build() async => const ServerConfig(
    id: 'harbour',
    name: 'Harbour',
    url: 'https://chat.example.test',
  );
  void set(Future<ServerConfig?> reading) => state = reading;
}

class _Config extends BackendConfigNotifier {
  _Config(this._first);
  final BackendConfig? _first;
  BackendConfig? said;
  Future<void> Function()? onAsked;

  @override
  Future<BackendConfig?> build() async => _first;

  @override
  Future<void> refresh({bool firstWillDo = false}) async {
    await onAsked?.call();
    if (said case final said?) state = AsyncData(said);
  }
}
