import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Pins [backendConfigProvider] to a fixed config for the test.
class _FixedBackendConfigNotifier extends BackendConfigNotifier {
  _FixedBackendConfigNotifier(this._config);

  final BackendConfig? _config;

  @override
  Future<BackendConfig?> build() async => _config;
}

ServerConfig _server(String id) =>
    ServerConfig(id: id, name: id, url: 'https://$id.example');

Future<ProviderContainer> _container({
  ServerConfig? activeServer,
  BackendConfig? config,
}) async {
  final container = ProviderContainer(
    overrides: [
      activeServerProvider.overrideWith((ref) async => activeServer),
      backendConfigProvider.overrideWith(
        () => _FixedBackendConfigNotifier(config),
      ),
    ],
  );
  await container.read(activeServerProvider.future);
  await container.read(backendConfigProvider.future);
  return container;
}

void main() {
  group('systemTerminalBrowserFramesProvider', () {
    test('is on for the active server from 0.13.0 until 0.14.1', () async {
      for (final version in const ['0.13.0', '0.14.0']) {
        final container = await _container(
          activeServer: _server('A'),
          config: BackendConfig(version: version, serverId: 'A'),
        );
        addTearDown(container.dispose);

        expect(
          container.read(systemTerminalBrowserFramesProvider),
          isTrue,
          reason: version,
        );
      }
    });

    test('is off before 0.13.0, from 0.14.1, and while the version is '
        'unknown', () async {
      for (final config in const [
        BackendConfig(version: '0.12.5', serverId: 'A'),
        BackendConfig(version: '0.14.1', serverId: 'A'),
        BackendConfig(version: '0.15.0', serverId: 'A'),
        BackendConfig(version: 'main', serverId: 'A'),
        BackendConfig(serverId: 'A'),
        BackendConfig(version: '0.14.0', serverId: 'B'),
      ]) {
        final container = await _container(
          activeServer: _server('A'),
          config: config,
        );
        addTearDown(container.dispose);

        expect(
          container.read(systemTerminalBrowserFramesProvider),
          isFalse,
          reason: '${config.version} from ${config.serverId}',
        );
      }
    });
  });

  group('systemTerminalPortProxyProvider', () {
    test('is on until the active server says 0.14.2, and while the version '
        'is unknown', () async {
      for (final (config, available) in const [
        (BackendConfig(version: '0.13.0', serverId: 'A'), true),
        (BackendConfig(version: '0.14.1', serverId: 'A'), true),
        (BackendConfig(version: '0.14.2', serverId: 'A'), false),
        (BackendConfig(version: '0.15.0', serverId: 'A'), false),
        (BackendConfig(version: 'main', serverId: 'A'), true),
        (BackendConfig(serverId: 'A'), true),
        (BackendConfig(version: '0.14.2', serverId: 'B'), true),
      ]) {
        final container = await _container(
          activeServer: _server('A'),
          config: config,
        );
        addTearDown(container.dispose);

        expect(
          container.read(systemTerminalPortProxyProvider),
          available,
          reason: '${config.version} from ${config.serverId}',
        );
      }
    });
  });
}
