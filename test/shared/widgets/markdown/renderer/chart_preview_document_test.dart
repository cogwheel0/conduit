import 'package:checks/checks.dart';
import 'package:conduit/shared/widgets/markdown/markdown_config.dart';
import 'package:flutter_test/flutter_test.dart';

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

  test('a chart\'s page begins with its doctype, then the server\'s rule, then '
      'what the answer has', () {
    for (final content in [
      '<canvas id="tide"></canvas>',
      '<html><head><title>Tides</title></head><body><canvas id="tide"></canvas></body></html>',
      '<!doctype html><html><body><canvas id="tide"></canvas></body></html>',
    ]) {
      for (final rule in ['', "img-src 'none'"]) {
        final document = ChartJsDiagram.buildPreviewHtmlForTesting(
          htmlContent: content,
          serverRule: rule,
        );
        final tag = rule.isEmpty
            ? ''
            : '<meta http-equiv="Content-Security-Policy" '
                  'content="img-src &#39;none&#39;">';
        check(because: '$content, $rule', document)
          ..startsWith('<!DOCTYPE html>\n$tag<')
          ..contains('<canvas id="tide">');
      }
    }
  });

  test('the words for a failed chart cannot end its script', () {
    final document = ChartJsDiagram.buildPreviewHtmlForTesting(
      htmlContent: '<canvas id="tide"></canvas>',
      failure: "Entwurf d'essai </script>: {error}",
    );

    check(document)
        .contains(r""""Entwurf d'essai <\/script>: {error}".split('{error}')""");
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
}
