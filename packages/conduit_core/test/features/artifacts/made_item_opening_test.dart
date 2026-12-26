import 'package:checks/checks.dart';
import 'package:conduit_core/features/artifacts/made_item.dart';
import 'package:conduit_core/features/artifacts/made_item_opening.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _id = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';

void main() {
  MadeItemOpening opening(
    String? url, {
    ServerTailscaleRouting routing = ServerTailscaleRouting.auto,
    bool notes = true,
  }) {
    final api = url == null
        ? null
        : ApiService(
            serverConfig: ServerConfig(
              id: 'harbour',
              name: 'Harbour',
              url: url,
              tailscaleRouting: routing,
            ),
            workerManager: WorkerManager(),
          );
    if (api != null) addTearDown(api.dispose);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        notesFeatureEnabledProvider.overrideWithBuild((_, _) => notes),
      ],
    );
    addTearDown(container.dispose);
    return container.read(madeItemOpeningProvider);
  }

  test('a canvas opens at its page on the server, with nothing else of the '
      'saved address', () {
    final found = opening('https://ada:tide@chat.example.com:8443/ai/?key=1#x');
    check(found.opens(MadeItemKind.canvas)).isTrue();
    check('${found.canvasAddress(_id)}')
        .equals('https://chat.example.com:8443/ai/canvases/$_id');
    check('${found.canvasAddress('../a b?c')}').not((it) => it.contains('?'));
  });

  test('a canvas is its title alone where no browser reaches the server', () {
    for (final found in [
      opening(null),
      opening(
        'https://chat.example.com',
        routing: ServerTailscaleRouting.always,
      ),
    ]) {
      check(found.opens(MadeItemKind.canvas)).isFalse();
      check(found.canvasAddress(_id)).isNull();
      check(found.opens(MadeItemKind.note)).isTrue();
    }
  });

  test('a note opens only for an account with notes', () {
    final found = opening('https://chat.example.com', notes: false);
    check(found.opens(MadeItemKind.note)).isFalse();
    check(found.opens(MadeItemKind.canvas)).isTrue();
  });
}
