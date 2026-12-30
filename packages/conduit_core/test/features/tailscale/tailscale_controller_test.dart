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
  Future<TailscaleRouteAnswer> routeTo(String host, int port) async =>
      TailscaleRouteAnswer.tailnet;

  @override
  void setTailnetOnlyHosts(Map<String, bool>? hosts) {}

  @override
  void rebind() {}

  @override
  Future<void> logout() async {
    logoutCalls++;
    running = false;
    _events.add(const TailscaleStateClearEvent());
  }

  /// Runs as each stop begins.
  void Function()? onStop;

  @override
  Future<void> stop() async {
    onStop?.call();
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

  /// Completes once a node-state write waits on the gate.
  final writing = Completer<void>();

  void release() => _gate.complete();

  @override
  Future<void> write({required String key, required String? value}) async {
    if (key == 'tailscale_tsnet_state_v1') {
      if (!writing.isCompleted) writing.complete();
      await _gate.future;
    }
    await super.write(key: key, value: value);
  }
}

/// Secure storage whose next node-state write fails, as a busy keychain can.
final class _FlakyNodeStateWrites extends InMemorySecureKeyValueStore {
  bool failNext = false;

  @override
  Future<void> write({required String key, required String? value}) async {
    if (key == 'tailscale_tsnet_state_v1' && failNext) {
      failNext = false;
      throw StateError('Keychain is busy');
    }
    await super.write(key: key, value: value);
  }
}

/// Preferences that refuse to save whether Tailscale is on.
final class _RefusesEnabledWrites extends InMemoryKeyValueStore {
  @override
  Future<bool> setBool(String key, bool value) async =>
      key == 'tailscale_enabled_v1' ? false : super.setBool(key, value);
}

/// Preferences that refuse to save Tailscale's control server.
final class _RefusesControlUrlWrites extends InMemoryKeyValueStore {
  @override
  Future<bool> setString(String key, String value) async =>
      key == 'tailscale_control_url_v1' ? false : super.setString(key, value);
}

/// Preferences whose text writes wait on [gate] while it is set.
final class _HeldTextWrites extends InMemoryKeyValueStore {
  Completer<void>? gate;

  @override
  Future<bool> setString(String key, String value) async {
    await gate?.future;
    return super.setString(key, value);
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

/// Secure storage that cannot read [key] while [locked], as with a locked
/// keychain.
final class _LockedKey extends InMemorySecureKeyValueStore {
  _LockedKey(this.key, String saved) : super({key: saved});

  _LockedKey.nodeState()
    : this('tailscale_tsnet_state_v1', '{"profile":"YWJj"}');

  final String key;
  bool locked = true;

  @override
  Future<String?> read({required String key}) async {
    if (locked && key == this.key) throw StateError('Keychain is locked');
    return super.read(key: key);
  }

  Future<String?> saved() => super.read(key: key);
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
          proxyTailnetUsername: 'u1-tailnet',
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

    // In secure storage itself, not only the storage's cache.
    check(
      await secureStore.read(key: 'tailscale_tsnet_state_v1'),
    ).isNotNull().contains('"profile":"YWJj"');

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

  test('a node signed in through the browser can still be reset while off', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    runtime.emit(
      const TailscaleStateWriteEvent(key: 'profile', valueBase64: 'YWJj'),
    );
    await Future<void>.delayed(Duration.zero);
    await controller.disconnect();

    final off = container.read(tailscaleControllerProvider).config;
    check(off.enabled).isFalse();
    check(off.hasAuthKey).isFalse();
    check(off.hasSavedNode).isTrue();

    // Read back the same way after a restart.
    final restarted = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(secureStore),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
      ],
    );
    addTearDown(restarted.dispose);
    await restarted.read(tailscaleControllerProvider.notifier).bootstrap();
    check(
      restarted.read(tailscaleControllerProvider).config.hasSavedNode,
    ).isTrue();

    await controller.logout();
    check(
      container.read(tailscaleControllerProvider).config.hasSavedNode,
    ).isFalse();
  });

  test('a node key the store refused once is kept and saved again', () async {
    final flaky = _FlakyNodeStateWrites();
    final node = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(flaky),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(node.dispose);
    final controller = node.read(tailscaleControllerProvider.notifier);
    await controller.connect();

    flaky.failNext = true;
    runtime.emit(
      const TailscaleStateWriteEvent(key: 'profile', valueBase64: 'YWJj'),
    );
    await Future<void>.delayed(Duration.zero);
    runtime.emit(
      const TailscaleStateWriteEvent(key: 'prefs', valueBase64: 'eHl6'),
    );
    await Future<void>.delayed(Duration.zero);
    await controller.updateConfig(hostname: 'renamed');

    check(runtime.starts.last.initialState['profile']).equals('YWJj');
    check(
      await flaky.read(key: 'tailscale_tsnet_state_v1'),
    ).isNotNull().contains('"profile":"YWJj"');
  });

  test('a start that cannot get ready says so, can be tried again, and is not '
      'said while Tailscale is turned off', () async {
    await prefsStore.setBool('tailscale_enabled_v1', true);
    var cacheDirFails = true;
    final flakyDir = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(secureStore),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
        tailscaleCacheDirProvider.overrideWithValue(() async {
          if (cacheDirFails) throw StateError('No cache folder yet');
          return '';
        }),
      ],
    );
    addTearDown(flakyDir.dispose);
    final controller = flakyDir.read(tailscaleControllerProvider.notifier);

    await controller.bootstrap();
    check(
      flakyDir.read(tailscaleControllerProvider).status.state,
    ).equals(TailscaleConnectionState.error);

    cacheDirFails = false;
    await controller.refreshStatus();
    check(runtime.starts.length).equals(1);

    cacheDirFails = true;
    await controller.updateConfig(hostname: 'east-pier');
    final said = <(bool, String?)>[];
    flakyDir.listen(tailscaleControllerProvider, (_, now) {
      said.add((now.config.enabled, now.status.errorMessage));
    }, fireImmediately: true);
    check(said.single.$2).isNotNull();
    await controller.disconnect();
    check(said.skip(1)).isNotEmpty();
    check(said.skip(1).toSet()).deepEquals({(false, null)});

    // Off is saved, and the rest is refused.
    await controller.connect();
    check(said.last.$2).isNotNull();
    said.clear();
    PreferencesStore.debugOverride(_RefusesControlUrlWrites());
    await check(controller.disconnect()).throws<StateError>();
    check(said).isNotEmpty();
    check(said.toSet()).deepEquals({(false, null)});
  });

  for (final (what, prefs) in <(String, InMemoryKeyValueStore Function())>[
    ('whether it is on', _RefusesEnabledWrites.new),
    ('its control server', _RefusesControlUrlWrites.new),
  ]) {
    test('turning on when $what cannot be saved leaves Tailscale off', () async {
      final store = prefs();
      PreferencesStore.debugOverride(store);
      final controller = container.read(tailscaleControllerProvider.notifier);
      await controller.bootstrap();

      await check(
        controller.updateConfig(enabled: true, authKey: 'tskey-auth-sample'),
      ).throws<StateError>();
      final config = container.read(tailscaleControllerProvider).config;
      check(config.enabled).isFalse();
      check(runtime.starts).isEmpty();
      // Nor does the next launch connect on the settings that did land.
      check(store.getBool('tailscale_enabled_v1') ?? false).isFalse();
      // The key was stored before the refusal.
      check(config.hasAuthKey).isTrue();
    });
  }

  test('node keys saved while settings are saved still count', () async {
    final prefs = _HeldTextWrites();
    PreferencesStore.debugOverride(prefs);
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    check(container.read(tailscaleControllerProvider).config.hasSavedNode).isFalse();

    final gate = prefs.gate = Completer<void>();
    final renaming = controller.updateConfig(hostname: 'renamed');
    await pumpEventQueue();
    runtime.emit(
      const TailscaleStateWriteEvent(key: 'profile', valueBase64: 'YWJj'),
    );
    await pumpEventQueue();
    gate.complete();
    await renaming;

    check(container.read(tailscaleControllerProvider).config.hasSavedNode).isTrue();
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
        proxyTailnetUsername: 'u1-tailnet',
        proxyPassword: 'p1',
      ),
    );
    await refreshing;

    final status = container.read(tailscaleControllerProvider).status;
    check(status.state).equals(TailscaleConnectionState.disabled);
    check(status.proxyPort).equals(0);
  });

  test('a refresh does not undo a status the node reported meanwhile', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    final reply = runtime.refreshReply = Completer<TailscaleStatus?>();

    final refreshing = controller.refreshStatus();
    runtime.emit(
      const TailscaleStatusRuntimeEvent(
        TailscaleStatus(state: TailscaleConnectionState.needsLogin),
      ),
    );
    await pumpEventQueue();
    reply.complete(
      const TailscaleStatus(
        state: TailscaleConnectionState.connected,
        proxyPort: 41234,
        proxyUsername: 'u1',
        proxyTailnetUsername: 'u1-tailnet',
        proxyPassword: 'p1',
      ),
    );
    await refreshing;

    check(
      container.read(tailscaleControllerProvider).status.state,
    ).equals(TailscaleConnectionState.needsLogin);
  });

  test('a restart withdraws the old proxy before the old node stops', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    runtime.emit(
      const TailscaleStatusRuntimeEvent(
        TailscaleStatus(
          state: TailscaleConnectionState.connected,
          proxyPort: 41234,
          proxyUsername: 'u1',
          proxyTailnetUsername: 'u1-tailnet',
          proxyPassword: 'p1',
        ),
      ),
    );
    await pumpEventQueue();
    final tailnet = Uri.parse('https://homelab.tail1234.ts.net/');
    check(router.decide(tailnet)).isA<TailscaleProxyRoute>();
    TailscaleRouteDecision? atStop;
    runtime.onStop = () => atStop = router.decide(tailnet);

    await controller.updateConfig(hostname: 'renamed');

    // Neither the old node nor the ordinary network: it waits for the new one.
    check(atStop)
        .isA<TailscaleRefusedRoute>()
        .has((it) => it.pending, 'pending')
        .isTrue();
  });

  test('turning off stops the node once Off is saved, though the rest '
      'was refused', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    check(runtime.running).isTrue();
    PreferencesStore.debugOverride(_RefusesControlUrlWrites());

    await check(controller.disconnect()).throws<StateError>();

    check(runtime.running).isFalse();
    check(container.read(tailscaleControllerProvider).config.enabled).isFalse();
  });

  test('a sign-out that cannot save Off leaves the node as it was', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    runtime.emit(
      const TailscaleStateWriteEvent(key: 'profile', valueBase64: 'YWJj'),
    );
    await pumpEventQueue();
    PreferencesStore.debugOverride(_RefusesEnabledWrites());

    await check(controller.logout()).throws<StateError>();

    check(runtime.logoutCalls).equals(0);
    check(
      await secureStore.read(key: 'tailscale_tsnet_state_v1'),
    ).isNotNull().contains('"profile":"YWJj"');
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

  test('clearing all app data stops the node and leaves no keys behind', () async {
    final slow = _SlowNodeStateWrites();
    final wipe = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(slow),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(wipe.dispose);
    final controller = wipe.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    runtime.emit(
      const TailscaleStateWriteEvent(key: 'profile', valueBase64: 'YWJj'),
    );
    await Future<void>.delayed(Duration.zero);

    await slow.writing.future;
    var stopped = false;
    final stopping = controller.stopForWipe().then((_) => stopped = true);
    await pumpEventQueue();
    check(runtime.running).isFalse();
    check(because: 'the held write has not landed', stopped).isFalse();
    slow.release();
    await stopping;

    // The app's wipe empties secure storage and preferences.
    await slow.deleteAll();
    await prefsStore.clear();
    controller.resetAfterWipe();

    final after = wipe.read(tailscaleControllerProvider);
    check(after.config.enabled).isFalse();
    check(
      await wipe.read(tailscaleStorageProvider).readStateStore(),
    ).isEmpty();
  });

  test('nothing starts the node between the stop for a wipe and its end', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    runtime.emit(
      const TailscaleStatusRuntimeEvent(
        TailscaleStatus(
          state: TailscaleConnectionState.error,
          errorMessage: 'Lost the control server',
        ),
      ),
    );
    await pumpEventQueue();

    await controller.stopForWipe();
    await controller.refreshStatus();
    check(because: 'Retry started it', runtime.starts.length).equals(1);
    check(runtime.running).isFalse();
    // Nor is a key saved into the storage the wipe is emptying.
    await check(
      controller.updateConfig(authKey: 'tskey-auth-example'),
    ).throws<StateError>();
    check(await secureStore.read(key: 'tailscale_auth_key_v1')).isNull();

    await controller.resumeAfterSkippedWipe();
    check(runtime.starts.length).equals(2);
  });

  test('a sign-out that cannot remove the node keys says so and can be '
      'tried again', () async {
    final keeps = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(_KeepsNodeStateStore()),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(keeps.dispose);
    final controller = keeps.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    runtime.emit(
      const TailscaleStateWriteEvent(key: 'profile', valueBase64: 'YWJj'),
    );
    await pumpEventQueue();

    await controller.logout();

    final after = keeps.read(tailscaleControllerProvider);
    check(after.status.state).equals(TailscaleConnectionState.error);
    check(
      because: 'Sign out stays for another try',
      after.config.hasSavedNode,
    ).isTrue();
    // Off was saved before the node went, so Retry leaves it stopped.
    check(after.config.enabled).isFalse();
    await controller.refreshStatus();
    check(runtime.starts.length).equals(1);
  });

  test('a sign-out does not depend on saving settings it left as they '
      'were', () async {
    final controller = container.read(tailscaleControllerProvider.notifier);
    await controller.connect();
    PreferencesStore.debugOverride(_RefusesControlUrlWrites());

    await controller.logout();

    final after = container.read(tailscaleControllerProvider);
    check(after.config.enabled).isFalse();
    check(after.status.state).equals(TailscaleConnectionState.disabled);
  });

  test('a node never starts without an auth key it could not read', () async {
    final store = _LockedKey('tailscale_auth_key_v1', 'tskey-auth-sample');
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

    check(runtime.starts).isEmpty();
    check(
      locked.read(tailscaleControllerProvider).status.state,
    ).equals(TailscaleConnectionState.error);
    store.locked = false;
    await controller.refreshStatus();
    check(runtime.starts.single.authKey).equals('tskey-auth-sample');
  });

  test('signing out without reading the node keys warns the tailnet may still list it', () async {
    final locked = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(_LockedKey.nodeState()),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(router),
      ],
    );
    addTearDown(locked.dispose);
    final controller = locked.read(tailscaleControllerProvider.notifier);
    await controller.bootstrap();

    await controller.logout();

    final after = locked.read(tailscaleControllerProvider);
    check(after.config.hasSavedNode).isFalse();
    check(after.status.errorMessage).isNotNull();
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
    final store = _LockedKey.nodeState();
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
    check(await store.saved()).equals('{"profile":"YWJj"}');

    // Retry, once the keychain opens, starts the node on the saved keys.
    store.locked = false;
    await controller.refreshStatus();
    check(runtime.starts.length).equals(1);
    check(runtime.starts.single.initialState['profile']).equals('YWJj');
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
