import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/tailscale/views/tailscale_settings_page.dart';
import 'package:conduit/features/tailscale/widgets/tailscale_peer_picker.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:riverpod/misc.dart' show Override;

final class _FakeTailscaleRuntime implements TailscaleRuntimePort {
  final _events = StreamController<TailscaleRuntimeEvent>.broadcast();

  @override
  bool get isAvailable => true;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  void emitStatus(TailscaleStatus status) =>
      _events.add(TailscaleStatusRuntimeEvent(status));

  @override
  Future<void> start(TailscaleStartParams params) async {
    emitStatus(_connected(const [_homelab]));
  }

  /// What a refresh answers with; null keeps the status as it is.
  TailscaleStatus? refreshed;

  @override
  Future<TailscaleStatus?> refreshStatus() async => refreshed;

  @override
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() => unawaited(_events.close());
}

/// Preferences that refuse to save whether Tailscale is on.
final class _RefusesEnabledWrites extends InMemoryKeyValueStore {
  @override
  Future<bool> setBool(String key, bool value) async =>
      key == 'tailscale_enabled_v1' ? false : super.setBool(key, value);
}

/// Secure storage that can hold reads, or hold or refuse writes.
final class _Secrets extends InMemorySecureKeyValueStore {
  Completer<void>? holdReads;
  Completer<void>? holdWrites;
  bool refuseWrites = false;

  @override
  Future<String?> read({required String key}) async {
    await holdReads?.future;
    return super.read(key: key);
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    await holdWrites?.future;
    if (refuseWrites) throw StateError('secure storage unavailable');
    await super.write(key: key, value: value);
  }

  @override
  Future<void> delete({required String key}) async {
    await holdWrites?.future;
    if (refuseWrites) throw StateError('secure storage unavailable');
    await super.delete(key: key);
  }
}

const _homelab = TailscalePeer(
  id: 'peer-1',
  hostName: 'homelab',
  dnsName: 'homelab.demo.ts.net',
  tailscaleIps: <String>['100.64.0.2'],
  os: 'linux',
  online: true,
);

const _nas = TailscalePeer(
  id: 'peer-2',
  hostName: 'nas',
  dnsName: 'nas.demo.ts.net',
  tailscaleIps: <String>['100.64.0.3'],
  os: 'linux',
  online: true,
);

TailscaleStatus _connected(List<TailscalePeer> peers) => TailscaleStatus(
  state: TailscaleConnectionState.connected,
  backendState: 'Running',
  selfIp: '100.64.0.1',
  tailnetName: 'demo.ts.net',
  proxyPort: 54321,
  proxyUsername: 'u',
  proxyPassword: 'p',
  peers: peers,
);

final _authKeyField = find.byWidgetPredicate(
  (widget) => widget is EditableText && widget.obscureText,
);

String _authKeyText(WidgetTester tester) =>
    tester.widget<EditableText>(_authKeyField).controller.text;

/// The Tailscale settings page over [secrets] and the settings stored in
/// [preferences]; with none, Tailscale is off.
Future<void> _pumpPage(
  WidgetTester tester,
  _Secrets secrets, {
  Map<String, Object?> preferences = const {},
  bool settle = true,
}) async {
  PreferencesStore.debugOverride(InMemoryKeyValueStore({...preferences}));
  addTearDown(PreferencesStore.debugReset);
  tester.view.physicalSize = const Size(1200, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final runtime = _FakeTailscaleRuntime();
  addTearDown(runtime.dispose);
  await tester.pumpWidget(
    _wrap(const TailscaleSettingsPage(), [
      secureStorageProvider.overrideWithValue(secrets),
      tailscaleRuntimePortProvider.overrideWithValue(runtime),
      tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
    ]),
  );
  if (settle) await tester.pumpAndSettle();
}

/// A form holding the device picker, while [shown] and taking a pick while
/// [enabled], with a route standing in for the Tailscale settings page.
Future<ProviderContainer> _pumpPicker(
  WidgetTester tester,
  _FakeTailscaleRuntime runtime, {
  _Secrets? secrets,
  ValueNotifier<bool>? shown,
  ValueNotifier<bool>? enabled,
  List<String>? picked,
}) async {
  PreferencesStore.debugOverride(InMemoryKeyValueStore());
  addTearDown(PreferencesStore.debugReset);
  addTearDown(runtime.dispose);
  final visible = shown ?? ValueNotifier<bool>(true);
  final accepting = enabled ?? ValueNotifier<bool>(true);
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => Scaffold(
          body: ListenableBuilder(
            listenable: Listenable.merge([visible, accepting]),
            builder: (_, _) => visible.value
                ? TailscalePeerPickerButton(
                    enabled: accepting.value,
                    onPeerUrlSelected: (url) => picked?.add(url),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ),
      GoRoute(
        path: Routes.tailscale,
        name: RouteNames.tailscale,
        builder: (_, _) => const Text('tailscale-settings'),
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        secureStorageProvider.overrideWithValue(
          secrets ?? InMemorySecureKeyValueStore(),
        ),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
      ],
      child: MaterialApp.router(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        routerConfig: router,
      ),
    ),
  );
  await tester.pump();
  return ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
}

/// The native device list, which [answer] picks from; returns the lists
/// shown, as they are shown.
List<PlatformNativeSheetOptionsSelectorRequest> _mockDeviceList(
  Future<String?> Function(PlatformNativeSheetOptionsSelectorRequest list)
  answer,
) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final channel = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentOptionsSelector',
    NativeSheetHostApi.pigeonChannelCodec,
  );
  final shown = <PlatformNativeSheetOptionsSelectorRequest>[];
  messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
    final list =
        (message! as List<Object?>).single!
            as PlatformNativeSheetOptionsSelectorRequest;
    shown.add(list);
    return <Object?>[await answer(list)];
  });
  addTearDown(
    () => messenger.setMockDecodedMessageHandler<Object?>(channel, null),
  );
  return shown;
}

/// The iOS native controls, with the Flutter fallbacks of iOS 26's drawn.
void _useIOS() {
  PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
  PlatformUiCapabilities.debugIOSMajorVersionOverride = 18;
  addTearDown(PlatformUiCapabilities.resetDebugOverrides);
  final bridge = NativeSheetBridge.instance;
  final previous = bridge.debugIsIOSOverride;
  bridge.debugIsIOSOverride = true;
  addTearDown(() => bridge.debugIsIOSOverride = previous);
}

Widget _wrap(Widget child, List<Override> overrides) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: AppTheme.light(TweakcnThemes.t3Chat),
      home: child,
    ),
  );
}

void main() {
  testWidgets('TailscaleSettingsPage renders controls and connects node', (
    tester,
  ) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final runtime = _FakeTailscaleRuntime();
    addTearDown(runtime.dispose);

    await tester.pumpWidget(
      _wrap(const TailscaleSettingsPage(), [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
      ]),
    );
    await tester.pumpAndSettle();

    expect(find.text('Tailscale'), findsOneWidget);
    expect(find.text('Inbuilt Tailscale'), findsOneWidget);
    expect(find.text('Off'), findsOneWidget);

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('demo.ts.net'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('homelab'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('homelab'), findsOneWidget);
  });

  testWidgets('TailscaleServerRoutingSelector updates routing override', (
    tester,
  ) async {
    ServerTailscaleRouting selected = ServerTailscaleRouting.auto;
    await tester.pumpWidget(
      _wrap(
        Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => TailscaleServerRoutingSelector(
              value: selected,
              onChanged: (next) => setState(() => selected = next),
            ),
          ),
        ),
        const [],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Always'));
    await tester.pumpAndSettle();
    expect(selected, ServerTailscaleRouting.always);
  });

  group('saving the settings', () {
    testWidgets('a save the device cannot store says so and keeps the key', (
      tester,
    ) async {
      final secrets = _Secrets();
      await _pumpPage(tester, secrets);
      secrets.refuseWrites = true;

      await tester.enterText(_authKeyField, 'tskey-auth-1');
      await tester.tap(find.text('Save settings'));
      await tester.pumpAndSettle();

      expect(
        find.text(lookupAppLocalizations(const Locale('en')).errorMessage),
        findsOneWidget,
      );
      expect(_authKeyText(tester), 'tskey-auth-1');
    });

    testWidgets('turning on that the device cannot store says so', (
      tester,
    ) async {
      await _pumpPage(tester, _Secrets());
      PreferencesStore.debugOverride(_RefusesEnabledWrites());

      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();

      expect(
        find.text(lookupAppLocalizations(const Locale('en')).errorMessage),
        findsOneWidget,
      );
      expect(find.text('Off'), findsOneWidget);
    });

    testWidgets('a key typed while a save is under way is kept', (
      tester,
    ) async {
      final secrets = _Secrets();
      await _pumpPage(tester, secrets);
      final write = secrets.holdWrites = Completer<void>();

      await tester.enterText(_authKeyField, 'tskey-auth-1');
      await tester.tap(find.text('Save settings'));
      await tester.pump();
      await tester.enterText(_authKeyField, 'tskey-auth-2');
      write.complete();
      await tester.pumpAndSettle();

      expect(_authKeyText(tester), 'tskey-auth-2');
    });

    testWidgets('nothing is saved before the stored settings fill the form', (
      tester,
    ) async {
      const headscale = 'https://headscale.example';
      final secrets = _Secrets()..holdReads = Completer<void>();
      await _pumpPage(
        tester,
        secrets,
        preferences: {PreferenceKeys.tailscaleControlUrl: headscale},
        settle: false,
      );
      await tester.pump();

      await tester.tap(find.text('Save settings'));
      secrets.holdReads!.complete();
      await tester.pumpAndSettle();
      expect(
        PreferencesStore.getString(PreferenceKeys.tailscaleControlUrl),
        headscale,
      );

      // Filled in, an address cleared on purpose is saved cleared.
      await tester.enterText(
        find.byWidgetPredicate(
          (widget) =>
              widget is EditableText && widget.controller.text == headscale,
        ),
        '',
      );
      await tester.tap(find.text('Save settings'));
      await tester.pumpAndSettle();
      expect(
        PreferencesStore.getString(PreferenceKeys.tailscaleControlUrl),
        '',
      );
    });

    testWidgets('signing out drops a key typed since, unless it fails', (
      tester,
    ) async {
      final secrets = _Secrets();
      // Still stored after the reset that fails, it keeps Sign out there.
      await secrets.write(key: 'tailscale_auth_key_v1', value: 'tskey-saved');
      await _pumpPage(
        tester,
        secrets,
        preferences: {PreferenceKeys.tailscaleEnabled: true},
      );
      Future<void> signOut() async {
        await tester.tap(find.text('Sign out & reset node'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Sign out & reset node').last);
        await tester.pumpAndSettle();
      }

      await tester.enterText(_authKeyField, 'tskey-auth-1');
      secrets.refuseWrites = true;
      await signOut();
      expect(_authKeyText(tester), 'tskey-auth-1');

      secrets.refuseWrites = false;
      await signOut();
      expect(_authKeyText(tester), '');
    });

    testWidgets('leaving while a save is under way is quiet', (tester) async {
      final secrets = _Secrets();
      await _pumpPage(tester, secrets);
      final write = secrets.holdWrites = Completer<void>();

      await tester.enterText(_authKeyField, 'tskey-auth-1');
      await tester.tap(find.text('Save settings'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      write.complete();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
    });
  });

  group('the device picker', () {
    testWidgets('leaving while Tailscale starts reads nothing of the form', (
      tester,
    ) async {
      final secrets = _Secrets()..holdReads = Completer<void>();
      final shown = ValueNotifier<bool>(true);
      await _pumpPicker(
        tester,
        _FakeTailscaleRuntime(),
        secrets: secrets,
        shown: shown,
      );

      await tester.tap(find.text('Pick from Tailscale'));
      await tester.pump();
      shown.value = false;
      await tester.pump();
      secrets.holdReads!.complete();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
    });

    testWidgets('a device picked once the form stopped taking one is dropped', (
      tester,
    ) async {
      _useIOS();
      const homelab = 'https://homelab.demo.ts.net';
      var answer = Completer<void>()..complete();
      final lists = _mockDeviceList((_) async {
        await answer.future;
        return homelab;
      });
      final enabled = ValueNotifier<bool>(true);
      final picked = <String>[];
      final container = await _pumpPicker(
        tester,
        _FakeTailscaleRuntime(),
        enabled: enabled,
        picked: picked,
      );
      await container
          .read(tailscaleControllerProvider.notifier)
          .updateConfig(enabled: true);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Pick from Tailscale'));
      await tester.pumpAndSettle();
      expect(picked, [homelab]);

      // The form starts checking its address while the list is open.
      answer = Completer<void>();
      await tester.tap(find.text('Pick from Tailscale'));
      await tester.pumpAndSettle();
      expect(lists, hasLength(2));
      enabled.value = false;
      await tester.pump();
      answer.complete();
      await tester.pumpAndSettle();
      expect(picked, [homelab]);
    });

    testWidgets('on iOS lists the devices a refresh found', (tester) async {
      _useIOS();
      final runtime = _FakeTailscaleRuntime()
        ..refreshed = _connected(const [_homelab, _nas]);
      final lists = _mockDeviceList((_) async => null);
      final container = await _pumpPicker(tester, runtime);
      await container
          .read(tailscaleControllerProvider.notifier)
          .updateConfig(enabled: true);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Pick from Tailscale'));
      await tester.pumpAndSettle();

      expect(
        lists.single.options.map((option) => option.id),
        containsAll(<String>[
          'https://homelab.demo.ts.net',
          'https://nas.demo.ts.net',
        ]),
      );
    });

    // Opened from a form, a native sheet could only hand back its values
    // once closed, so Tailscale could not be turned on and signed in to
    // from it.
    testWidgets('on iOS with no tailnet yet opens the settings page', (
      tester,
    ) async {
      _useIOS();
      await _pumpPicker(tester, _FakeTailscaleRuntime());

      await tester.tap(find.text('Pick from Tailscale'));
      await tester.pumpAndSettle();

      expect(find.text('tailscale-settings'), findsOneWidget);
    });
  });
}
