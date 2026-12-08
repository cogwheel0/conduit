import 'dart:async';

import 'package:checks/checks.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';

final class _FakeTailscaleRuntime implements TailscaleRuntimePort {
  final StreamController<TailscaleRuntimeEvent> _events =
      StreamController<TailscaleRuntimeEvent>.broadcast();
  final List<TailscaleStartParams> starts = <TailscaleStartParams>[];
  int stopCalls = 0;
  int logoutCalls = 0;
  bool running = false;

  @override
  bool isAvailable = true;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  void emit(TailscaleRuntimeEvent event) => _events.add(event);

  @override
  Future<void> start(TailscaleStartParams params) async {
    starts.add(params);
    running = true;
  }

  /// When set, a refresh waits for this reply.
  Completer<TailscaleStatus?>? refreshReply;

  @override
  Future<TailscaleStatus?> refreshStatus() async => refreshReply?.future;

  @override
  Future<void> logout() async {
    logoutCalls++;
    running = false;
    _events.add(const TailscaleStateClearEvent());
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    running = false;
  }

  @override
  void dispose() {
    unawaited(_events.close());
  }
}

/// Secure storage whose node-state writes wait until [release]d.
final class _SlowNodeStateWrites extends InMemorySecureKeyValueStore {
  final _gate = Completer<void>();

  void release() => _gate.complete();

  @override
  Future<void> write({required String key, required String? value}) async {
    if (key == 'tailscale_tsnet_state_v1') await _gate.future;
    await super.write(key: key, value: value);
  }
}

/// Secure storage that will not remove the saved node state.
final class _KeepsNodeStateStore extends InMemorySecureKeyValueStore {
  @override
  Future<void> delete({required String key}) async {
    if (key == 'tailscale_tsnet_state_v1') {
      throw StateError('Keychain refused the delete');
    }
    await super.delete(key: key);
  }
}

/// Secure storage that cannot read the saved node state, as with a locked
/// keychain.
final class _CannotReadNodeStateStore extends InMemorySecureKeyValueStore {
  _CannotReadNodeStateStore() : super({'tailscale_tsnet_state_v1': '{"profile":"YWJj"}'});

  @override
  Future<String?> read({required String key}) async {
    if (key == 'tailscale_tsnet_state_v1') {
      throw StateError('Keychain is locked');
    }
    return super.read(key: key);
  }

  Future<String?> savedNodeState() =>
      super.read(key: 'tailscale_tsnet_state_v1');
}

void main() {
  late InMemoryKeyValueStore prefsStore;
  late InMemorySecureKeyValueStore secureStore;
  late _FakeTailscaleRuntime runtime;
  late TailscaleRouter router;
  late ProviderContainer container;

  setUp(() {
    prefsStore = InMemoryKeyValueStore();
    PreferencesStore.debugOverride(prefsStore);
    secureStore = InMemorySecureKeyValueStore();
    runtime = _FakeTailscaleRuntime();
    router = TailscaleRouter();

    container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(secureStore),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
  });

  tearDown(() {
    container.dispose();
    runtime.dispose();
    router.reset();
    PreferencesStore.debugReset();
  });

  test('turning off while a start is still reading leaves no node running', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.bootstrap();

    await Future.wait([controller.connect(), controller.disconnect()]);

    check(runtime.running).isFalse();
    check(container.read(tailscaleControllerProvider).config.enabled).isFalse();
  });

  test('connects, persists tsnet state writes securely, updates router, and logs out cleanly', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.bootstrap();

    check(container.read(tailscaleControllerProvider).initialized).isTrue();
    check(runtime.starts).isEmpty();

    await controller.updateConfig(
      enabled: true,
      controlUrl: 'https://hs.example.com',
      hostname: 'my-conduit',
      authKey: 'tskey-auth-secret',
    );

    check(runtime.starts.length).equals(1);
    check(runtime.starts.first.controlUrl).equals('https://hs.example.com');
    check(runtime.starts.first.hostname).equals('my-conduit');
    check(runtime.starts.first.authKey).equals('tskey-auth-secret');
    check(container.read(tailscaleControllerProvider).config.hasAuthKey).isTrue();

    // Runtime writes node state -> persisted in secure storage.
    runtime.emit(
      const TailscaleStateWriteEvent(key: 'profile', valueBase64: 'YWJj'),
    );
    runtime.emit(
      const TailscaleStatusRuntimeEvent(
        TailscaleStatus(
          state: TailscaleConnectionState.connected,
          selfIp: '100.64.0.5',
          tailnetName: 'example.ts.net',
          proxyPort: 41234,
          proxyUsername: 'u1',
          proxyPassword: 'p1',
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    check(
      container.read(tailscaleControllerProvider).status.isConnected,
    ).isTrue();
    check(
      router.decide(Uri.parse('https://server.tail1234.ts.net/')),
    ).isA<TailscaleProxyRoute>();

    final persistedState =
        await container.read(tailscaleStorageProvider).readStateStore();
    check(persistedState['profile']).equals('YWJj');

    // Logout clears state store, auth key, and disables node.
    await controller.logout();
    check(runtime.logoutCalls).equals(1);
    check(container.read(tailscaleControllerProvider).config.enabled).isFalse();
    check(
      container.read(tailscaleControllerProvider).config.hasAuthKey,
    ).isFalse();
    check(
      await container.read(tailscaleStorageProvider).readStateStore(),
    ).isEmpty();
  });

  test('a refresh that answers after the node stopped changes nothing', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    final reply = runtime.refreshReply = Completer<TailscaleStatus?>();

    final refreshing = controller.refreshStatus();
    await controller.disconnect();
    reply.complete(
      const TailscaleStatus(
        state: TailscaleConnectionState.connected,
        proxyPort: 41234,
        proxyUsername: 'u1',
        proxyPassword: 'p1',
      ),
    );
    await refreshing;

    final status = container.read(tailscaleControllerProvider).status;
    check(status.state).equals(TailscaleConnectionState.disabled);
    check(status.proxyPort).equals(0);
  });

  test('a restart starts from node state that was still being saved', () async {
    final slow = _SlowNodeStateWrites();
    final restart = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(slow),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(restart.dispose);
    final controller = restart.read(tailscaleControllerProvider.notifier);
    await controller.connect();

    runtime.emit(
      const TailscaleStateWriteEvent(key: 'profile', valueBase64: 'YWJj'),
    );
    await Future<void>.delayed(Duration.zero);
    final restarting = controller.updateConfig(hostname: 'renamed');
    await Future<void>.delayed(Duration.zero);
    slow.release();
    await restarting;

    check(runtime.starts.length).equals(2);
    check(runtime.starts.last.initialState['profile']).equals('YWJj');
  });

  test('a sign-out that cannot remove the node keys says so', () async {
    final keeps = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(_KeepsNodeStateStore()),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(keeps.dispose);
    final controller = keeps.read(tailscaleControllerProvider.notifier);
    await controller.updateConfig(enabled: true, authKey: 'tskey-auth-sample');

    await controller.logout();

    final after = keeps.read(tailscaleControllerProvider);
    check(after.status.state).equals(TailscaleConnectionState.error);
    check(after.config.enabled).isTrue();
  });

  test('signing out with Tailscale off still tells the tailnet', () async {
    final saved = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(
          InMemorySecureKeyValueStore({
            'tailscale_tsnet_state_v1': '{"profile":"YWJj"}',
          }),
        ),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(saved.dispose);
    final controller = saved.read(tailscaleControllerProvider.notifier);
    await controller.bootstrap();
    check(runtime.starts).isEmpty();

    await controller.logout();

    check(runtime.starts.length).equals(1);
    check(runtime.starts.single.initialState['profile']).equals('YWJj');
    check(runtime.logoutCalls).equals(1);
    check(runtime.running).isFalse();
  });

  test('a node never starts over node keys it could not read', () async {
    final store = _CannotReadNodeStateStore();
    final locked = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(store),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(locked.dispose);
    final controller = locked.read(tailscaleControllerProvider.notifier);

    await controller.connect();
    runtime.emit(
      const TailscaleStateWriteEvent(key: 'profile', valueBase64: 'eHl6'),
    );
    await Future<void>.delayed(Duration.zero);

    check(runtime.starts).isEmpty();
    check(
      locked.read(tailscaleControllerProvider).status.state,
    ).equals(TailscaleConnectionState.error);
    check(await store.savedNodeState()).equals('{"profile":"YWJj"}');
  });

  test('degrades cleanly when native runtime is unavailable', () async {
    final unavailableContainer = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(secureStore),
        tailscaleRuntimePortProvider.overrideWithValue(
          const UnavailableTailscaleRuntime(),
        ),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(unavailableContainer.dispose);

    final controller = unavailableContainer.read(
      tailscaleControllerProvider.notifier,
    );
    await controller.bootstrap();
    final snap = unavailableContainer.read(tailscaleControllerProvider);
    check(snap.status.nativeAvailable).isFalse();
    check(snap.status.state).equals(TailscaleConnectionState.unavailable);
  });
}
