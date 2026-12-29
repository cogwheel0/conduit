import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit/features/terminal/widgets/html_file_preview.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/web_content_embed.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/embed_rule.dart';
import '../../../support/rule_waits.dart';
import '../../../support/web_view_features.dart';

/// The web views on screen: a page runs as long as its own is mounted.
final class _WebViews extends InAppWebViewPlatform {
  final shown = <_SurfaceState>[];
  var opened = 0;

  /// Whether the device's web view runs a script before the page's own.
  var scriptsFirst = true;

  @override
  PlatformWebViewFeature createPlatformWebViewFeatureStatic() =>
      TestWebViewFeatures(scriptsFirst: scriptsFirst);

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) => _WebView(params, this);

  /// The web views that only find out where a window was to go.
  final windows = <_Window>[];

  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
    PlatformHeadlessInAppWebViewCreationParams params,
  ) {
    final window = _Window(params);
    windows.add(window);
    return window;
  }
}

final class _Window extends PlatformHeadlessInAppWebView {
  _Window(super.params) : super.implementation();

  @override
  Future<void> run() async {}

  @override
  Future<void> dispose() async {}
}

final class _WebView extends PlatformInAppWebViewWidget {
  _WebView(super.params, this.webViews) : super.implementation();

  final _WebViews webViews;

  @override
  Widget build(BuildContext context) =>
      _Surface(params: params, webViews: webViews);

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();

  @override
  void dispose() {}
}

class _Surface extends StatefulWidget {
  const _Surface({required this.params, required this.webViews});

  final PlatformInAppWebViewWidgetCreationParams params;
  final _WebViews webViews;

  @override
  State<_Surface> createState() => _SurfaceState();
}

class _SurfaceState extends State<_Surface> {
  late final page = _Page(widget.params);

  @override
  void initState() {
    super.initState();
    widget.webViews
      ..shown.add(this)
      ..opened += 1;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.params.onWebViewCreated!(
        InAppWebViewController.fromPlatform(platform: page),
      );
    });
  }

  @override
  void dispose() {
    widget.webViews.shown.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

final class _Page extends PlatformInAppWebViewController {
  _Page(this._view)
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'file'),
      );

  final PlatformInAppWebViewWidgetCreationParams _view;
  String? document;
  Map<String, String>? headers;

  /// Asks the app for the page first, as Android's web view does.
  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    @Deprecated('Use `allowingReadAccessTo` instead')
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async {
    final answer = await answerTo(urlRequest.url!, isForMainFrame: true);
    document = utf8.decode(answer!.data!);
    headers = answer.headers;
  }

  Future<WebResourceResponse?> answerTo(
    WebUri url, {
    required bool isForMainFrame,
  }) async => _view.shouldInterceptRequest?.call(
    InAppWebViewController.fromPlatform(platform: this),
    WebResourceRequest(url: url, isForMainFrame: isForMainFrame),
  );

  @override
  Future<void> loadData({
    required String data,
    String mimeType = 'text/html',
    String encoding = 'utf8',
    WebUri? baseUrl,
    WebUri? historyUrl,
    WebUri? allowingReadAccessTo,
    Uri? androidHistoryUrl,
    Uri? iosAllowingReadAccessTo,
  }) async => document = data;
}

void main() {
  late _WebViews webViews;
  late RuleWaits waits;

  /// Holds the next server back while the app changes to it.
  Completer<void>? switching;

  setUp(() {
    waits = RuleWaits();
    switching = null;
    final previous = InAppWebViewPlatform.instance;
    InAppWebViewPlatform.instance = webViews = _WebViews();
    addTearDown(() {
      if (previous != null) InAppWebViewPlatform.instance = previous;
    });
  });

  Future<void> show(
    WidgetTester tester,
    Widget child, {
    WorkerPort worker = const InlineWorkerPort(),
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          workerPortProvider.overrideWithValue(worker),
          webEmbedServerRuleProvider.overrideWith((ref) => ref.watch(_rule)),
          webEmbedServerRuleWaitProvider.overrideWithValue(waits),
          activeServerProvider.overrideWith((ref) async {
            final id = ref.watch(_server);
            await switching?.future;
            return ServerConfig(
              id: id,
              name: 'Harbour',
              url: 'https://chat.example.test',
            );
          }),
          backendConfigProvider.overrideWith(_NoConfig.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: child),
        ),
      ),
    );
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
  }

  Widget preview(String html) => HtmlFilePreview(
    html: html,
    source: const Text('The source'),
    debugTreatAsSupported: true,
  );

  Finder note(String part) => find.textContaining(part);
  const missing = "They aren't loaded here";

  testWidgets('a page that could not be made is there once it could, under '
      'another rule', (tester) async {
    await show(tester, preview('<h1>Tides</h1>'), worker: _LateWorker());
    expect(webViews.shown, isEmpty);
    expect(find.text('The source'), findsOneWidget);
    ProviderScope.containerOf(
      tester.element(find.byType(HtmlFilePreview)),
    ).read(_rule.notifier).set("img-src 'none'");
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(webViews.shown, hasLength(1));
    expect(find.text('The source'), findsNothing);
  });

  testWidgets('what an earlier try comes to is nothing to a page made since', (
    tester,
  ) async {
    final worker = _FirstHeldWorker();
    await show(tester, preview('<h1>Tides</h1>'), worker: worker);
    final rule = ProviderScope.containerOf(
      tester.element(find.byType(HtmlFilePreview)),
    ).read(_rule.notifier);
    Future<void> say(String? said) async {
      rule.set(said);
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
    }

    await say(null);
    await say('');
    expect(webViews.shown, hasLength(1));
    worker.first.completeError(StateError('not made'));
    await tester.pump();
    await tester.pump();
    expect(webViews.shown, hasLength(1));
    expect(find.text('The source'), findsNothing);
  });

  testWidgets("a page is not under the rule of another account's server, and "
      "waits for none", (
    tester,
  ) async {
    await show(tester, preview('<h1>Tides</h1>'));
    expect(webViews.shown, hasLength(1));
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HtmlFilePreview)),
    );
    // On the way there it only waits: no page, and nothing said of a server.
    switching = Completer();
    container.read(_server.notifier).set('quay');
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(webViews.shown, isEmpty);
    expect(find.text('The source'), findsNothing);
    expect(note("couldn't reach the server"), findsNothing);
    expect(waits.pages, 0);
    switching!.complete();
    switching = null;
    await tester.pump();
    container.read(_rule.notifier).set("img-src 'none'");
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(webViews.shown, isEmpty);
    expect(find.text('The source'), findsOneWidget);
    expect(note("couldn't reach the server"), findsNothing);
    expect(waits.pages, 0);

    container.read(_server.notifier).set('harbour');
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(webViews.shown, hasLength(1));
  });

  testWidgets('the page reaches the web view with the network blocked, also '
      'when its text is an address', (tester) async {
    for (final html in ['<h1>Tides</h1>', 'https://harbour.example/tides']) {
      await show(tester, preview(html));

      final view = webViews.shown.single;
      expect(view.page.document, htmlFilePage((html: html, serverRule: '')).document);
      expect(view.page.document, contains("default-src 'none'"));
      expect(view.widget.params.initialSettings!.blockNetworkLoads, isTrue);
      expect(
        view.widget.params.initialUserScripts!.map((script) => script.source),
        containsAll([
          contains(webEmbedBlockedNetworkScript),
          defaultTargetPlatform == TargetPlatform.android
              ? webEmbedBlockedLinksScriptForAndroid
              : webEmbedBlockedLinksScript,
        ]),
      );
      final navigate = view.widget.params.shouldOverrideUrlLoading!;
      for (final (url, policy) in [
        ('https://harbour.example/?told=1', NavigationActionPolicy.CANCEL),
        ('about:srcdoc', NavigationActionPolicy.ALLOW),
      ]) {
        expect(
          await navigate(
            InAppWebViewController.fromPlatform(platform: view.page),
            NavigationAction(
              request: URLRequest(url: WebUri(url)),
              isForMainFrame: false,
              hasGesture: false,
            ),
          ),
          policy,
        );
      }

      // Android's web view asks the app for the page alone, and is answered
      // with a header that lets it connect to nothing.
      check(view.page.headers).isNotNull()['Connection-Allowlist'].equals('()');
      for (final (url, isForMainFrame) in [
        (kWebEmbedBaseUrl, false),
        ('${kWebEmbedBaseUrl}tides.png', true),
        ('https://harbour.example/', true),
      ]) {
        check(
          because: url,
          await view.page.answerTo(
            WebUri(url),
            isForMainFrame: isForMainFrame,
          ),
        ).isNull();
      }

      // A window Android names no address for.
      await view.widget.params.onCreateWindow!(
        InAppWebViewController.fromPlatform(platform: view.page),
        CreateWindowAction(
          windowId: 1,
          request: URLRequest(),
          isForMainFrame: true,
        ),
      );
      final window = webViews.windows.removeLast();
      expect(window.params.initialSettings!.blockNetworkLoads, isTrue);
      await tester.pump(const Duration(seconds: 5));
    }
  });

  testWidgets('on Android each tapped link is asked for its address by a web '
      'view that takes its window, mail and web alike', (tester) async {
    await show(tester, preview('<h1>Tides</h1>'));
    final view = webViews.shown.single;
    for (final (id, underFinger) in [
      (7, 'harbour@example.test'),
      (8, 'https://harbour.example/tides'),
      (9, 'tel:not-allowed'),
    ]) {
      final taken = await view.widget.params.onCreateWindow!(
        InAppWebViewController.fromPlatform(platform: view.page),
        CreateWindowAction(
          windowId: id,
          request: URLRequest(url: WebUri(underFinger)),
          isForMainFrame: true,
        ),
      );
      // Not refused: that would leave the window pending.
      expect(taken, isTrue, reason: underFinger);
      expect(webViews.windows.removeLast().params.windowId, id);
      expect(webViews.windows, isEmpty);
    }
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('on an iPhone rules of the web view hold the network, and the '
      'page waits for them, as does the next one', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await show(
        tester,
        SingleChildScrollView(
          child: Column(
            children: [preview('<h1>Tides</h1>'), preview('<h1>Harbour</h1>')],
          ),
        ),
      );

      final view = webViews.shown.single;
      final params = view.widget.params;
      expect(
        params.initialSettings!.contentBlockers!.map((rule) => rule.toMap()),
        webViewHostRules(),
      );
      // With the web view, which reads the rules first; not after it.
      expect(
        params.initialData!.data,
        htmlFilePage((html: '<h1>Tides</h1>', serverRule: '')).document,
      );
      expect('${params.initialData!.baseUrl}', kWebEmbedBaseUrl);
      expect(view.page.document, isNull);

      void startLoading(_SurfaceState view) =>
          view.widget.params.onLoadStart!(
            InAppWebViewController.fromPlatform(platform: view.page),
            WebUri(kWebEmbedBaseUrl),
          );
      startLoading(view);
      await tester.pump();
      expect(webViews.shown, hasLength(2));
      startLoading(webViews.shown.last);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets("a page is made once the server's rule is known, and under it; "
      'until then its source stands there and says why', (tester) async {
    await show(tester, preview('<h1>Tides</h1>'));
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HtmlFilePreview)),
    );
    Future<void> say(String? rule) async {
      container.read(_rule.notifier).set(rule);
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
    }

    waits.unanswered = false;
    await say(null);
    expect(webViews.shown, isEmpty);
    expect(find.text('The source'), findsNothing);
    expect(note("couldn't reach the server"), findsNothing);
    waits.unanswered = true;
    await tester.pump();
    await tester.pump();
    expect(webViews.shown, isEmpty);
    expect(find.text('The source'), findsOneWidget);
    expect(note("couldn't reach the server"), findsOneWidget);
    expect(waits.pages, 1);

    await say("script-src 'none'");
    expect(find.text('The source'), findsNothing);
    expect(
      webViews.shown.single.page.document,
      contains('script-src &amp;#39;none&amp;#39;'),
    );
  });

  testWidgets('a page that never starts to load says so', (tester) async {
    const failed = 'Unable to load embedded content.';
    await show(tester, preview('<h1>Tides</h1>'));
    await tester.pump(const Duration(seconds: 31));
    expect(find.text(failed), findsOneWidget);

    await show(tester, preview('<h1>Harbour</h1>'));
    final view = webViews.shown.single;
    view.widget.params.onLoadStart!(
      InAppWebViewController.fromPlatform(platform: view.page),
      WebUri(kWebEmbedBaseUrl),
    );
    await tester.pump(const Duration(seconds: 31));
    expect(find.text(failed), findsNothing);
  });

  testWidgets('where scripts may run after the page\'s own, it is not drawn, '
      'and its source says why', (tester) async {
    webViews.scriptsFirst = false;
    await show(tester, preview('<h1>Tides</h1>'));
    expect(webViews.opened, 0);
    expect(find.text('The source'), findsOneWidget);
    expect(note('too old to show the page safely'), findsOneWidget);
    expect(find.text('Page'), findsNothing);
  });

  testWidgets('a page is drawn whatever becomes of the Tailscale rule, which an '
      'embed waits for', (tester) async {
    final read = holdEmbedsAsAtStart(fails: () => true);
    await show(tester, preview('<h1>Tides</h1>'));
    expect(webViews.shown.single.page.document, contains('Tides'));

    read();
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(webViews.shown, hasLength(1));
    expect(webViews.opened, 1);

    await show(
      tester,
      const WebContentFrame(
        source: '<h1>Tides</h1>',
        deferUntilExpanded: false,
        debugTreatAsSupported: true,
      ),
    );
    expect(webViews.shown, isEmpty);
    expect(find.text('Unable to load embedded content.'), findsOneWidget);

    // A page with a server of its own is drawn where that needs no rule, but not
    // when it may ask for any other host as well.
    for (final anySite in [false, true]) {
      await show(
        tester,
        WebContentFrame.held(
          key: ValueKey(anySite),
          document: '<h1>Tides</h1>',
          address: kWebEmbedBaseUrl,
          hosts: const ['https://chat.example.com'],
          anySite: anySite,
          onLink: (_) {},
          debugTreatAsSupported: true,
        ),
      );
      await tester.pump();
      expect(webViews.shown, hasLength(anySite ? 0 : 1));
    }
  });

  testWidgets('a page that may load from any site is without WebRTC on a server '
      'set to Always, and on others where a frame of it shows such a server', (
    tester,
  ) async {
    holdEmbedsAsAtStart()();
    for (final (host, script) in [
      ('ai.internal.lan', equals(webEmbedBlockedNetworkScript)),
      ('chat.example.com', contains('ancestorOrigins')),
    ]) {
      await show(
        tester,
        WebContentFrame.held(
          key: ValueKey(host),
          document: '<h1>Tides</h1>',
          address: kWebEmbedBaseUrl,
          hosts: ['https://$host'],
          anySite: true,
          onLink: (_) {},
          debugTreatAsSupported: true,
        ),
      );
      await tester.pump();
      final scripts =
          webViews.shown.single.widget.params.initialUserScripts!;
      expect([
        for (final one in scripts)
          if (one.source.contains('RTCPeerConnection')) one.source,
      ], [script]);
    }
  });

  testWidgets('the page ends when its source or another file is shown, and '
      'when the preview closes', (tester) async {
    await show(tester, preview('<h1>Tides</h1>'));
    final first = webViews.shown.single;
    expect(find.text('The source'), findsNothing);

    await tester.tap(find.text('Source'));
    await tester.pumpAndSettle();
    expect(webViews.shown, isEmpty);
    expect(find.text('The source'), findsOneWidget);

    await tester.tap(find.text('Page'));
    await tester.pump();
    await tester.pump();
    final again = webViews.shown.single;
    expect(again, isNot(first));
    await tester.pump();
    expect(again.page.document, first.page.document);
    expect(find.text('The source'), findsNothing);

    // The file changed, and is read again under the open preview.
    await show(tester, preview('<h1>Low water</h1>'));
    final changed = webViews.shown.single;
    expect(changed, isNot(again));
    expect(changed.page.document, contains('Low water'));

    await show(tester, const SizedBox());
    expect(webViews.shown, isEmpty);
  });

  testWidgets('a preview closed while its page is made opens no web view', (
    tester,
  ) async {
    final worker = _HeldWorker();
    await show(tester, preview('<h1>Tides</h1>'), worker: worker);
    expect(find.byType(AdaptiveProgressIndicator), findsOneWidget);
    await show(tester, const SizedBox(), worker: worker);
    worker.held.complete();
    await tester.pumpAndSettle();
    expect(webViews.opened, 0);
  });

  testWidgets('a file over the limit is its source, and says why', (
    tester,
  ) async {
    final long = '<p>${'a' * kHtmlFilePageMaxLength}';
    await show(tester, preview(long));
    expect(find.text('The source'), findsOneWidget);
    expect(note('too large to show as a page'), findsOneWidget);
    expect(find.text('Page'), findsNothing);
    expect(webViews.opened, 0);

    await show(tester, preview(long.substring(3)));
    expect(webViews.shown, hasLength(1));
    expect(note('too large'), findsNothing);
  });

  testWidgets('only a page that takes files from elsewhere says that they are '
      'missing, and only beside the page', (tester) async {
    await show(tester, preview('<a href="https://harbour.example/">Go</a>'));
    expect(note(missing), findsNothing);

    await show(
      tester,
      preview('<script src="https://cdn.example/chart.js"></script>'),
    );
    expect(note(missing), findsOneWidget);
    await tester.tap(find.text('Source'));
    await tester.pumpAndSettle();
    expect(note(missing), findsNothing);
  });
}

/// Fails once.
final class _LateWorker implements WorkerPort {
  var _failed = false;

  @override
  Future<R> run<Q, R>(WorkerCallback<Q, R> callback, Q message) async {
    if (_failed) return callback(message);
    _failed = true;
    throw StateError('not made');
  }
}

/// Holds the first answer back.
final class _FirstHeldWorker implements WorkerPort {
  final first = Completer<Never>();
  var _asked = false;

  @override
  Future<R> run<Q, R>(WorkerCallback<Q, R> callback, Q message) async {
    if (_asked) return callback(message);
    _asked = true;
    return first.future;
  }
}

final class _HeldWorker implements WorkerPort {
  final held = Completer<void>();

  @override
  Future<R> run<Q, R>(WorkerCallback<Q, R> callback, Q message) async {
    await held.future;
    return callback(message);
  }
}

final _server = NotifierProvider<_Server, String>(_Server.new);

class _Server extends Notifier<String> {
  @override
  String build() => 'harbour';
  void set(String id) => state = id;
}

final _rule = NotifierProvider<_Rule, String?>(_Rule.new);

class _Rule extends Notifier<String?> {
  @override
  String? build() => '';
  void set(String? rule) => state = rule;
}

class _NoConfig extends BackendConfigNotifier {
  @override
  Future<BackendConfig?> build() async => null;
}
