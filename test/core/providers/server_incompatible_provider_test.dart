import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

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
  // Resolve the async dependencies so the synchronous gate provider can read
  // their data values.
  await container.read(activeServerProvider.future);
  await container.read(backendConfigProvider.future);
  return container;
}

void main() {
  group('serverIncompatibleProvider', () {
    test('warns when the active server\'s config is unsupported', () async {
      final container = await _container(
        activeServer: _server('A'),
        config: const BackendConfig(version: '0.14.2', serverId: 'A'),
      );
      addTearDown(container.dispose);

      expect(container.read(serverIncompatibleProvider), isTrue);
    });

    test('does not warn when the active server is supported', () async {
      final container = await _container(
        activeServer: _server('A'),
        config: const BackendConfig(version: '0.11.3', serverId: 'A'),
      );
      addTearDown(container.dispose);

      expect(container.read(serverIncompatibleProvider), isFalse);
    });

    test(
      'fails open when the cached config belongs to a different server',
      () async {
        // After switching from unsupported server A to supported server B,
        // the still-cached A config must not warn for B.
        final container = await _container(
          activeServer: _server('B'),
          config: const BackendConfig(version: '0.14.2', serverId: 'A'),
        );
        addTearDown(container.dispose);

        expect(container.read(serverIncompatibleProvider), isFalse);
      },
    );

    test('fails open for an untagged (legacy) cached config', () async {
      // A cache written by a pre-tagging app version has a null serverId and
      // can't be attributed to a server. The warning stays hidden and relies on the
      // immediate refresh to produce a freshly-tagged config, rather than risk
      // warning about a supported server because of a stale cache.
      final container = await _container(
        activeServer: _server('A'),
        config: const BackendConfig(version: '0.14.2'),
      );
      addTearDown(container.dispose);

      expect(container.read(serverIncompatibleProvider), isFalse);
    });

    test('fails open when there is no active server', () async {
      final container = await _container(
        activeServer: null,
        config: const BackendConfig(version: '0.14.2', serverId: 'A'),
      );
      addTearDown(container.dispose);

      expect(container.read(serverIncompatibleProvider), isFalse);
    });

    test('fails open when the backend config is unknown', () async {
      final container = await _container(activeServer: _server('A'));
      addTearDown(container.dispose);

      expect(container.read(serverIncompatibleProvider), isFalse);
    });
  });

  group('chatMarkUnreadSupportedProvider', () {
    test('hides mark-unread on a server older than 0.11.0', () async {
      final container = await _container(
        activeServer: _server('A'),
        config: const BackendConfig(version: '0.10.2', serverId: 'A'),
      );
      addTearDown(container.dispose);

      expect(container.read(chatMarkUnreadSupportedProvider), isFalse);
    });

    test('offers mark-unread from 0.11.0', () async {
      final container = await _container(
        activeServer: _server('A'),
        config: const BackendConfig(version: '0.11.0', serverId: 'A'),
      );
      addTearDown(container.dispose);

      expect(container.read(chatMarkUnreadSupportedProvider), isTrue);
    });

    test('fails open on another server\'s config or no version', () async {
      final stale = await _container(
        activeServer: _server('B'),
        config: const BackendConfig(version: '0.10.2', serverId: 'A'),
      );
      addTearDown(stale.dispose);
      final unknown = await _container(
        activeServer: _server('A'),
        config: const BackendConfig(serverId: 'A'),
      );
      addTearDown(unknown.dispose);

      expect(stale.read(chatMarkUnreadSupportedProvider), isTrue);
      expect(unknown.read(chatMarkUnreadSupportedProvider), isTrue);
    });
  });

  group('temporaryChatNeedsSocketProvider', () {
    test('is on for the active server from 0.13.0', () async {
      final container = await _container(
        activeServer: _server('A'),
        config: const BackendConfig(version: '0.13.0', serverId: 'A'),
      );
      addTearDown(container.dispose);

      expect(container.read(temporaryChatNeedsSocketProvider), isTrue);
    });

    test('is off before 0.13.0, and while the version is unknown', () async {
      for (final config in const [
        BackendConfig(version: '0.12.5', serverId: 'A'),
        BackendConfig(version: 'main', serverId: 'A'),
        BackendConfig(serverId: 'A'),
        // Another server's config says nothing about this one.
        BackendConfig(version: '0.13.0', serverId: 'B'),
      ]) {
        final container = await _container(
          activeServer: _server('A'),
          config: config,
        );
        addTearDown(container.dispose);

        expect(
          container.read(temporaryChatNeedsSocketProvider),
          isFalse,
          reason: '${config.version} from ${config.serverId}',
        );
      }
    });
  });

  group('systemTerminalLiveFeaturesProvider', () {
    test('is on for the active server from 0.13.0', () async {
      final container = await _container(
        activeServer: _server('A'),
        config: const BackendConfig(version: '0.13.0', serverId: 'A'),
      );
      addTearDown(container.dispose);

      expect(container.read(systemTerminalLiveFeaturesProvider), isTrue);
    });

    test('is off before 0.13.0, and while the version is unknown', () async {
      for (final config in const [
        BackendConfig(version: '0.12.5', serverId: 'A'),
        BackendConfig(version: 'main', serverId: 'A'),
        BackendConfig(serverId: 'A'),
        // Another server's config says nothing about this one.
        BackendConfig(version: '0.13.0', serverId: 'B'),
      ]) {
        final container = await _container(
          activeServer: _server('A'),
          config: config,
        );
        addTearDown(container.dispose);

        expect(
          container.read(systemTerminalLiveFeaturesProvider),
          isFalse,
          reason: '${config.version} from ${config.serverId}',
        );
      }
    });
  });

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
}
