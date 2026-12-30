import 'dart:async';

import 'package:conduit/features/auth/views/openwebui_web_sign_in_page.dart';
import 'package:conduit/features/auth/views/proxy_auth_page.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/hermes/services/hermes_dashboard_rest_bridge.dart';
import 'package:conduit/features/hermes/services/hermes_dashboard_sign_in.dart';
import 'package:conduit/features/hermes/views/hermes_dashboard_auth_page.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/flutter_cookie_jar.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/web_sign_in_rig.dart';

/// Signing in doesn't wait for the web views' store to be cleared after a
/// sign-out: the device keeps that it is to be, and each page that uses the
/// store clears it before it shows, also once the app was closed meanwhile.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final presentWebSignIn = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentWebSignIn',
    NativeSheetHostApi.pigeonChannelCodec,
  );
  const server = ServerConfig(
    id: 'server-1',
    name: 'Open WebUI',
    url: 'https://open-webui.example',
    isActive: true,
  );
  const hermes = HermesDashboardAuthPage(
    config: HermesConfig(
      enabled: true,
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
    ),
  );

  /// Settings is open over the app, and [shown] answers a sign-in it shows.
  void overSettings(Future<Object?> Function(Object? request) shown) {
    final bridge = NativeSheetBridge.instance
      ..debugIsIOSOverride = true
      ..debugSettingsSheetOpen = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          ..setMockDecodedMessageHandler<Object?>(presentWebSignIn, shown);
    addTearDown(() {
      bridge
        ..debugIsIOSOverride = null
        ..debugSettingsSheetOpen = false;
      messenger.setMockDecodedMessageHandler<Object?>(presentWebSignIn, null);
    });
  }

  Future<void> shows(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// A sign-out, of all accounts or of one, and then the app closed if
  /// [closed]. No clearing is under way.
  Future<void> signOut({required bool all, required bool closed}) async {
    expect(
      await const FlutterCookieJar().clearBeforeNextSignIn(everything: all),
      isTrue,
    );
    if (closed) await resetWebViewCookieHelperForTesting();
  }

  for (final (name, page) in <(String, Widget)>[
    (
      "a proxy's page",
      const ProxyAuthPage(config: ProxyAuthConfig(serverConfig: server)),
    ),
    ('the SSO page', const SsoAuthPage(serverConfig: server)),
    (
      "Open WebUI's own page",
      const OpenWebUiWebSignInPage(serverConfig: server),
    ),
    ("Hermes' page", hermes),
  ]) {
    for (final closed in [false, true]) {
      testWidgets('$name shows only once the store is cleared after signing '
          'out of all accounts${closed ? ' and closing the app' : ''}', (
        tester,
      ) async {
        final rig = WebSignInRig(server);
        InAppWebViewPlatform.instance = rig.webViews;
        OpenWebUiServerVersions.heard(server.url, '0.14.3');
        await signOut(all: true, closed: closed);
        expect(rig.markOnDisk, 'full');
        final held = Completer<void>();
        rig.storeHeld = held.future;

        await tester.pumpWidget(rig.app(page));
        await shows(tester);
        expect(rig.storeClears, 1);
        expect(rig.webViewsBuilt, 0);

        held.complete();
        await shows(tester);
        expect(rig.webViewsBuilt, 1);
        expect(rig.markWhenBuilt.single, isNot('full'));
      });
    }
  }

  for (final all in [true, false]) {
    final what = all
        ? 'clears the store first after signing out of all accounts'
        : 'clears nothing after signing out of one account';

    test("Hermes' sign-in over Settings $what", () async {
      final rig = WebSignInRig(server);
      InAppWebViewPlatform.instance = rig.webViews;
      await signOut(all: all, closed: true);
      final clearsWhenShown = <int>[];
      overSettings((_) async {
        clearsWhenShown.add(rig.storeClears);
        return <Object?>[false];
      });

      await const HermesDashboardSignIn().signIn(hermes.config);

      expect(clearsWhenShown, [all ? 1 : 0]);
    });

    test("Hermes' hidden page $what", () async {
      final rig = WebSignInRig(server);
      InAppWebViewPlatform.instance = rig.webViews;
      await signOut(all: all, closed: true);

      final bridge = HermesDashboardRestBridge(
        root: Uri.parse('https://hermes.example/'),
        accessHeaders: const {},
      );
      await pumpEventQueue();
      expect(rig.storeClears, all ? 1 : 0);
      await bridge.close();
    });
  }

  test("Hermes' hidden page asks once the store is cleared, though it "
      "couldn't be the first time", () async {
    final rig = WebSignInRig(server)..storeStays = true;
    InAppWebViewPlatform.instance = rig.webViews;
    await signOut(all: true, closed: true);
    final root = Uri.parse('https://hermes.example/');
    final bridge = HermesDashboardRestBridge(
      root: root,
      accessHeaders: const {},
    );
    Future<int> ask() async =>
        (await bridge.request('GET', root.resolve('api/sessions'))).status;

    await expectLater(ask(), throwsStateError);
    rig.storeStays = false;
    expect(await ask(), 200);
    expect(await ask(), 200);
    expect(rig.storeClears, 2);
    await bridge.close();
  });

  test("Hermes' sign-in over Settings says that the store can't be cleared, "
      'and opens nothing', () async {
    final rig = WebSignInRig(server)..storeStays = true;
    InAppWebViewPlatform.instance = rig.webViews;
    await signOut(all: true, closed: true);
    var shown = false;
    overSettings((_) async {
      shown = true;
      return <Object?>[false];
    });

    expect(
      await const HermesDashboardSignIn().signIn(hermes.config),
      HermesDashboardSignInOutcome.notCleared,
    );
    expect(shown, isFalse);
  });

  testWidgets("Hermes' page waits for a clearing under way that nothing "
      'notes', (tester) async {
    final rig = WebSignInRig(server);
    InAppWebViewPlatform.instance = rig.webViews;
    final held = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    rig.storeHeld = held.future;
    final clearing = const FlutterCookieJar().clearAll();
    expect(rig.markOnDisk, isNull);

    await tester.pumpWidget(rig.app(hermes));
    await shows(tester);
    expect(rig.webViewsBuilt, 0);

    held.complete();
    await shows(tester);
    expect(await clearing, isTrue);
    expect(rig.webViewsBuilt, 1);
  });

  testWidgets("Hermes' page clears nothing after signing out of one account", (
    tester,
  ) async {
    final rig = WebSignInRig(server);
    InAppWebViewPlatform.instance = rig.webViews;
    await signOut(all: false, closed: true);

    await tester.pumpWidget(rig.app(hermes));
    await shows(tester);

    expect(rig.webViewsBuilt, 1);
    expect(rig.storeClears, 0);
    // Still there for the next account's page.
    expect(rig.markOnDisk, 'window');
  });

  testWidgets("Hermes' page shows nothing when the store can't be cleared, "
      'and says so', (tester) async {
    final rig = WebSignInRig(server)..storeStays = true;
    InAppWebViewPlatform.instance = rig.webViews;
    await signOut(all: true, closed: true);

    await tester.pumpWidget(rig.app(hermes));
    await shows(tester);

    expect(rig.webViewsBuilt, 0);
    expect(rig.markOnDisk, 'full');
    expect(
      find.textContaining("couldn't clear an earlier sign-in"),
      findsOneWidget,
    );
  });
}
