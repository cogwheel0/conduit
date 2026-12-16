import 'dart:convert';

import 'package:conduit_core/features/visualizations/visualization_arguments.dart';
import 'package:conduit_core/features/visualizations/visualization_dispatch.dart';
import 'package:conduit_core/features/visualizations/visualization_preview.dart';
import 'package:test/test.dart';

// Expected values are what Open WebUI 0.14.0's own `arguments.ts`,
// `safeCut.ts` and `dispatch.ts` return for the same input.
void main() {
  group('complete arguments', () {
    final wave = String.fromCharCode(0x1F30A);
    String args(Object? title, Object? html, [Object? libraries = _absent]) =>
        jsonEncode({
          'title': title,
          'html': html,
          if (!identical(libraries, _absent)) 'libraries': libraries,
        });
    final cases = <(String, String, ({String title, bool chartjs})?)>[
      ('plain', args('T', '<p>x</p>'), (title: 'T', chartjs: false)),
      (
        'Chart.js',
        args('T', '<p>x</p>', ['chartjs']),
        (title: 'T', chartjs: true),
      ),
      ('no libraries', args('T', '<p>x</p>', []), (title: 'T', chartjs: false)),
      (
        'null libraries',
        args('T', '<p>x</p>', null),
        (title: 'T', chartjs: false),
      ),
      ('two libraries', args('T', '<p>x</p>', ['chartjs', 'chartjs']), null),
      ('a library as text', args('T', '<p>x</p>', 'chartjs'), null),
      ('another library', args('T', '<p>x</p>', ['d3']), null),
      ('a blank title', args('   ', '<p>x</p>'), null),
      ('blank HTML', args('T', '  \n '), null),
      (
        '160 characters',
        args('a' * 160, 'h'),
        (title: 'a' * 160, chartjs: false),
      ),
      ('161 characters', args('a' * 161, 'h'), null),
      (
        '160 after trimming',
        args('  ${'a' * 160}  ', 'h'),
        (title: '  ${'a' * 160}  ', chartjs: false),
      ),
      ('160 emoji', args(wave * 160, 'h'), (title: wave * 160, chartjs: false)),
      ('161 emoji', args(wave * 161, 'h'), null),
      (
        'HTML at the limit',
        args('T', 'x' * kVisualizationMaxHtmlBytes),
        (title: 'T', chartjs: false),
      ),
      ('HTML past the limit', args('T', 'é' * 131073), null),
      ('a number for a title', args(7, 'h'), null),
      ('no title', jsonEncode({'html': 'h'}), null),
      ('an array', jsonEncode(['T', 'h']), null),
      ('not JSON', 'not json', null),
      ('nothing', '', null),
    ];
    for (final (name, input, expected) in cases) {
      test(name, () {
        final parsed = parseVisualizationArguments(input);
        expect(
          parsed == null
              ? null
              : (title: parsed.title, chartjs: parsed.chartjs),
          expected,
        );
      });
    }
  });

  group('streamed arguments', () {
    final cases = <(String, ({String? title, String html, bool malformed}))>[
      ('', (title: null, html: '', malformed: false)),
      ('{"title":"Tide', (title: 'Tide', html: '', malformed: false)),
      (
        r'{"title":"Tide heights","html":"<div class=\"chart',
        (title: 'Tide heights', html: '<div class="chart', malformed: false),
      ),
      (r'{"title": "A é \ud83c', (title: 'A é ', html: '', malformed: false)),
      (
        r'{"title": "A é 🌊 wave", "html": "<p>line\nnext',
        (title: 'A é 🌊 wave', html: '<p>line\nnext', malformed: false),
      ),
      (
        r'{"meta":{"a":[1,2,{"b":"c\"}"}]},"title":"T","html":"<b>',
        (title: 'T', html: '<b>', malformed: false),
      ),
      (
        '{"n": 12.5e3, "ok": true, "none": null, "title":"T","html":"<i>y</i>"}',
        (title: 'T', html: '<i>y</i>', malformed: false),
      ),
      ('{"x":tru,"title":"t"}', (title: null, html: '', malformed: false)),
      ('{"html":"<p>yy', (title: null, html: '<p>yy', malformed: false)),
      ('{"title":"a",}', (title: 'a', html: '', malformed: false)),
      ('{"title":"a","html":"b"} x', (title: 'a', html: '', malformed: true)),
      ('{"title":"A","title":"B"', (title: 'A', html: '', malformed: true)),
      ('["x"]', (title: null, html: '', malformed: true)),
      (' {"title":1', (title: null, html: '', malformed: true)),
      (r'{"title":"a\qb"}', (title: 'a', html: '', malformed: true)),
      (r'{"title":"\u12G4"}', (title: '', html: '', malformed: true)),
      ('{"title":"a\tb"}', (title: 'a', html: '', malformed: true)),
      ('{"title":"a" "html":"b"}', (title: 'a', html: '', malformed: true)),
      ('{"x":[1,2}],"title":"t"}', (title: null, html: '', malformed: true)),
      (
        '{"title":"T","html":"${'é' * 131073}',
        (title: 'T', html: '', malformed: true),
      ),
    ];
    for (final (input, expected) in cases) {
      test(input.length > 60 ? '${input.substring(0, 60)}…' : input, () {
        final decoded = VisualizationArgumentDecoder().update(input);
        expect(decoded, expected);
      });
    }

    test('read a character at a time, the text reads as it does whole', () {
      final text = jsonEncode({
        'title': 'Tide heights',
        'html': '<div class="chart-container"><canvas></canvas></div>',
        'libraries': ['chartjs'],
      });
      final streamed = VisualizationArgumentDecoder();
      for (var length = 0; length <= text.length; length++) {
        final prefix = text.substring(0, length);
        expect(
          streamed.update(prefix),
          VisualizationArgumentDecoder().update(prefix),
          reason: prefix,
        );
      }
    });

    test('text that does not extend the last is read from the start', () {
      final decoder = VisualizationArgumentDecoder()
        ..update('{"title":"Tide","html":"<p>a');
      expect(decoder.update('{"title":"Wave'), (
        title: 'Wave',
        html: '',
        malformed: false,
      ));
    });
  });

  group('the safe cut', () {
    final cases = <(String, String)>[
      ('<div class="a">x &am', '<div class="a">x '),
      ('<div class="a">x &amp; y</div><sty', '<div class="a">x &amp; y</div>'),
      (
        '<div class="a">x &amp; y</div><style>p{color:red}</st',
        '<div class="a">x &amp; y</div>',
      ),
      ('<!-- c --><p title="a>b">t</p', '<!-- c --><p title="a>b">t'),
      (
        '<!-- c --><p title="a>b">t</p><![CDATA[x]',
        '<!-- c --><p title="a>b">t</p>',
      ),
      (
        '<script>let a = "</div>"; </script ><p>af',
        '<script>let a = "</div>"; </script ><p>af',
      ),
      ('&#x4', ''),
      ('&#x41; &cop', '&#x41; '),
      ('&#x41; &copy &; <TITLE>T</TITLE>', '&#x41; &copy &; <TITLE>T</TITLE>'),
      ('<textarea><b></texta', ''),
      ('<textarea><b></textarea>done', '<textarea><b></textarea>done'),
      ('<p>a<br>b<SCRIPT type="x">1</scr', '<p>a<br>b'),
      ('<scriptx>no</scriptx>tail', '<scriptx>no</scriptx>tail'),
      ('plain text &', 'plain text '),
      ('plain text & more', 'plain text & more'),
      ('x < y <style>p{color:red}', 'x < y '),
      ("1 <'2 is less", "1 <'2 is less"),
      ('3<4 and 5 <', '3<4 and 5 '),
      ('<!-->a<!---', '<!-->a'),
      ('<!--->b', '<!--->b'),
      ('<!-- a --!>b<!-- c --', '<!-- a --!>b'),
    ];
    for (final (input, expected) in cases) {
      test(input, () => expect(visualizationPreviewHtml(input), expected));
    }
  });

  group('repairs before running', () {
    final cases = <(String, String)>[
      ('```html\n<p>x</p>\n```', '<p>x</p>'),
      ('```\n<p>x</p>\n```\n', '<p>x</p>'),
      (
        '<p>x</p><script>\n```js\nlet a = 1;\n```\n</script>',
        '<p>x</p><script>let a = 1;</script>',
      ),
      ('<p>```html</p>', '<p>```html</p>'),
      (
        '<script>```js\na()\n```</script>${'<script>' * 32000}',
        '<script>a()</script>${'<script>' * 32000}',
      ),
      (
        '<script>```js\na()\n```</script>${'<script ' * 32000}"',
        '<script>a()</script>${'<script ' * 32000}"',
      ),
      (
        '<script a="x><script>\n```js\nb()\n```\n</script>',
        '<script a="x><script>\n```js\nb()\n```\n</script>',
      ),
      (
        '<!-- <script a=" --><script>\n```js\nb()\n```\n</script>',
        '<!-- <script a=" --><script>b()</script>',
      ),
      (
        '<!-- open <script>\n```js\nb()\n```\n</script>',
        '<!-- open <script>\n```js\nb()\n```\n</script>',
      ),
      (
        '<div data-marker="<!--"></div><script>\n```js\nb()\n```\n</script>',
        '<div data-marker="<!--"></div><script>b()</script>',
      ),
      (
        '<!-- note --!><script>\n```js\nb()\n```\n</script>',
        '<!-- note --!><script>b()</script>',
      ),
      (
        '<style>p::after{content:"<script>"}</style>'
            '<script>\n```js\nb()\n```\n</script>',
        '<style>p::after{content:"<script>"}</style><script>b()</script>',
      ),
    ];
    for (final (input, expected) in cases) {
      test(
        input.length > 60 ? '${input.substring(0, 60)}…' : input,
        () => expect(repairVisualizationHtml(input), expected),
      );
    }
  });

  group('a Tool Search dispatcher', () {
    final params = jsonEncode({'title': 'Wave', 'html': '<p>x</p>'});
    Map<String, dynamic> dispatcher(String arguments, {String? status}) => {
      'type': 'function_call',
      'call_id': 'call_9',
      'tool_type': 'builtin',
      'tool_id': 'builtin:call_tool',
      'status': status ?? 'in_progress',
      'tool_targets': {
        'render_visualization': {
          'tool_id': 'builtin:render_visualization',
          'tool_type': 'builtin',
        },
        'other': {'tool_id': 'builtin:other', 'tool_type': 'builtin'},
      },
      'arguments': arguments,
    };

    test('shows each visualization of a batch under its member id', () {
      final batch = jsonEncode({
        'calls': [
          {'tool_name': 'render_visualization', 'params': params},
          {'tool_name': 'other', 'params': '{}'},
          {'tool_name': 'render_visualization', 'params': params},
        ],
      });
      expect(dispatchedVisualizations(dispatcher(batch)), [
        (
          id: 'call_9',
          name: 'render_visualization',
          arguments: params,
          status: 'in_progress',
        ),
        (
          id: 'call_9:2',
          name: 'render_visualization',
          arguments: params,
          status: 'in_progress',
        ),
      ]);
    });

    test('shows a member while its params still stream', () {
      final batch = jsonEncode({
        'calls': [
          {'tool_name': 'render_visualization', 'params': params},
        ],
      });
      final cut = batch.indexOf(r'\"html\"');
      expect(dispatchedVisualizations(dispatcher(batch.substring(0, cut))), [
        (
          id: 'call_9',
          name: 'render_visualization',
          arguments: '{"title":"Wave",',
          status: 'in_progress',
        ),
      ]);
    });

    test('a completed dispatcher shows its visualization still running', () {
      final single = jsonEncode({
        'tool_name': 'render_visualization',
        'params': params,
      });
      expect(
        dispatchedVisualizations(dispatcher(single, status: 'completed')),
        [
          (
            id: 'call_9',
            name: 'render_visualization',
            arguments: params,
            status: 'in_progress',
          ),
        ],
      );
    });

    test('any other call shows nothing of itself here', () {
      final single = jsonEncode({
        'tool_name': 'render_visualization',
        'params': params,
      });
      expect(
        dispatchedVisualizations({
          ...dispatcher(single),
          'tool_id': 'builtin:search_tools',
        }),
        isEmpty,
      );
      expect(
        dispatchedVisualizations({...dispatcher(single), 'tool_targets': null}),
        isEmpty,
      );
    });
  });
}

const Object _absent = Object();
