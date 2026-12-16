import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

DirectConnectionProfile _ollama({bool enabled = true}) =>
    DirectConnectionProfile(
      id: 'garden-ollama',
      name: 'Garden Ollama',
      adapterKey: kOllamaAdapterKey,
      baseUrl: 'http://ollama.example:11434',
      enabled: enabled,
    );

final class _Registry extends LibreChatRegistryController {
  _Registry(this.accounts);

  final List<LibreChatAccount> accounts;

  @override
  Future<LibreChatRegistry> build() async =>
      LibreChatRegistry(accounts: accounts);
}

void main() {
  Future<List<LocalAlertsBackend>> backends({
    List<DirectConnectionProfile> profiles = const [],
    bool libreChat = false,
  }) async {
    final container = ProviderContainer(
      overrides: [
        effectiveDirectConnectionProfilesProvider.overrideWithValue(
          AsyncData(profiles),
        ),
        libreChatRegistryProvider.overrideWith(
          () => _Registry([
            if (libreChat)
              const LibreChatAccount(
                id: 'lc-1',
                server: LibreChatServer(baseUrl: 'https://chat.example'),
                userId: 'u-1',
              ),
          ]),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(libreChatRegistryProvider.future);
    return container.read(localAlertsBackendsProvider);
  }

  test('nothing saved, nothing to say', () async {
    check(await backends()).isEmpty();
  });

  test("Apple's models are named where they are offered", () async {
    check(
      await backends(
        profiles: [
          DirectConnectionProfile.appleOnDevice(),
          DirectConnectionProfile.applePrivateCloudCompute(),
        ],
      ),
    ).deepEquals([LocalAlertsBackend.apple]);
  });

  test('a Direct connection is named; one turned off is not', () async {
    check(await backends(profiles: [_ollama()]))
        .deepEquals([LocalAlertsBackend.direct]);
    check(await backends(profiles: [_ollama(enabled: false)])).isEmpty();
  });

  test('each kind once, LibreChat first', () async {
    check(
      await backends(
        profiles: [_ollama(), DirectConnectionProfile.appleOnDevice()],
        libreChat: true,
      ),
    ).deepEquals([
      LocalAlertsBackend.libreChat,
      LocalAlertsBackend.direct,
      LocalAlertsBackend.apple,
    ]);
  });
}
