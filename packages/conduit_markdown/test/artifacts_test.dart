import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

Artifact page({String html = '', String css = '', String js = ''}) =>
    Artifact(ArtifactKind.html, artifactPage((html: html, css: css, js: js)));

Artifact svg(String code) => Artifact(ArtifactKind.svg, code);

void main() {
  // Open WebUI 0.13.4's `getContents` / `getCodeBlockContents`, case by case.
  final cases = <(String, String, List<Artifact>)>[
    (
      'an html block with the css and js after it make one page',
      '```html\n<p id="a">Tide</p>\n```\n'
          '```css\np { color: teal; }\n```\n'
          '```js\nconsole.log(1);\n```',
      [
        page(
          html: '<p id="a">Tide</p>',
          css: 'p { color: teal; }',
          js: 'console.log(1);',
        ),
      ],
    ),
    (
      'css and js before any html start an empty page the html then skips',
      '```css\nb { }\n```\n```html\n<b>x</b>\n```',
      [page(css: 'b { }'), page(html: '<b>x</b>')],
    ),
    (
      'each html block starts a page; later css and javascript join the newest',
      '```html\n<i>one</i>\n```\n```html\n<i>two</i>\n```\n'
          '```javascript\nrun();\n```\n```css\ni { }\n```',
      [
        page(html: '<i>one</i>'),
        page(html: '<i>two</i>', css: 'i { }', js: 'run();'),
      ],
    ),
    (
      'language names are matched without case',
      '```HTML\n<u>u</u>\n```',
      [page(html: '<u>u</u>')],
    ),
    (
      'a block still being written is not a page yet',
      '```html\n<p>done</p>\n```\nThen:\n```html\n<p>half',
      [page(html: '<p>done</p>')],
    ),
    (
      'code inside reasoning is never a page',
      '<details type="reasoning" done="true">\n<summary>Thought</summary>\n'
          '```html\n<p>draft</p>\n```\n</details>\n```svg\n<svg></svg>\n```',
      [svg('<svg></svg>\n')],
    ),
    (
      'svg and xml holding svg are pictures when there is no page',
      '```svg\n<svg id="s"/>\n```\n```xml\n<svg id="x"/>\n```\n'
          '```xml\n<note/>\n```',
      [svg('<svg id="s"/>\n'), svg('<svg id="x"/>\n')],
    ),
    (
      'an svg beside a page is left out',
      '```html\n<p>p</p>\n```\n```svg\n<svg/>\n```',
      [page(html: '<p>p</p>')],
    ),
    (
      'with no fenced block, html, style and script elements in the text count',
      'Here: <html><p>in</p></html> and <style>p{}</style><script>go()</script>',
      [page(html: '<p>in</p>', css: 'p{}', js: 'go()')],
    ),
    (
      'a section in the code is as the model wrote it',
      '```html\n&#0060;details&gt;a&#0060;/details&gt;\n```',
      [page(html: '<details>a</details>')],
    ),
    ('other code makes nothing', '```python\nprint(1)\n```', []),
    ('an empty answer makes nothing', '   ', []),
  ];

  for (final (name, content, expected) in cases) {
    test(name, () => expect(answerArtifacts(content), expected));
  }

  group("a plugin's drawing", () {
    const drawing = '@@@VIZ-START\n<style>p { color: teal }</style>\n<p>Tide</p>\n'
        '<script>draw();</script>\n@@@VIZ-END';
    final pages = [page(html: '<b>High</b>')];

    for (final (name, answer, end) in [
      ('alone', 'So:\n\n$drawing\n\nDone.', <Artifact>[]),
      ('before a page', '$drawing\n\n```html\n<b>High</b>\n```\nDone.', pages),
      ('behind a page', '```html\n<b>High</b>\n```\n\n$drawing\n', pages),
      (
        'with a page in the text',
        '<html><b>High</b></html>\n\n$drawing\n',
        pages,
      ),
      (
        'left unfinished',
        'So:\n\n${drawing.substring(0, drawing.length - 4)}',
        <Artifact>[],
      ),
    ]) {
      test('$name is no page, nor while it is written', () {
        var was = const <Artifact>[];
        for (var at = 0; at <= answer.length; at++) {
          final now = answerArtifacts(answer.substring(0, at));
          expect(now, anyOf([equals(was), equals(end)]), reason: 'after $at');
          was = now;
        }
        expect(was, end);
      });
    }

    test('as an example in code is code', () {
      expect(answerArtifacts('```html\n$drawing\n```'), [page(html: drawing)]);
    });
  });

  test('a page puts the css in the head and the js after the html', () {
    final doc = artifactPage((html: '<p>H</p>', css: 'p{}', js: 'go()'));
    final css = doc.indexOf('p{}');
    final html = doc.indexOf('<p>H</p>');
    final js = doc.indexOf('go()');
    expect(doc.indexOf('</head>'), greaterThan(css));
    expect(html, greaterThan(doc.indexOf('<body>')));
    expect(js, greaterThan(html));
  });
}
