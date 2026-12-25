import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit/features/terminal/widgets/html_file_preview.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/web_content_embed.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/embed_rule.dart';

/// The web views on screen: a page runs as long as its own is mounted.
final class _WebViews extends InAppWebViewPlatform {
  final shown = <_SurfaceState>[];
  var opened = 0;

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) => _WebView(params, this);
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
  final page = _Page();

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
  _Page()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'file'),
      );

  String? document;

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

  setUp(() {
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
        overrides: [workerPortProvider.overrideWithValue(worker)],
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

  testWidgets('the page reaches the web view with the network blocked, also '
      'when its text is an address', (tester) async {
    for (final html in ['<h1>Tides</h1>', 'https://harbour.example/tides']) {
      await show(tester, preview(html));

      final view = webViews.shown.single;
      expect(view.page.document, htmlFilePage(html).document);
      expect(view.page.document, contains("default-src 'none'"));
      expect(view.widget.params.initialSettings!.blockNetworkLoads, isTrue);
      expect(
        view.widget.params.initialUserScripts!.map((script) => script.source),
        containsAll([webEmbedBlockedNetworkScript, webEmbedBlockedLinksScript]),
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
    }
  });

  test('a tapped link scrolls in the page, asks for a window or does nothing, '
      'and never leaves the page', () {
    final fixture = File(
      'packages/conduit_core/test/fixtures/web_embed/blocked_links.js',
    ).readAsStringSync();
    final ProcessResult run;
    try {
      run = Process.runSync('node', [
        '-e',
        'const linksScript = ${jsonEncode(webEmbedBlockedLinksScript)};\n$fixture',
      ]);
    } on ProcessException {
      // CI has node: missing there, the test must not go quiet.
      if (Platform.environment['CI'] == 'true') rethrow;
      markTestSkipped('node, which runs the page, is not on the PATH');
      return;
    }
    expect(run.exitCode, 0, reason: '${run.stderr}');
    expect(jsonDecode('${run.stdout}'), {
      'part': 'hash #end, scroll end',
      'anchor by name': 'hash #old, scroll old',
      'encoded': 'hash #caf%C3%A9, scroll café',
      'badly encoded': 'hash #%E0%A4%A',
      'top': 'hash #, scroll top',
      'no such part': 'hash #nowhere',
      'outside': 'open https://harbour.example/tides _blank',
      'two slashes': 'open https://harbour.example/tides _blank',
      'drawing': 'open https://harbour.example/svg _blank',
      'middle': 'open https://harbour.example/tides _blank',
      // Opens a menu, not the link.
      'right button': 'left',
      'beside': '',
      'empty': '',
      'download': '',
      'data': '',
      'blob': '',
      'about': '',
      // The page's own code, and no link at all.
      'script': 'left',
      'no link': 'left',
      'cancelled': '',
      'kept from the window': 'hash #end, scroll end',
      'kept, then cancelled': '',
    });
  });

  testWidgets('a page is drawn whatever becomes of the Tailscale rule, which an '
      'embed waits for', (tester) async {
    final read = holdEmbedsAsAtStart(fails: true);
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

final class _HeldWorker implements WorkerPort {
  final held = Completer<void>();

  @override
  Future<R> run<Q, R>(WorkerCallback<Q, R> callback, Q message) async {
    await held.future;
    return callback(message);
  }
}
