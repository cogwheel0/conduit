import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/views/settings_page_view.dart';
import 'package:conduit/features/tailscale/widgets/tailscale_peer_picker.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show apiServiceProvider;
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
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
  Future<TailscaleRouteAnswer> routeTo(String host, int port) async =>
      TailscaleRouteAnswer.tailnet;

  @override
  void setTailnetOnlyHosts(Map<String, bool>? hosts) {}

  @override
  void rebind() {}

  @override
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() => unawaited(_events.close());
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
  proxyTailnetUsername: 'u-tailnet',
  proxyPassword: 'p',
  peers: peers,
);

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
void _useIOS({int major = 18}) {
  PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.iOS;
  PlatformUiCapabilities.debugIOSMajorVersionOverride = major;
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

/// The app root as far as Settings needs it: it attaches the controller.
final class _App extends ConsumerStatefulWidget {
  const _App(this.child);

  final Widget child;

  @override
  ConsumerState<_App> createState() => _AppState();
}

final class _AppState extends ConsumerState<_App> {
  @override
  void initState() {
    super.initState();
    ref.read(settingsControllerProvider).attach(ref);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// A sheet holding a form with the device picker, its own pages inside it
/// as the Add Account sheet has, over a screen; Tailscale's route is the
/// app's own.
Future<void> _pumpFormSheet(WidgetTester tester) async {
  PreferencesStore.debugOverride(InMemoryKeyValueStore());
  addTearDown(PreferencesStore.debugReset);
  final runtime = _FakeTailscaleRuntime();
  addTearDown(runtime.dispose);
  final router = GoRouter(
    navigatorKey: NavigationService.navigatorKey,
    routes: [
      GoRoute(
        path: '/',
        builder: (context, _) => Scaffold(
          body: Center(
            child: Builder(
              builder: (context) => AdaptiveButton(
                label: 'Add account',
                style: AdaptiveButtonStyle.plain,
                onPressed: () => ThemedSheets.showCustom<void>(
                  context: context,
                  builder: (_) => SizedBox(
                    height: 400,
                    child: Navigator(
                      onGenerateRoute: (_) => PageRouteBuilder<void>(
                        pageBuilder: (_, _, _) => Material(
                          child: Column(
                            children: [
                              const AdaptiveTextField(),
                              TailscalePeerPickerButton(
                                onPeerUrlSelected: (_) {},
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      GoRoute(
        path: Routes.tailscale,
        name: RouteNames.tailscale,
        builder: (_, _) =>
            const SettingsDetailPage(detailId: NativeSheetRoutes.tailscale),
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        tailscaleRuntimePortProvider.overrideWithValue(runtime),
        tailscaleRouterProvider.overrideWithValue(TailscaleRouter()),
        // No account signed in, as on the sign-in screens.
        currentUserProvider2.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
      ],
      child: _App(
        MaterialApp.router(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          routerConfig: router,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the settings page opens over a form in a sheet, with its '
      'own back control, which returns to the form as it was', (tester) async {
    // The glass bar of iOS 26, whose controls a covering sheet hides.
    _useIOS(major: 26);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await _pumpFormSheet(tester);
    await tester.tap(find.text('Add account'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'https://example.test');

    await tester.tap(find.text('Pick from Tailscale'));
    await tester.pumpAndSettle();

    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.byType(SettingsDetailPage), findsOneWidget);
    expect(find.text(l10n.tailscaleEnableLabel).hitTestable(), findsOneWidget);

    // Its own back control, for a person who cannot swipe: the sheet under
    // it does not cover it.
    final back = find.byKey(
      const ValueKey<String>('utility-route-back-button'),
    );
    expect(back.hitTestable(), findsOneWidget);
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(find.byType(SettingsDetailPage), findsNothing);
    expect(find.text('https://example.test').hitTestable(), findsOneWidget);
  });

  for (final inBuild in [true, false]) {
    testWidgets('TailscaleServerRoutingSelector '
        '${inBuild ? 'offers' : 'withholds'} Always '
        '${inBuild ? 'with' : 'without'} the library', (tester) async {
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
          [
            if (inBuild)
              tailscaleRuntimePortProvider.overrideWithValue(
                _FakeTailscaleRuntime(),
              ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Always'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(
        selected,
        inBuild ? ServerTailscaleRouting.always : ServerTailscaleRouting.auto,
      );
    });
  }

  testWidgets('a saved Always stays shown without the library, and once '
      'left cannot be chosen again', (tester) async {
    ServerTailscaleRouting selected = ServerTailscaleRouting.always;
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
    Set<ServerTailscaleRouting> shown() => tester
        .widget<SegmentedButton<ServerTailscaleRouting>>(
          find.byType(SegmentedButton<ServerTailscaleRouting>),
        )
        .selected;
    expect(shown(), {ServerTailscaleRouting.always});

    await tester.tap(find.text('Automatic'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Always'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(selected, ServerTailscaleRouting.auto);
    expect(shown(), {ServerTailscaleRouting.auto});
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
