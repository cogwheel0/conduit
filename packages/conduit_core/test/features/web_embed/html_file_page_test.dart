import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_embed_policy.dart';
import 'package:test/test.dart';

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

  test('a file whose words are an address is no page of that site', () {
    const address = 'https://harbour.example/tides';
    final page = htmlFilePage(address).document;
    check(page).contains('srcdoc="$address"');
    check(page).contains("default-src 'none'");
    check(page).contains("connect-src 'none'");
    check(page).not((it) => it.contains(' src='));
    check(isRemoteWebEmbedSource(page)).isFalse();
  });

  test('a page without the network goes nowhere by itself', () {
    for (final (url, main, allowed) in [
      (kWebEmbedBaseUrl, true, true),
      (kWebEmbedBaseUrl, false, false),
      ('https://harbour.example/?told=1', false, false),
      ('https://harbour.example/?told=1', true, false),
      ('about:srcdoc', false, true),
    ]) {
      check(
        because: '$url, main: $main',
        webEmbedShouldAllowAutomaticNavigation(
          url,
          network: WebEmbedNetwork.blocked,
          isForMainFrame: main,
        ),
      ).equals(allowed);
    }
  });
}
