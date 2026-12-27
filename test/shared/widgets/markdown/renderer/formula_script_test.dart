import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// The page formulas are drawn in, as far as its scripts go: it is served
/// the app's own files, and writes down what it asks for.
const _page = r'''
const fs = require('fs'), path = require('path'), vm = require('vm');
const [root, core, formulas] = JSON.parse(process.argv[1]);
process.on('unhandledRejection', () => {});
const ready = [], asked = [];
const page = {
  setTimeout, clearTimeout, URL,
  console: { log() {}, warn() {}, error() {} },
  addEventListener() {}, navigator: { userAgent: '', appVersion: '', platform: '' },
  HTMLScriptElement: class {},
  location: new URL('http://localhost/packages/flutter_tex/core/flutter_tex.html'),
  XMLHttpRequest: class {
    open(_, url) { this.url = new URL(url, page.location).pathname; }
    send() {
      asked.push(this.url);
      const file = path.join(root, this.url);
      this.status = fs.existsSync(file) ? 200 : 404;
      this.responseText = this.status === 200 ? fs.readFileSync(file, 'utf8') : '';
    }
  },
};
const node = () => ({ style: {}, setAttribute() {}, appendChild() {} });
page.document = {
  currentScript: Object.assign(new page.HTMLScriptElement(), { src: 'http://localhost/mathjax_core.js', getAttribute: () => null }),
  querySelector: () => null, querySelectorAll: () => [], getElementsByTagName: () => [],
  createElement: node, head: node(), body: node(), readyState: 'loading',
  addEventListener(name, call) { if (name === 'DOMContentLoaded') ready.push(call); },
};
page.window = page.self = page;
vm.createContext(page);
vm.runInContext(fs.readFileSync(path.join(root, 'assets/flutter_tex.js'), 'utf8'), page);
vm.runInContext(fs.readFileSync(path.join(core, 'flutter_tex.js'), 'utf8'), page);
vm.runInContext(fs.readFileSync(path.join(core, 'mathjax_core.js'), 'utf8'), page);
ready.forEach((call) => call());
const drawn = formulas.map((tex) => {
  page.tex = tex;
  const before = asked.length;
  const svg = vm.runInContext("MathJax.flutterTeXLiteDOM.math2SVG(tex, 'teX')", page, { timeout: 10000 });
  return { svg, asked: asked.slice(before) };
});
process.stdout.write(JSON.stringify(drawn), () => process.exit(0));
''';

typedef _Drawn = ({String svg, List<String> asked});

/// What the page answers for each of [formulas], drawn one after the other.
List<_Drawn>? _draw(List<String> formulas) {
  final packages = jsonDecode(
    File('.dart_tool/package_config.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final tex = (packages['packages'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((package) => package['name'] == 'flutter_tex');
  final core = Directory.fromUri(Uri.parse('${tex['rootUri']}/lib/core/')).path;
  final ProcessResult run;
  try {
    run = Process.runSync('node', [
      '-e',
      _page,
      jsonEncode([Directory.current.path, core, formulas]),
    ], stdoutEncoding: utf8);
  } on ProcessException {
    // CI has node: missing there, the test must not go quiet.
    if (Platform.environment['CI'] == 'true') rethrow;
    markTestSkipped('node, which runs the page, is not on the PATH');
    return null;
  }
  expect(run.exitCode, 0, reason: '${run.stderr}');
  return [
    for (final drawn in (jsonDecode('${run.stdout}') as List).cast<Map>())
      (svg: '${drawn['svg']}', asked: [...drawn['asked'] as List]),
  ];
}

String _part(String name) => '/assets/mathjax_font/$name.js';

void main() {
  test('letters of a font part are drawn, each part read once and only when '
      'one is needed', () {
    const parts = {
      r'x^2 + \frac{\alpha}{\sqrt{y}} \le \infty': <String>[],
      r'\mathbb{R}': ['double-struck'],
      r'\ell': ['script'],
      r'\mathcal{L}': ['calligraphic'],
      r'\mathfrak{g}': ['fraktur'],
      r'\checkmark': ['shapes'],
      r'\mathtt{x}': ['monospace'],
      r'\mathsf{x}': ['sans-serif'],
      r'\triangleq': ['math'],
      r'\Lsh': ['arrows'],
      // Every part it needs is there by now.
      r'\mathbb{C} \ell \mathfrak{h} \checkmark': <String>[],
    };
    final drawn = _draw([...parts.keys]);
    if (drawn == null) return;
    for (final (index, MapEntry(key: tex, value: asked))
        in parts.entries.indexed) {
      expect(drawn[index].asked, asked.map(_part), reason: tex);
      expect(drawn[index].svg, startsWith('<svg'), reason: tex);
      expect(drawn[index].svg, isNot(contains('merror')), reason: tex);
      // Its own shapes, not letters of whatever font there is.
      expect(drawn[index].svg, isNot(contains('<text')), reason: tex);
    }
  });

  test('a letter of a part the app does not ship is written as text, and '
      'nothing is asked for', () {
    const letters = {
      r'\text{Größe}': 'ö',
      r'\text{\textit{ö}}': 'ö',
      r'\text{вес}': 'в',
      r'\digamma': 'ϝ',
      '中': '中',
    };
    final drawn = _draw([...letters.keys]);
    if (drawn == null) return;
    for (final (index, letter) in letters.values.indexed) {
      expect(drawn[index].svg, matches(RegExp('<text[^>]*>[^<]*$letter')));
      expect(drawn[index].asked, isEmpty);
    }
  });

  test('colours, and what else KaTeX draws, are drawn', () {
    const formulas = {
      r'\color{red}{\text{✖ DANGER}}': 'fill="red"',
      r'\textcolor{orange}{\text{WAIT}}': 'fill="orange"',
      r'\color{#1fab54}x': 'fill="#1fab54"',
      // As written, on a dark page too.
      r'\color{black}{x}': 'fill="black"',
      r'\redD{x}': 'fill="#e84d39"',
      r'\colorbox{yellow}{$x$}': 'fill="yellow"',
      r'\boldsymbol{\alpha}': 'NCM-BI-1D736',
      r'\cancel{x}': 'menclose',
      r'\bra{x}\ket{y}': 'data-mml-node="mo"',
      r'\ce{H2O}': 'data-mml-node="msub"',
      r'\begin{CD}A @>a>> B\end{CD}': 'mtable',
      r'x \coloneqq y': 'data-mml-node="mo"',
      r'\bm{x}\in\R': 'data-c="211D"',
      r'\argmax_x f': 'data-mml-node="mo"',
      r'\verb|a_b|': 'mtext',
      r'\text{stra\ss e}': 'ß',
    };
    final drawn = _draw([...formulas.keys]);
    if (drawn == null) return;
    for (final (index, MapEntry(key: tex, value: part))
        in formulas.entries.indexed) {
      expect(drawn[index].svg, isNot(contains('merror')), reason: tex);
      expect(drawn[index].svg, contains(part), reason: tex);
    }
  });

  test('what a formula defines holds for it alone', () {
    const alone = [r'\alpha', r'\color{red}x', r'x \label{a}', r'a := b'];
    final drawn = _draw([
      ...alone,
      r'\renewcommand{\alpha}{y}\alpha',
      r'\definecolor{red}{rgb}{0,0,1}\color{red}x',
      r'\gdef\foo{x}\foo',
      r'\newcommand{\R}{r}\R',
      r'\mathtoolsset{centercolon=true}a := b',
      r'\Newextarrow{\xfoo}{5,10}{0x21AA}\xfoo{a}',
      ...alone,
      r'\foo',
      r'\xfoo{a}',
    ]);
    if (drawn == null) return;
    String shapes(int index) =>
        drawn[index].svg.replaceAll(RegExp(r'MJX-\d+-'), '');
    expect(shapes(4), isNot(shapes(0)));
    expect(shapes(5), contains('fill="#0000ff"'));
    expect(shapes(6), isNot(contains('merror')));
    expect(shapes(7), isNot(contains('merror')));
    expect(shapes(9), isNot(contains('merror')));
    for (final (index, tex) in alone.indexed) {
      expect(shapes(10 + index), shapes(index), reason: tex);
      expect(shapes(index), isNot(contains('merror')), reason: tex);
    }
    expect(shapes(14), contains('merror'));
    expect(shapes(15), contains('merror'));
  });

  test('providecommand defines a name that is free, and leaves one that is '
      'not', () {
    const same = {
      // The app's own, MathJax's, a delimiter, and the formula's.
      r'\providecommand{\R}{r}\R': r'\R',
      r'\providecommand\alpha{r}\alpha': r'\alpha',
      r'\providecommand{\frac}[2][z]{#1#2}\frac{a}{b}': r'\frac{a}{b}',
      r'\providecommand{\langle}{r}\langle': r'\langle',
      r'\newcommand{\foo}{y}\providecommand{\foo}{r}\foo': 'y',
      r'\providecommand{\foo}{y}\providecommand{\foo}{r}\foo': 'y',
      // Free, also after a formula that defined it.
      r'\providecommand{\foo}{r}\foo': 'r',
      r'\providecommand{\foo}[2][z]{#1#2}\foo{b}\foo[a]{b}': 'zbab',
    };
    final drawn = _draw([...same.keys, ...same.values]);
    if (drawn == null) return;
    Iterable<String?> letters(int index) =>
        RegExp('data-c="([^"]*)"')
            .allMatches(drawn[index].svg)
            .map((letter) => letter[1]);
    for (final (index, tex) in same.keys.indexed) {
      expect(drawn[index].svg, isNot(contains('merror')), reason: tex);
      expect(letters(index), isNotEmpty, reason: tex);
      expect(letters(index), letters(same.length + index), reason: tex);
    }
  });

  test('no picture holds a link, an address or a style of the formula', () {
    const formulas = [
      r'\href{https://a.test}{x}',
      r'\url{https://a.test}',
      r'\includegraphics{https://a.test/a.png}',
      r'\require{html}\href{https://a.test}{x}',
      r'\style{background:url(https://a.test)}{x}',
      r'\htmlStyle{background:url(https://a.test)}{x}',
      r'\class{a}{x}',
      r'\unicode[url(https://a.test)]{x41}',
      r'\bbox[url(https://a.test)]{x}',
      r'\color{url(https://a.test)}{x}',
      r'\colorbox{url(https://a.test)}{x}',
      r'\fcolorbox{url(https://a.test)}{red}{x}',
      r'\definecolor{q}{named}{url(https://a.test)}\color{q}x',
      r'\mmlToken{mi}[href="https://a.test"]{x}',
      r'\mmlToken{mi}[style="background:url(https://a.test)"]{x}',
      r'\mmlToken{mi}[mathcolor="url(https://a.test)"]{x}',
      r'\mmlToken{mglyph}[src="https://a.test/a.png"]{x}',
      r'\mmlToken{mi}[fontfamily="url(https://a.test)"]{中}',
    ];
    final drawn = _draw(formulas);
    if (drawn == null) return;
    for (final (index, tex) in formulas.indexed) {
      final (:svg, :asked) = drawn[index];
      expect(svg, anyOf(isEmpty, contains('merror')), reason: tex);
      expect(asked, isEmpty, reason: tex);
    }
  });

  test('a command that calls itself ends, and the next formula is drawn', () {
    const formulas = [
      r'\newcommand{\a}{\a\a}\a',
      r'\def\b#1{\b{#1#1}}\b{x}',
      r'\newenvironment{e}{\begin{e}}{\end{e}}\begin{e}x\end{e}',
      r'\def\d{\frac{\d}{x}}\d',
      r'\def\d{\text{$\d$}}\d',
    ];
    // The page gives up on one after ten seconds, and the test with it.
    final drawn = _draw([...formulas, r'\frac{x}{y}']);
    if (drawn == null) return;
    for (final (index, tex) in formulas.indexed) {
      expect(drawn[index].svg, anyOf(isEmpty, contains('merror')), reason: tex);
    }
    expect(drawn.last.svg, startsWith('<svg'));
    expect(drawn.last.svg, isNot(contains('merror')));
  });

  test('a formula is one picture of a size of its own, a table\'s lines with '
      'their look', () {
    const formulas = {
      // The middle of a tall bracket, a brace and a long arrow.
      r'\left(\begin{matrix}1\\2\\3\\4\\5\\6\end{matrix}\right)': 'clip-path="',
      r'\overbrace{x+y+z+w}^{n}': 'clip-path="',
      r'A \xrightarrow{abcdef} B': 'clip-path="',
      r'x = y \tag{7}': 'ex" viewBox="0 ',
      // Its source goes into the picture's attributes as it is.
      r'x \tag{<svg a}': 'ex" viewBox="0 ',
      r'\begin{align}x &= y \tag{1}\\ z &= w \tag{2}\end{align}':
          'ex" viewBox="0 ',
      r'\left(\begin{matrix}1\\2\\3\\4\\5\end{matrix}\right) \tag{1}':
          'clip-path="',
      r'\begin{array}{|c|c|}\hline a & b\\ \hline c & d\\ \hline\end{array}':
          '<rect data-frame="true" class="mjx-solid" fill="none" '
          'stroke-width="70"',
      r'\begin{array}{c:c}a & b\end{array}': 'stroke-dasharray="140"',
    };
    final drawn = _draw([...formulas.keys]);
    if (drawn == null) return;
    for (final (index, MapEntry(key: tex, value: part))
        in formulas.entries.indexed) {
      final svg = drawn[index].svg;
      expect(svg, contains(part), reason: tex);
      expect('<svg'.allMatches(svg), hasLength(1), reason: tex);
      expect('</svg>'.allMatches(svg), hasLength(1), reason: tex);
      expect(svg, isNot(contains('width="100%"')), reason: tex);
    }
  });

  test('the font parts are the pinned ones, and all of them ship', () {
    final folder = Directory('assets/mathjax_font');
    final readme = File('${folder.path}/README.md').readAsStringSync();
    final pinned = {
      for (final row in RegExp(
        r'^- `(.+\.js)`: `(.{64})`$',
        multiLine: true,
      ).allMatches(readme))
        row[1]!: row[2]!,
    };
    final files = {
      for (final file in folder.listSync().whereType<File>())
        if (file.path.endsWith('.js'))
          file.uri.pathSegments.last:
              '${sha256.convert(file.readAsBytesSync())}',
    };
    expect(files, isNotEmpty);
    expect(files, pinned);
    final script = File('assets/flutter_tex.js').readAsStringSync();
    final pubspec = File('pubspec.yaml').readAsStringSync();
    for (final name in files.keys) {
      expect(script, contains("'${name.replaceAll('.js', '')}'"));
      expect(pubspec, contains('- assets/mathjax_font/$name\n'));
    }
  });
}
