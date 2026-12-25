import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:test/test.dart';

import '../../support/composed_page.dart';

void main() {
  test('a file is HTML by its name or its type', () {
    for (final (name, type, html) in [
      ('tides.html', 'text/plain', true),
      ('TIDES.HTM', 'text/plain', true),
      ('tides', 'text/html; charset=utf-8', true),
      ('tides.html.txt', 'text/plain', false),
      ('pier.svg', 'image/svg+xml', false),
      ('notes.md', 'text/plain', false),
      ('html', 'text/plain', false),
    ]) {
      check(because: name, isHtmlFile(name: name, contentType: type))
          .equals(html);
    }
  });

  test('a page says that it loads other files only when it does', () {
    for (final (html, loads) in [
      ('<script src="https://cdn.example/chart.js"></script>', true),
      ("<SCRIPT defer src='//cdn.example/chart.js'></SCRIPT>", true),
      ('<script src=app.js></script>', true),
      ('<link rel="stylesheet" href="style.css">', true),
      ('<link href="https://fonts.example/a" rel="preload stylesheet">', true),
      ('<img alt="Pier" src="pier.png">', true),
      ('<img srcset="pier.png 2x">', true),
      ('<iframe src="https://map.example/"></iframe>', true),
      ('<video poster="pier.png"></video>', true),
      ('<style>body{background:url( "https://a.example/b.png")}</style>', true),
      ('<style>@import "https://a.example/b.css";</style>', true),
      ('<p style="background:url(//a.example/b.png)">', true),
      ('<script>fetch("https://a.example/tides")</script>', true),
      ('<script type="module">import x from "https://a.example/x"</script>',
          true),
      // Beside the file.
      ('<style>body{background:url(pier.png)}</style>', true),
      ('<style>@import "style.css";</style>', true),
      ("<style>@import url( 'style.css');</style>", true),
      ('<div style="background:url(pier.png)">', true),
      ('<script type="module">import "./chart.js"</script>', true),
      ('<script>import("./chart.js").then(draw)</script>', true),
      ('<script>fetch(`tides.json`)</script>', true),
      // A bracket in a value does not close the tag.
      ('<img alt="a > b" src="pier.png">', true),
      ("<p title='>'><img hidden src=pier.png>", true),
      ('<style>b{fill:url(#sea);background:url("data:,x")}</style>', false),
      ('<p>Write url(pier.png) and @import "x.css"</p>', false),
      ("<script>Array.from('tides'); say(\"from 'North'\")</script>", false),
      (r'<script>fetch(`${base}/tides`)</script>', false),
      ('<textarea><img src="pier.png"></textarea>', false),
      ('<img alt="src=pier.png">', false),
      ('<h1>Tides</h1><style>b{color:red}</style><script>f()</script>', false),
      ('<a href="https://harbour.example/">Harbour</a>', false),
      ('<link rel="canonical" href="https://harbour.example/">', false),
      ('<svg xmlns="http://www.w3.org/2000/svg"><use href="#a"/></svg>', false),
      ('<img src="data:image/png;base64,AAAA"><img src="">', false),
      ('<!-- <img src="pier.png"> --><p>Tides</p>', false),
      ('<script>const row = \'<img src="x.png">\';</script>', false),
      // Never closed.
      ('<!-- <img src="pier.png">', false),
      ('<script>let a = 1;', false),
      ('<img src="pier.png"', false),
    ]) {
      check(because: html, htmlFileLoadsOtherFiles(html)).equals(loads);
    }
  });

  test('a long text written to be slow is read in no time', () {
    const length = 1 << 20;
    // Read again from each place, one of these would outlast the test's time.
    for (final (start, unit) in [
      ('<img ', 'a'),
      ('<img ', 'a '),
      ('<img a', ' '),
      ('<img a="', "'"),
      ('', '<img '),
      ('', '<!--'),
      ('', '<style>'),
      ('<style>', 'url('),
      ('<style>@import', ' '),
      ('<script>fetch', ' '),
      ('<script type="module">', 'from '),
    ]) {
      final html = start + unit * (length ~/ unit.length);
      check(because: '$start$unit', htmlFileLoadsOtherFiles(html)).isFalse();
    }
  });

  test('a page runs its own script elements and handlers, and no other '
      'script', () {
    final page = ComposedPage(
      htmlFilePage(
        '<!doctype html><head><SCRIPT nonce="own">a()</SCRIPT></head>'
        '<!-- <script>no()</script> --><p title="<script>">'
        '<script type=module>b()</script><textarea><script></textarea>'
        '<svg><script>c()</script></svg>',
      ).document,
    );
    expect(page.sandbox, {'allow-scripts', 'allow-forms', 'allow-popups'});
    page.expectOnlyItsScripts();
    expect(
      page.frame,
      '<!doctype html><head><SCRIPT nonce="conduit" data-nonce="own">a()</SCRIPT>'
      '</head><!-- <script>no()</script> --><p title="<script>">'
      '<script nonce="conduit" type=module>b()</script>'
      '<textarea><script></textarea>'
      '<svg><script nonce="conduit">c()</script></svg>',
    );
  });

  test('a file whose words are an address is no page of that site', () {
    const address = 'https://harbour.example/tides';
    final page = htmlFilePage(address).document;
    check(page).contains('srcdoc="$address"');
    check(page).contains("default-src 'none'");
    check(page).contains("connect-src 'none'");
    check(page).not((it) => it.contains(' src='));
    check(isRemoteWebEmbedSource(page)).isFalse();
  });

  test('a tapped link scrolls in the page, asks for a window or does nothing, '
      'and never leaves the page', () {
    final fixture = File(
      'test/fixtures/web_embed/blocked_links.js',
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
    check(because: '${run.stderr}', run.exitCode).equals(0);
    check(jsonDecode('${run.stdout}') as Map<String, dynamic>).deepEquals({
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
      'script': 'run show("a b") conduit',
      'script in capitals': 'run go() conduit',
      // No link at all.
      'no link': 'left',
      'cancelled': '',
      'kept from the window': 'hash #end, scroll end',
      'kept, then cancelled': '',
    });
  });
}
