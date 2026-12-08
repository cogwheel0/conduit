import 'dart:async';

import 'package:conduit/features/tailscale/views/tailscale_settings_page.dart';
import 'package:conduit/features/tailscale/widgets/tailscale_peer_picker.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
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
    emitStatus(
      const TailscaleStatus(
        state: TailscaleConnectionState.connected,
        backendState: 'Running',
        selfIp: '100.64.0.1',
        tailnetName: 'demo.ts.net',
        proxyPort: 54321,
        proxyUsername: 'u',
        proxyPassword: 'p',
        peers: <TailscalePeer>[
          TailscalePeer(
            id: 'peer-1',
            hostName: 'homelab',
            dnsName: 'homelab.demo.ts.net',
            tailscaleIps: <String>['100.64.0.2'],
            os: 'linux',
            online: true,
          ),
        ],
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
}
