import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/composer/composer_availability.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Hermes extends HermesConfigController {
  _Hermes(this.mode);

  final HermesBackendMode mode;

  @override
  HermesConfig build() => HermesConfig(enabled: true, mode: mode);
}

/// Whether a Hermes chat's files may go to its connection from a host that
/// holds them itself (the desktop): only a Desktop Gateway that stages
/// uploads (`file.attach`, `image.attach_bytes`).
void main() {
  Future<bool> takesFiles(
    HermesBackendMode mode,
    Map<String, dynamic> capabilities,
  ) async {
    final container = ProviderContainer(
      overrides: [
        hermesConfigProvider.overrideWith(() => _Hermes(mode)),
        hermesCapabilitiesProvider.overrideWith(
          (ref) async => HermesCapabilities.fromJson(capabilities),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(hermesCapabilitiesProvider.future);
    return hermesGatewayTakesFiles(container.read);
  }

  test('a Desktop Gateway that stages uploads takes files', () async {
    check(
      await takesFiles(HermesBackendMode.desktopGateway, {
        'desktop_gateway': true,
        'desktop_uploads': true,
      }),
    ).isTrue();
  });

  test('an older Desktop Gateway, without file.attach, takes none', () async {
    check(
      await takesFiles(HermesBackendMode.desktopGateway, {
        'desktop_gateway': true,
        'desktop_uploads': false,
      }),
    ).isFalse();
  });

  test('the API server takes none, even where it reads images', () async {
    check(
      await takesFiles(HermesBackendMode.responsesApi, {
        'responses_api': true,
        'responses_streaming': true,
        'desktop_uploads': true,
      }),
    ).isFalse();
  });

  test('nothing is taken before the gateway has said', () {
    final container = ProviderContainer(
      overrides: [
        hermesConfigProvider.overrideWith(
          () => _Hermes(HermesBackendMode.desktopGateway),
        ),
        hermesCapabilitiesProvider.overrideWith(
          (ref) => Completer<HermesCapabilities>().future,
        ),
      ],
    );
    addTearDown(container.dispose);
    check(hermesGatewayTakesFiles(container.read)).isFalse();
  });

  test('a gateway that said it takes files still does while it is asked '
      'again', () async {
    final again = Completer<HermesCapabilities>();
    final container = ProviderContainer(
      overrides: [
        hermesConfigProvider.overrideWith(
          () => _Hermes(HermesBackendMode.desktopGateway),
        ),
        hermesCapabilitiesProvider.overrideWith(
          (ref) => ref.watch(_contract) == 2
              ? Future.value(
                  HermesCapabilities.fromJson({'desktop_uploads': true}),
                )
              : again.future,
        ),
      ],
    );
    addTearDown(container.dispose);
    final listening = container.listen(hermesCapabilitiesProvider, (_, _) {});
    addTearDown(listening.close);
    await container.read(hermesCapabilitiesProvider.future);
    // A session reports the gateway's contract: the capabilities it watches
    // are asked again.
    container.read(_contract.notifier).report(8);
    check(container.read(hermesCapabilitiesProvider).isLoading).isTrue();
    check(hermesGatewayTakesFiles(container.read)).isTrue();
  });
}

final class _Contract extends Notifier<int> {
  @override
  int build() => 2;

  void report(int contract) => state = contract;
}

final _contract = NotifierProvider<_Contract, int>(_Contract.new);
