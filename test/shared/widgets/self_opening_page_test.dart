import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/held_web_view.dart';
import 'package:conduit/shared/widgets/web_content_embed.dart';
import 'package:conduit/shared/widgets/web_embed_scope.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/pages_of_height.dart';

const _page = '<h1>Tides</h1><p>High water at noon.</p>';
final _button = find.text('Open Preview');
final _wants = find.textContaining('wants to load something');

/// A tool's page in an answer that is drawn without anybody having opened it.
void main() {
  late PagesOfHeight webViews;
  late List<double> resized;

  setUp(() {
    webViews = _installPages();
    resized = [];
    debugForgetWebViewHoldsPages();
    debugForgetSelfOpeningPages();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var frame = 0; frame < 6; frame++) {
      await tester.pump();
    }
  }

  PlatformInAppWebViewWidgetCreationParams shown(WidgetTester tester) =>
      tester.widget<InAppWebView>(find.byType(InAppWebView)).platform.params;

  /// The page as a tool called with [args] gave it, in a chat under [rule].
  Future<void> show(
    WidgetTester tester, {
    String source = _page,
    String args = '',
    String rule = '',
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          webEmbedServerRuleProvider.overrideWithValue(rule),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          activeServerProvider.overrideWith(
            (ref) async => const ServerConfig(
              id: 'harbour',
              name: 'Harbour',
              url: 'https://chat.example.test',
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: WebEmbedServerScope(
                playsMedia: false,
                underRule: true,
                server: 'harbour',
                child: WebContentEmbed(
                  source: source,
                  argsText: args,
                  opensItself: true,
                  onResize: (_, by) => resized.add(by),
                  placeId: 'answer|embed:0',
                  debugTreatAsSupported: true,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    // As a page does that is there: the next one has its turn.
    if (find.byType(InAppWebView).evaluate().isNotEmpty) {
      shown(tester).onLoadStart!(webViews.pages.last, null);
    }
  }

  Future<void> leave(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(heldWebViewTurnLimit);
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    final variant = TargetPlatformVariant.only(platform);

    testWidgets('is there without a tap, and loads nothing', (tester) async {
      webViews.webViewVersion = '152.0.7000.1';
      await show(tester);

      final params = shown(tester);
      check(params.initialSettings!.blockNetworkLoads).equals(true);
      check(params.initialSettings!.javaScriptCanOpenWindowsAutomatically)
          .equals(false);
      final String document;
      if (platform == TargetPlatform.iOS) {
        check(params.initialSettings!.contentBlockers!).isNotEmpty();
        document = params.initialData!.data;
      } else {
        final answer = await params.shouldInterceptRequest!(
          webViews.pages.single,
          WebResourceRequest(
            url: WebUri.uri(webViews.pages.single.address!),
            isForMainFrame: true,
            headers: const {},
          ),
        );
        check(answer!.headers!).containsKey('Connection-Allowlist');
        document = utf8.decode(answer.data!);
      }
      check(document)
        ..contains("connect-src 'none'")
        ..contains("form-action 'none'")
        ..contains('High water at noon.');
      check(_button.evaluate()).isEmpty();
      // A link to a part of it brings that part into view.
      check(params.initialUserScripts!.map((script) => script.source)).contains(
        webEmbedLinksScript(
          held: true,
          android: platform == TargetPlatform.android,
          tellsParts: true,
        ),
      );
      await leave(tester);
    }, variant: variant);

    testWidgets('goes nowhere when nobody touched it', (tester) async {
      webViews.webViewVersion = '152.0.7000.1';
      await show(tester);
      final params = shown(tester);
      for (final address in [
        'https://harbour.example/tides',
        'http://harbour.example/tides',
        'mailto:harbour@example.com',
        'tidesapp://open',
      ]) {
        for (final mainFrame in [true, false]) {
          // WebKit names a link a script clicked as it names a tapped one.
          for (final kind in [
            NavigationType.OTHER,
            NavigationType.FORM_SUBMITTED,
            NavigationType.LINK_ACTIVATED,
          ]) {
            final policy = await params.shouldOverrideUrlLoading!(
              webViews.pages.single,
              NavigationAction(
                request: URLRequest(url: WebUri(address)),
                isForMainFrame: mainFrame,
                hasGesture: platform == TargetPlatform.android ? false : null,
                navigationType: kind,
              ),
            );
            check(
              because: '$address $mainFrame $kind',
              policy,
            ).equals(NavigationActionPolicy.CANCEL);
          }
        }
      }
      await leave(tester);
    }, variant: variant);
  }

  testWidgets('waits for a tap where the web view cannot hold it', (
    tester,
  ) async {
    for (final version in ['151.0.7000.1', 'unknown', null]) {
      debugForgetWebViewHoldsPages();
      webViews.webViewVersion = version;
      await show(tester);
      check(because: '$version', _button.evaluate()).isNotEmpty();
      check(because: '$version', webViews.pages).isEmpty();
      await leave(tester);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  final iOS = TargetPlatformVariant.only(TargetPlatform.iOS);

  testWidgets('an address waits for a tap', (tester) async {
    await show(tester, source: 'https://harbour.example/tides');
    check(_button.evaluate()).isNotEmpty();
    check(webViews.pages).isEmpty();
  }, variant: iOS);

  testWidgets('one that needs more as it starts is a card, also when it comes '
      'back, and its button opens it with everything', (tester) async {
    await show(tester);
    webViews.pages.single.tell(kWebEmbedStoppedHandler, [true]);
    await settle(tester);
    check(find.byType(InAppWebView).evaluate()).isEmpty();
    check(_button.evaluate()).isNotEmpty();
    check(_wants.evaluate()).isEmpty();

    await leave(tester);
    await show(tester);
    check(webViews.pages).length.equals(1);

    await tester.tap(_button);
    await settle(tester);
    check(webViews.pages).length.equals(2);
    check(shown(tester).initialSettings!.blockNetworkLoads).equals(false);
    // Given with the web view, which waits for its rules.
    check(shown(tester).initialData!.data)
      ..contains('High water at noon.')
      ..not((it) => it.contains("connect-src 'none'"));
    await leave(tester);
  }, variant: iOS);

  testWidgets('one that wants more later stays, says so, and its button opens '
      'it with everything', (tester) async {
    await show(tester);
    webViews.pages.single.tell(kWebEmbedStoppedHandler, [false]);
    await settle(tester);
    check(shown(tester).initialSettings!.blockNetworkLoads).equals(true);
    check(webViews.pages).length.equals(1);
    check(_wants.evaluate()).isNotEmpty();

    await tester.ensureVisible(_button);
    await tester.tap(_button);
    await settle(tester);
    check(shown(tester).initialSettings!.blockNetworkLoads).equals(false);
    check(_wants.evaluate()).isEmpty();
    await leave(tester);
  }, variant: iOS);

  testWidgets('one somebody opened is not open for other arguments', (
    tester,
  ) async {
    await show(tester, args: '{"berth": 1}');
    webViews.pages.last.tell(kWebEmbedStoppedHandler, [false]);
    await settle(tester);
    await tester.ensureVisible(_button);
    await tester.tap(_button);
    await settle(tester);
    check(shown(tester).initialSettings!.blockNetworkLoads).equals(false);

    await show(tester, args: '{"berth": 2}');
    // The page before still has its turn.
    await tester.pump(heldWebViewTurnLimit);
    final params = shown(tester);
    check(params.initialSettings!.blockNetworkLoads).equals(true);
    check(params.initialData!.data).contains('berth');
    await leave(tester);
  }, variant: iOS);

  testWidgets('that one was a card says nothing of it under another rule or '
      'with other arguments', (tester) async {
    await show(tester);
    webViews.pages.single.tell(kWebEmbedStoppedHandler, [true]);
    await settle(tester);
    check(find.byType(InAppWebView).evaluate()).isEmpty();

    await show(tester, rule: "img-src 'none'");
    await tester.pump(heldWebViewTurnLimit);
    check(shown(tester).initialData!.data).contains('img-src &amp;#39;none');
    await leave(tester);
    await show(tester, args: '{"berth": 2}');
    check(find.byType(InAppWebView).evaluate()).isNotEmpty();
    await leave(tester);
    await show(tester);
    check(find.byType(InAppWebView).evaluate()).isEmpty();
    await leave(tester);
  }, variant: iOS);

  testWidgets('says how much higher it gets, and has its room at once when it '
      'comes back', (tester) async {
    webViews.nextHeight = 500;
    await show(tester);
    webViews.pages.single.speak();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    check(tester.getSize(find.byKey(pageOfHeightKey)).height).equals(500);
    check(resized).deepEquals([500 - kWebEmbedFallbackHeight]);

    await leave(tester);
    await show(tester);
    check(tester.getSize(find.byType(WebContentFrame)).height).equals(500);
    check(resized).length.equals(1);
    await leave(tester);
  }, variant: iOS);
}

/// Plays the web view plugin until the test is over.
PagesOfHeight _installPages() {
  final webViews = PagesOfHeight();
  final previous = InAppWebViewPlatform.instance;
  InAppWebViewPlatform.instance = webViews;
  addTearDown(() {
    if (previous != null) InAppWebViewPlatform.instance = previous;
  });
  return webViews;
}
