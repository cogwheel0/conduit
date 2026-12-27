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
