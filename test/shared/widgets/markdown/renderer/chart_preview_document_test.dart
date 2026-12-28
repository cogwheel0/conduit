import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/shared/widgets/held_web_view.dart';
import 'package:conduit/shared/widgets/web_content_embed.dart';
import 'package:conduit/shared/widgets/markdown/markdown_config.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../support/pages_of_height.dart';

void main() {
  test('preserves authored chart canvases in preview documents', () {
    const htmlContent = '''
<div class="charts">
  <canvas id="bar"></canvas>
  <canvas id="line"></canvas>
  <canvas id="pie"></canvas>
</div>
<script>
  new Chart(document.getElementById('bar'), {type: 'bar', data: {}});
  new Chart(document.getElementById('line'), {type: 'line', data: {}});
  new Chart(document.getElementById('pie'), {type: 'pie', data: {}});
</script>
''';

    final document = ChartJsDiagram.buildPreviewHtmlForTesting(
      htmlContent: htmlContent,
    );

    expect(document, contains('<canvas id="bar"></canvas>'));
    expect(document, contains('<canvas id="line"></canvas>'));
    expect(document, contains('<canvas id="pie"></canvas>'));
    expect(document, isNot(contains('<canvas id="chart-canvas"></canvas>')));
    expect(document, isNot(contains('Chart.defaults.color')));
    expect(document, isNot(contains('padding: 8px')));
    expect(
      document,
      isNot(contains("return _origGet(id) || _origGet('chart-canvas');")),
    );
  });

  test('the words for a failed chart cannot end its script', () {
    final document = ChartJsDiagram.buildPreviewHtmlForTesting(
      htmlContent: '<canvas id="tide"></canvas>',
      failure: "Entwurf d'essai </script>: {error}",
    );

    check(
      document,
    ).contains(r""""Entwurf d'essai <\/script>: {error}".split('{error}')""");
  });

  test("nothing a chart's own script says ends the page's", () {
    String page(String script) => ChartJsDiagram.buildPreviewHtmlForTesting(
      htmlContent: '<canvas id="tide"></canvas><script>$script</script>',
    );
    int closing(String document) => '</script>'.allMatches(document).length;
    final plain = closing(page('draw();'));
    for (final said in [r'"<\/script><b>"', '"<!--<script>"']) {
      final document = page('const said = $said; draw();');
      check(because: said, closing(document)).equals(plain);
      check(because: said, document)
        ..contains('draw();')
        ..not((it) => it.contains('<!--'));
    }
  });

  test('adds the fallback canvas when preview markup has none', () {
    const htmlContent = '''
<script>
  new Chart(document.getElementById('missing'), {type: 'bar', data: {}});
</script>
''';

    final document = ChartJsDiagram.buildPreviewHtmlForTesting(
      htmlContent: htmlContent,
    );

    expect(document, contains('<canvas id="chart-canvas"></canvas>'));
    expect(
      document,
      contains("return _origGet(id) || _origGet('chart-canvas');"),
    );
  });

  test('no text of the page is run as a script', () {
    final document = ChartJsDiagram.buildPreviewHtmlForTesting(
      htmlContent: '<script>new Chart(tide, {});</script>',
    );
    check(document)
      ..not((it) => it.contains('eval('))
      ..contains("document.createElement('script')");
  });

  test('a chart that fails says why where that can be known, and nothing else '
      'where it cannot', () {
    // As the web view runs an element's text: what the script itself throws, and
    // why one can't be read, reach the page only outside WebKit.
    const browser = r'''
const said = (runtime, webkit) => {
  const shown = [], hears = [];
  const window = {addEventListener: (_, run) => hears.push(run), removeEventListener() {}};
  const tell = (error) => hears.forEach((run) => run(webkit
    ? {error: null, message: 'Script error.'} : {error, message: `Uncaught ${error}`}));
  const document = {getElementById: () => null,
    createElement: () => ({style: {}}),
    body: {append(element) {
      document.currentScript = element;
      try { new Function('document', element.textContent)(document); }
      catch (error) { tell(error); }
      document.currentScript = null;
    }, appendChild: (p) => shown.push(p.textContent)}};
  new Function('window', 'document', 'console', runtime)(window, document, {error() {}});
  return shown;
};
''';
    List<Object?>? said(String chart, String failure) {
      final page = ChartJsDiagram.buildPreviewHtmlForTesting(
        htmlContent: '<canvas></canvas><script>$chart</script>',
        failure: failure,
      );
      final runtime = page.substring(
        page.lastIndexOf('<script>') + '<script>'.length,
        page.lastIndexOf('</script>'),
      );
      final ProcessResult run;
      try {
        run = Process.runSync('node', [
          '-e',
          '$browser\nconst runtime = ${jsonEncode(runtime)};'
              'console.log(JSON.stringify('
              '[said(runtime, true), said(runtime, false)]));',
        ], stdoutEncoding: utf8);
      } on ProcessException {
        // CI has node: missing there, the test must not go quiet.
        if (Platform.environment['CI'] == 'true') rethrow;
        markTestSkipped('node, which runs the page, is not on the PATH');
        return null;
      }
      check(because: '${run.stderr}', run.exitCode).equals(0);
      return (jsonDecode('${run.stdout}') as List).cast<List<Object?>>();
    }

    const english = "Couldn't draw this chart: {error}";
    const why = "Couldn't draw this chart: lampCounts is not defined";
    final thrown = said('lampCounts.map(String); // ours', english);
    if (thrown == null) return;
    check(thrown).deepEquals([
      [why],
      [why],
    ]);
    check(said('const lamps = 3;', english)!)
        .deepEquals([<Object?>[], <Object?>[]]);
    final unread = said('new Chart(', english)!;
    check(unread.first as List).deepEquals(["Couldn't draw this chart"]);
    check((unread.last as List).single as String)
      ..startsWith("Couldn't draw this chart: ")
      ..not((it) => it.contains('Script error'));
    check(said('new Chart(', '无法绘制此图表：{error}')!.first as List)
        .deepEquals(['无法绘制此图表']);
  });

  testWidgets(
    'a chart opens with the Chart.js it is drawn with, and all it asks '
    'for',
    (tester) async {
      const chart =
          '<script src="https://harbour.example/plugin.js"></script>'
          '<canvas id="tide"></canvas><script>new Chart(tide, {});</script>';
      await tester.runAsync(ChartJsDiagram.debugReady);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) =>
                    ConduitMarkdown.buildChartJsBlock(context, chart),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Preview'));
      for (var frame = 0; frame < 6; frame++) {
        await tester.runAsync(pumpEventQueue);
        await tester.pump(const Duration(milliseconds: 100));
      }
      final page = tester
          .widget<WebContentEmbed>(find.byType(WebContentEmbed))
          .source;
      final library = await tester.runAsync(
        () => rootBundle.loadString('assets/chartjs.min.js'),
      );
      final own = page.indexOf(library!);
      check(own).isGreaterOrEqual(0);
      check(page.indexOf('plugin.js')).isGreaterThan(own);
      check(page.lastIndexOf('new Chart(tide, {});')).isGreaterThan(own);
    },
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('a chart is drawn without a network (${platform.name})', (
      tester,
    ) async {
      final webViews = _installPages();
      debugDefaultTargetPlatformOverride = platform;
      try {
        await tester.runAsync(ChartJsDiagram.debugReady);
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(
              body: ChartJsDiagram(
                htmlContent: '<script>new Chart(tide, {});</script>',
                serverRule: "img-src 'none'",
                debugTreatAsSupported: true,
              ),
            ),
          ),
        );
        for (var frame = 0; frame < 6; frame++) {
          await tester.runAsync(pumpEventQueue);
          await tester.pump();
        }
        final params = tester
            .widget<InAppWebView>(find.byType(InAppWebView))
            .platform
            .params;
        check(params.initialSettings!.blockNetworkLoads).equals(true);
        final String page;
        if (platform == TargetPlatform.iOS) {
          check(params.initialSettings!.contentBlockers!).isNotEmpty();
          page = params.initialData!.data;
        } else {
          final answer = await params.shouldInterceptRequest!(
            webViews.pages.single,
            WebResourceRequest(
              url: WebUri.uri(webViews.pages.single.address!),
              isForMainFrame: true,
              headers: const {},
            ),
          );
          page = utf8.decode(answer!.data!);
        }
        check(page)
          ..contains("connect-src 'none'")
          ..contains('img-src &amp;#39;none&amp;#39;');
        await tester.pumpWidget(const SizedBox());
        await tester.pump(heldWebViewTurnLimit);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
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
