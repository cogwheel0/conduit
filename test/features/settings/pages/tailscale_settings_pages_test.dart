import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/tailscale_settings_pages.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeTailscaleRuntime implements TailscaleRuntimePort {
  final _events = StreamController<TailscaleRuntimeEvent>.broadcast();

  @override
  bool get isAvailable => true;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  @override
  Future<void> start(TailscaleStartParams params) async {
    _events.add(
      const TailscaleStatusRuntimeEvent(
        TailscaleStatus(
          state: TailscaleConnectionState.connected,
          backendState: 'Running',
          selfIp: '100.64.0.9',
          tailnetName: 'example.ts.net',
          proxyPort: 51234,
          proxyUsername: 'u',
          proxyPassword: 'p',
          peers: <TailscalePeer>[
            TailscalePeer(
              id: 'p1',
              hostName: 'homelab',
              dnsName: 'homelab.example.ts.net',
              tailscaleIps: <String>['100.64.0.2'],
              os: 'linux',
              online: true,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Future<TailscaleStatus?> refreshStatus() async => null;

  @override
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() => unawaited(_events.close());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('TailscaleSettingsPages hydrates, toggles, and signs out', () async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    final previousIosOverride = NativeSheetBridge.instance.debugIsIOSOverride;
    NativeSheetBridge.instance.debugIsIOSOverride = false;
    final runtime = _FakeTailscaleRuntime();
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
      ],
    );
    addTearDown(() {
      NativeSheetBridge.instance.debugIsIOSOverride = previousIosOverride;
      container.dispose();
      runtime.dispose();
      PreferencesStore.debugReset();
    });

    final l10n = AppLocalizationsEn();
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(
        id: NativeSheetRoutes.tailscale,
        title: l10n.tailscaleTitle,
      ),
    ]);
    final module = container.read(
      Provider((ref) => TailscaleSettingsPages(ref)),
    );
    expect(module.ownsPage(NativeSheetRoutes.tailscale), isTrue);

    await module.hydrate(NativeSheetRoutes.tailscale, l10n);
    var page = container.read(settingsPagesProvider)[NativeSheetRoutes.tailscale]!;
    expect(page.title, l10n.tailscaleTitle);
    expect(
      page.sections.expand((s) => s.items).any((i) => i.id == tailscaleEnabledRowId),
      isTrue,
    );

    // The connected node reaches the page through its listener, after the
    // toggle's own redraw.
    final connected = Completer<void>();
    final pages = container.listen(settingsPagesProvider, (_, next) {
      final items = next[NativeSheetRoutes.tailscale]?.sections
          .expand((s) => s.items)
          .toList();
      if (items != null &&
          items.any(
            (i) => i.id == 'tailscale.info.ip' && i.subtitle == '100.64.0.9',
          ) &&
          items.any((i) => i.id == '${tailscalePeerRowPrefix}p1') &&
          !connected.isCompleted) {
        connected.complete();
      }
    });
    addTearDown(pages.close);
    await module.handleChange(tailscaleEnabledRowId, true, l10n);
    await connected.future;

    await module.handleChange(tailscaleSignOutRowId, true, l10n);
    page = container.read(settingsPagesProvider)[NativeSheetRoutes.tailscale]!;
    final enabledRow = page.sections
        .expand((s) => s.items)
        .firstWhere((i) => i.id == tailscaleEnabledRowId);
    expect(enabledRow.value, isFalse);

    module.pageLeft(NativeSheetRoutes.tailscale);
  });

  test('a change the device cannot store says so and keeps the key', () async {
    final rig = _Rig(secrets: _RefusingSecrets());
    await rig.module.hydrate(NativeSheetRoutes.tailscale, rig.l10n);
    String? footer() => rig.page.sections
        .firstWhere((s) => s.items.any((i) => i.id == tailscaleSaveRowId))
        .footer;

    await rig.change(tailscaleAuthKeyRowId, 'tskey-auth-1');
    await rig.change(tailscaleSaveRowId, true);

    expect(footer(), contains(rig.l10n.errorMessage));
    expect(rig.row(tailscaleAuthKeyRowId).value, 'tskey-auth-1');
    expect(rig.row(tailscaleSaveRowId).pending, isFalse);

    await rig.change(tailscaleClearAuthKeyRowId, true);
    expect(footer(), contains(rig.l10n.errorMessage));

    // Nor does a sign-out that could not remove what was stored.
    await rig.change(tailscaleSignOutRowId, true);
    expect(rig.row(tailscaleAuthKeyRowId).value, 'tskey-auth-1');

    rig.module.pageLeft(NativeSheetRoutes.tailscale);
  });

  test('a page left while Tailscale starts is not drawn', () async {
    final secrets = _HeldSecrets();
    final rig = _Rig(secrets: secrets);

    final opening = rig.module.hydrate(NativeSheetRoutes.tailscale, rig.l10n);
    rig.module.pageLeft(NativeSheetRoutes.tailscale);
    secrets.held.complete();
    await opening;

    expect(rig.page.sections, isEmpty);
  });

  test('a save left while the page redraws saves what was typed', () async {
    final rig = _Rig();
    await rig.module.hydrate(NativeSheetRoutes.tailscale, rig.l10n);
    await rig.change(tailscaleAuthKeyRowId, 'tskey-auth-example');

    final saving = rig.change(tailscaleSaveRowId, true);
    rig.module.pageLeft(NativeSheetRoutes.tailscale);
    await saving;

    expect(
      rig.container.read(tailscaleControllerProvider).config.hasAuthKey,
      isTrue,
    );
  });

  test('a key typed on an earlier visit is not saved on a later one', () async {
    final queue = _Queue();
    final rig = _Rig(controller: queue);
    await rig.module.hydrate(NativeSheetRoutes.tailscale, rig.l10n);
    // A key typed then waits its turn behind a slower change.
    queue.queued = 1;

    // Left, and opened again, before that turn came.
    rig.module.pageLeft(NativeSheetRoutes.tailscale);
    await rig.module.hydrate(NativeSheetRoutes.tailscale, rig.l10n);
    queue.handling = 1;
    await rig.change(tailscaleAuthKeyRowId, 'tskey-abandoned');
    queue.handling = null;
    await rig.change(tailscaleSaveRowId, true);

    expect(
      rig.container.read(tailscaleControllerProvider).config.hasAuthKey,
      isFalse,
    );
    rig.module.pageLeft(NativeSheetRoutes.tailscale);
  });
}

/// The Tailscale page as Flutter Settings drives it, over [secrets].
final class _Rig {
  _Rig({SecureKeyValueStore? secrets, SettingsController? controller}) {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    final previousIosOverride = NativeSheetBridge.instance.debugIsIOSOverride;
    NativeSheetBridge.instance.debugIsIOSOverride = false;
    final runtime = _FakeTailscaleRuntime();
    container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(
          secrets ?? InMemorySecureKeyValueStore(),
        ),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
        if (controller != null)
          settingsControllerProvider.overrideWithValue(controller),
      ],
    );
    addTearDown(() {
      NativeSheetBridge.instance.debugIsIOSOverride = previousIosOverride;
      container.dispose();
      runtime.dispose();
      PreferencesStore.debugReset();
    });
    container.read(settingsPagesProvider.notifier).register([
      NativeSheetDetailConfig(
        id: NativeSheetRoutes.tailscale,
        title: l10n.tailscaleTitle,
      ),
    ]);
    module = container.read(Provider((ref) => TailscaleSettingsPages(ref)));
  }

  late final ProviderContainer container;
  late final TailscaleSettingsPages module;
  final l10n = AppLocalizationsEn();

  NativeSheetDetailConfig get page =>
      container.read(settingsPagesProvider)[NativeSheetRoutes.tailscale]!;

  NativeSheetItemConfig row(String id) =>
      page.sections.expand((s) => s.items).firstWhere((i) => i.id == id);

  Future<void> change(String id, Object? value) =>
      module.handleChange(id, value, l10n);
}

/// The Settings row queue as far as a page reads it: how many changes have
/// joined it, and which one is handled now.
final class _Queue extends SettingsController {
  int queued = 0;
  int? handling;

  @override
  int get controlsQueued => queued;

  @override
  int? get controlHandled => handling;
}

/// Secure storage that refuses every write.
final class _RefusingSecrets extends InMemorySecureKeyValueStore {
  @override
  Future<void> write({required String key, required String? value}) async =>
      throw StateError('secure storage unavailable');

  @override
  Future<void> delete({required String key}) async =>
      throw StateError('secure storage unavailable');
}

/// Secure storage whose reads wait for [held].
final class _HeldSecrets extends InMemorySecureKeyValueStore {
  final held = Completer<void>();

  @override
  Future<String?> read({required String key}) async {
    await held.future;
    return super.read(key: key);
  }
}
