import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/tailscale_settings_pages.dart';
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
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    final previousIosOverride = NativeSheetBridge.instance.debugIsIOSOverride;
    NativeSheetBridge.instance.debugIsIOSOverride = false;
    final runtime = _FakeTailscaleRuntime();
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(_RefusingSecrets()),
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
    await module.hydrate(NativeSheetRoutes.tailscale, l10n);
    NativeSheetItemConfig row(String id) => container
        .read(settingsPagesProvider)[NativeSheetRoutes.tailscale]!
        .sections
        .expand((s) => s.items)
        .firstWhere((i) => i.id == id);
    String? footer() => container
        .read(settingsPagesProvider)[NativeSheetRoutes.tailscale]!
        .sections
        .firstWhere((s) => s.items.any((i) => i.id == tailscaleSaveRowId))
        .footer;

    await module.handleChange(tailscaleAuthKeyRowId, 'tskey-auth-1', l10n);
    await module.handleChange(tailscaleSaveRowId, true, l10n);

    expect(footer(), contains(l10n.errorMessage));
    expect(row(tailscaleAuthKeyRowId).value, 'tskey-auth-1');
    expect(row(tailscaleSaveRowId).pending, isFalse);

    await module.handleChange(tailscaleClearAuthKeyRowId, true, l10n);
    expect(footer(), contains(l10n.errorMessage));

    module.pageLeft(NativeSheetRoutes.tailscale);
  });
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
