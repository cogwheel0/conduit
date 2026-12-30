import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/current_localizations.dart';
import 'package:conduit/features/hermes/services/hermes_dashboard_sign_in.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final _presentWebSignIn = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.presentWebSignIn',
  NativeSheetHostApi.pigeonChannelCodec,
);

final _dismiss = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.dismiss',
  NativeSheetHostApi.pigeonChannelCodec,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // Nothing is owed there: no clearing goes before the sign-in.
    final marks = Directory.systemTemp.createTempSync('hermes-sign-in');
    SignInStoreMark.debugDirectory = marks;
    addTearDown(() async {
      await resetWebViewCookieHelperForTesting();
      SignInStoreMark.debugDirectory = null;
      marks.deleteSync(recursive: true);
    });
    NativeSheetBridge.instance
      ..debugIsIOSOverride = true
      ..debugSettingsSheetOpen = true;
    // The web view's cookie store, which this test has none of, cannot be
    // read: the sign-in's cookies cannot be recorded.
    debugIsWebViewSupportedOverride = true;
  });

  tearDown(() {
    NativeSheetBridge.instance
      ..debugIsIOSOverride = null
      ..debugSettingsSheetOpen = false;
    debugIsWebViewSupportedOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockDecodedMessageHandler<Object?>(_presentWebSignIn, null)
      ..setMockDecodedMessageHandler<Object?>(_dismiss, null);
  });

  test('a sign-in over the sheet whose cookies cannot be recorded does not '
      'count, so Sign Out is not left a session it cannot delete', () async {
    var presented = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_presentWebSignIn, (_) async {
          presented = true;
          return <Object?>[true];
        });

    final outcome = await const HermesDashboardSignIn().signIn(
      const HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
      ),
    );

    // Presented and signed in, then refused for want of its cookies.
    check(presented).isTrue();
    check(outcome).equals(HermesDashboardSignInOutcome.notSignedIn);
  });

  // #2143: as the Flutter windows (sign_in_window_later_host_test.dart).
  test(
    'a sign-in over the sheet does not go on to a server that needs '
    'Tailscale where web views take no rule, and says it was stopped',
    () async {
      TailscaleWebViewGate.debugEmbedRule = (
        router: TailscaleRouter()
          ..updateState(
            config: const TailscaleConfig(),
            status: const TailscaleStatus(),
          )
          ..setServerOverrides(const [
            (
              url: 'https://ai.internal.lan',
              routing: ServerTailscaleRouting.always,
            ),
          ]),
        sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
        takes: Future.value(WebViewRules.none),
      );
      addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
      final bridge = NativeSheetBridge.instance;
      final answers = <(String, bool?)>[];
      var closed = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(_presentWebSignIn, (
            message,
          ) async {
            final request =
                (message! as List).single as PlatformWebSignInRequest;
            check(request.pageScript).contains('"ai.internal.lan"');
            for (final url in [
              'https://hermes.example/login',
              'https://idp.example.org/authorize',
              'https://ai.internal.lan/authorize',
              'https://hermes.example/',
            ]) {
              final allowed = await bridge.webSignInAllowsNavigation(
                request.sessionId,
                url,
              );
              answers.add((url, allowed));
              // As the sheet's web view does, which may ask once more before it
              // has gone.
              closed = closed || allowed == null;
            }
            check(
              await bridge.webSignInChecksPage(
                request.sessionId,
                'https://hermes.example/',
              ),
            ).isFalse();
            // Closed by the user otherwise: this never ends.
            return closed ? <Object?>[false] : Completer<Object?>().future;
          });

      final outcome = await const HermesDashboardSignIn().signIn(
        const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          mode: HermesBackendMode.desktopGateway,
        ),
      );

      check(answers).deepEquals([
        ('https://hermes.example/login', true),
        ('https://idp.example.org/authorize', true),
        ('https://ai.internal.lan/authorize', null),
        ('https://hermes.example/', false),
      ]);
      check(outcome).equals(HermesDashboardSignInOutcome.notCovered);
    },
  );

  // #2240: the sheet's own words are set before anything is known, so a page
  // that list keeps out is not left to fail there: Settings says it.
  for (final (point, inForce, unreadAt) in [
    ('before it opens, with no rule in force', false, 0),
    ('before it opens, with the rule in force', true, 0),
    ('when it goes on, with no rule in force', false, 1),
    ('when it goes on, with the rule in force', true, 1),
    ('never', true, 2),
  ]) {
    test('a sign-in over the sheet asks whether the saved servers could be '
        'read when a page is to load: $point', () async {
      final router = TailscaleRouter()
        ..updateState(
          config: const TailscaleConfig(),
          status: const TailscaleStatus(),
        );
      void unread(bool heldBack) =>
          router.setServerOverrides(const [], heldBack: heldBack);
      // As the sign-in begins, the opposite of what is so when it counts.
      unread(unreadAt != 0);
      TailscaleWebViewGate.debugEmbedRule = (
        router: router,
        sync: WebViewProxySync<TailscaleRouter>((_, _) async => inForce),
        takes: Future.value(WebViewRules.someHosts),
      );
      addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
      final bridge = NativeSheetBridge.instance;
      final said = <String>[];
      final answers = <bool?>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockDecodedMessageHandler<Object?>(_presentWebSignIn, (
            message,
          ) async {
            final request =
                (message! as List).single as PlatformWebSignInRequest;
            said.add(request.loadFailedMessage);
            if (unreadAt == 1) unread(true);
            answers.add(
              await bridge.webSignInAllowsNavigation(
                request.sessionId,
                'https://idp.example.org/authorize',
              ),
            );
            // Read again before the sheet has gone: why it stopped stays.
            unread(false);
            return <Object?>[false];
          });

      final signingIn = const HermesDashboardSignIn().signIn(
        const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          mode: HermesBackendMode.desktopGateway,
        ),
      );
      unread(unreadAt == 0);
      final outcome = await signingIn;

      check(outcome).equals(
        unreadAt == 2
            ? HermesDashboardSignInOutcome.notSignedIn
            : HermesDashboardSignInOutcome.serversUnread,
      );
      check(answers)
          .deepEquals([if (unreadAt == 1) null, if (unreadAt == 2) true]);
      check(said).deepEquals([
        if (unreadAt != 0)
          currentAppLocalizations().hermesDashboardSignInLoadFailed,
      ]);
    });
  }

  test('over the sheet, only a page that may load can end the sign-in, and '
      'the first that does says why', () async {
    const saved = [
      (url: 'https://ai.internal.lan', routing: ServerTailscaleRouting.always),
    ];
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      )
      ..setServerOverrides(saved);
    TailscaleWebViewGate.debugEmbedRule = (
      router: router,
      sync: WebViewProxySync<TailscaleRouter>((_, _) async => false),
      takes: Future.value(WebViewRules.someHosts),
    );
    addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
    final bridge = NativeSheetBridge.instance;
    bool? link = true;
    var together = const <bool?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_presentWebSignIn, (
          message,
        ) async {
          final request = (message! as List).single as PlatformWebSignInRequest;
          Future<bool?> ask(String url) =>
              bridge.webSignInAllowsNavigation(request.sessionId, url);
          router.setServerOverrides(saved, heldBack: true);
          // The dashboard's rule refuses the link; the sign-in goes on.
          link = await ask('http://idp.example.org/help');
          // Asked at the same time; the second would need Tailscale anyway.
          together = await Future.wait([
            ask('https://idp.example.org/authorize'),
            ask('https://ai.internal.lan/authorize'),
          ]);
          return <Object?>[false];
        });

    final outcome = await const HermesDashboardSignIn().signIn(
      const HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
      ),
    );
    check(link).equals(false);
    // The sheet closes on the first; whatever the second is told is nothing.
    check(together.first).isNull();
    check(outcome).equals(HermesDashboardSignInOutcome.serversUnread);
  });

  test('over the sheet, a page still asked about as the sign-in returns to '
      'the dashboard is refused, and does not end it', () async {
    final asked = Completer<void>();
    final rule = Completer<bool>();
    var opened = false;
    final router = TailscaleRouter()
      ..updateState(
        config: const TailscaleConfig(),
        status: const TailscaleStatus(),
      )
      ..setServerOverrides(const []);
    TailscaleWebViewGate.debugEmbedRule = (
      router: router,
      sync: WebViewProxySync<TailscaleRouter>((_, _) {
        // The rule the sheet opens with is in force at once.
        if (!opened) return Future.value(true);
        if (!asked.isCompleted) asked.complete();
        return rule.future;
      }),
      takes: Future.value(WebViewRules.someHosts),
    );
    addTearDown(() => TailscaleWebViewGate.debugEmbedRule = null);
    final bridge = NativeSheetBridge.instance;
    final answers = <bool?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_presentWebSignIn, (
          message,
        ) async {
          final request = (message! as List).single as PlatformWebSignInRequest;
          Future<bool?> ask(String url) =>
              bridge.webSignInAllowsNavigation(request.sessionId, url);
          answers.add(await ask('https://idp.example.org/authorize'));
          // The next page's server needs another rule, which takes its time.
          opened = true;
          router.setServerOverrides(const [
            (
              url: 'https://ai.internal.lan',
              routing: ServerTailscaleRouting.always,
            ),
          ]);
          final late = ask('https://ai.internal.lan/next');
          await asked.future;
          answers.add(await ask('https://hermes.example/'));
          rule.complete(false);
          answers
            ..add(await late)
            ..add(await ask('https://hermes.example/home'));
          return <Object?>[false];
        });

    final outcome = await const HermesDashboardSignIn().signIn(
      const HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
      ),
    );
    check(answers).deepEquals([true, true, false, true]);
    check(outcome).equals(HermesDashboardSignInOutcome.notSignedIn);
  });

  test('a page asked about while the sheet closes is not loaded', () async {
    final asked = Completer<void>();
    final judged = Completer<bool>();
    late Future<bool?> answer;
    final bridge = NativeSheetBridge.instance;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_presentWebSignIn, (
          message,
        ) async {
          final request = (message! as List).single as PlatformWebSignInRequest;
          answer = bridge.webSignInAllowsNavigation(
            request.sessionId,
            'https://hermes.example/next',
          );
          await asked.future;
          return <Object?>[false];
        });

    final signedIn = await bridge.presentWebSignIn(
      mayLoad: () async => true,
      title: 'Sign in',
      url: 'https://hermes.example/login',
      pageScript: () => '',
      checkScript: 'return true;',
      checkUrl: 'https://hermes.example/api/status',
      loadFailedMessage: 'Could not load',
      allowsNavigation: (_) {
        asked.complete();
        return judged.future;
      },
      checksPage: (_) => true,
    );
    check(signedIn).isFalse();
    judged.complete(true);
    check(await answer).equals(false);
  });

  test('the sheet\'s web sign-in loads nothing unless its rule allows, nor '
      'once Settings has closed while it waited', () async {
    var presented = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_presentWebSignIn, (_) async {
          presented++;
          return <Object?>[true];
        });
    final bridge = NativeSheetBridge.instance;
    Future<bool> present(Future<bool> Function() mayLoad) =>
        bridge.presentWebSignIn(
          mayLoad: mayLoad,
          title: 'Sign in',
          url: 'https://hermes.example/login',
          pageScript: () => '',
          checkScript: 'return true;',
          checkUrl: 'https://hermes.example/api/status',
          loadFailedMessage: 'Could not load',
          allowsNavigation: (_) => true,
          checksPage: (_) => true,
        );

    check(await present(() async => false)).isFalse();
    check(
      await present(() async {
        bridge.debugSettingsSheetOpen = false;
        return true;
      }),
    ).isFalse();
    // Closed and shown again while it waited: not the Settings it began
    // over, so not opened over the new one.
    bridge.debugSettingsSheetOpen = true;
    check(
      await present(() async {
        bridge
          ..debugSettingsSheetOpen = false
          ..debugSettingsSheetOpen = true;
        return true;
      }),
    ).isFalse();
    check(presented).equals(0);

    // Settings dismissed while the wait never ends: it ends with it, so
    // nothing queued behind the sign-in is held.
    bridge.debugSettingsSheetOpen = true;
    final waiting = present(() => Completer<bool>().future);
    bridge.onDismissed();
    check(await waiting).isFalse();
    check(presented).equals(0);
  });

  testWidgets('a sign-in that needs the Flutter page waits for Settings to '
      'have gone', (tester) async {
    var dismissed = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_dismiss, (_) async {
          dismissed++;
          return <Object?>[true];
        });
    var finished = false;
    final signingIn = const HermesDashboardSignIn()
        .signIn(
          HermesConfig(
            enabled: true,
            baseUrl: 'https://hermes.example',
            mode: HermesBackendMode.desktopGateway,
            // Only the Flutter page sends access headers.
            desktopCredentials: HermesDesktopCredentials(
              accessHeaders: const {'CF-Access-Client-Id': 'synthetic-id'},
            ),
          ),
        )
        .whenComplete(() => finished = true);

    // Asked to close, the sheet is still leaving, past the wait for it.
    await tester.pump(const Duration(seconds: 3));
    check(dismissed).equals(1);
    check(finished).isFalse();

    NativeSheetBridge.instance.onDismissed();
    await tester.pump();
    await signingIn;
    check(finished).isTrue();
  });
}
