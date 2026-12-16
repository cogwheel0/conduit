import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/openwebui_direct_connection.dart';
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

  group('a Notifications page drawn while things load', () {
    late Completer<LibreChatRegistry> accounts;
    late Completer<OpenWebUiDirectConnectionsSnapshot?> serverSaved;
    late ProviderContainer container;

    setUp(() {
      accounts = Completer<LibreChatRegistry>();
      serverSaved = Completer<OpenWebUiDirectConnectionsSnapshot?>();
      container = ProviderContainer(
        overrides: [
          effectiveDirectConnectionProfilesProvider.overrideWith(
            (ref) => AsyncData(ref.watch(_effective)),
          ),
          deviceDirectConnectionProfilesFutureProvider.overrideWith(
            (ref) async => const [],
          ),
          openWebUiDirectConnectionsAvailableProvider.overrideWithValue(true),
          openWebUiDirectConnectionsProvider.overrideWith(
            () => _ServerSaved(serverSaved),
          ),
          libreChatRegistryProvider.overrideWith(() => _Loading(accounts)),
        ],
      );
      addTearDown(container.dispose);
      serverSaved.complete(null);
    });

    void accountsLoad() => accounts.complete(
      const LibreChatRegistry(
        accounts: [
          LibreChatAccount(
            id: 'lc-1',
            server: LibreChatServer(baseUrl: 'https://chat.example'),
            userId: 'u-1',
          ),
        ],
      ),
    );

    test('is told to draw again once they have', () async {
      check(drawLocalAlerts(container)).isEmpty();
      final loaded = localAlertsLoaded(container);
      accountsLoad();
      check(await loaded).isTrue();
      check(drawLocalAlerts(container))
          .deepEquals([LocalAlertsBackend.libreChat]);

      // Drawn with them already: nothing to draw again.
      check(await localAlertsLoaded(container)).isFalse();
    });

    test('draws again for what loaded before the wait began', () async {
      check(drawLocalAlerts(container)).isEmpty();
      // Loaded while the page was being sent, before the wait.
      accountsLoad();
      await pumpEventQueue();
      check(await localAlertsLoaded(container)).isTrue();
    });
  });

  test('a page drawn before the server-saved Direct connections arrive '
      'waits for them', () async {
    final serverSaved = Completer<OpenWebUiDirectConnectionsSnapshot?>();
    final container = ProviderContainer(
      overrides: [
        effectiveDirectConnectionProfilesProvider.overrideWith(
          (ref) => AsyncData(ref.watch(_effective)),
        ),
        deviceDirectConnectionProfilesFutureProvider.overrideWith(
          (ref) async => const [],
        ),
        openWebUiDirectConnectionsAvailableProvider.overrideWithValue(true),
        openWebUiDirectConnectionsProvider.overrideWith(
          () => _ServerSaved(serverSaved),
        ),
        libreChatRegistryProvider.overrideWith(() => _Registry(const [])),
      ],
    );
    addTearDown(container.dispose);
    check(container.read(localAlertsBackendsProvider)).isEmpty();

    final loaded = localAlertsLoaded(container);
    await pumpEventQueue();
    // The account's server answers with a saved Direct connection.
    container.read(_effective.notifier).show([_ollama()]);
    serverSaved.complete(null);
    check(await loaded).isTrue();
  });
}

/// The effective Direct profiles, which a test fills in.
final _effective = NotifierProvider<_Effective, List<DirectConnectionProfile>>(
  _Effective.new,
);

final class _Effective extends Notifier<List<DirectConnectionProfile>> {
  @override
  List<DirectConnectionProfile> build() => const [];

  void show(List<DirectConnectionProfile> profiles) => state = profiles;
}

final class _ServerSaved extends OpenWebUiDirectConnectionsController {
  _ServerSaved(this.snapshot);

  final Completer<OpenWebUiDirectConnectionsSnapshot?> snapshot;

  @override
  Future<OpenWebUiDirectConnectionsSnapshot?> build() => snapshot.future;
}

final class _Loading extends LibreChatRegistryController {
  _Loading(this.accounts);

  final Completer<LibreChatRegistry> accounts;

  @override
  Future<LibreChatRegistry> build() => accounts.future;
}
