import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  const rule = "default-src 'none'";

  Future<(ProviderContainer, _Config)> start(BackendConfig? config) async {
    final notifier = _Config(config);
    final container = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'harbour',
            name: 'Harbour',
            url: 'https://chat.example.test',
          ),
        ),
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
