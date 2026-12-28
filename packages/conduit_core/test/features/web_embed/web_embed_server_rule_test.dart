import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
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

  test('not known, it is asked for once the device is online again', () async {
    final (container, config) = await start(null);
    config.said = const BackendConfig(serverId: 'harbour', embedRule: rule);
    check(config.asked).equals(0);
    container.read(_online.notifier).set(true);
    await pumpEventQueue();
    check(config.asked).equals(1);
    check(container.read(webEmbedServerRuleProvider)).equals(rule);
  });
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

class _Online extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool online) => state = online;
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
  int asked = 0;

  @override
  Future<BackendConfig?> build() async => _first;

  @override
  Future<void> refresh({bool firstWillDo = false}) async {
    asked++;
    state = AsyncData(said);
  }
}
