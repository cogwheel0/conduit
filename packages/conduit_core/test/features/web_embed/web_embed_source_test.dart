import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:test/test.dart';

import '../../support/run_node.dart';

void main() {
  group('isRemoteWebEmbedSource', () {
    test('recognizes http, https and protocol-relative URLs', () {
      for (final source in [
        'http://host/page',
        'https://host/page',
        '//host/page',
        '  https://host/page',
        '\n//host/page  ',
      ]) {
        check(because: source, isRemoteWebEmbedSource(source)).isTrue();
      }
    });

    test('treats anything else as inline HTML', () {
      for (final source in ['<p>hi</p>', 'ftp://host', 'host/page', '']) {
        check(because: source, isRemoteWebEmbedSource(source)).isFalse();
      }
    });
  });

  group('resolveRemoteWebEmbedUri', () {
    test('resolves // to https', () {
      check(resolveRemoteWebEmbedUri('//host/page?x=1').toString())
          .equals('https://host/page?x=1');
    });

    test('ignores surrounding whitespace, as the remote check does', () {
      check(resolveRemoteWebEmbedUri('  //host/page').toString())
          .equals('https://host/page');
      check(resolveRemoteWebEmbedUri('  https://host/page \n').toString())
          .equals('https://host/page');
    });

    test('keeps http and https as given', () {
      check(resolveRemoteWebEmbedUri('http://host:8080/a').toString())
          .equals('http://host:8080/a');
    });

    test('is null for inline HTML', () {
      check(resolveRemoteWebEmbedUri('<p>hi</p>')).isNull();
    });

    test('is null when no host is named', () {
      check(resolveRemoteWebEmbedUri('https://')).isNull();
      check(resolveRemoteWebEmbedUri('//')).isNull();
      check(resolveRemoteWebEmbedUri('http:///page')).isNull();
    });
  });

  group('webEmbedPage', () {
    const policy = 'http-equiv="Content-Security-Policy"';

    test('allowing the network, a page carries no policy', () {
      for (final source in [
        '<p>Tide board</p>',
        'https://example.com/cam',
        'http://example.com/cam',
      ]) {
        final page = webEmbedPage(source, network: WebEmbedNetwork.allowed)!;
        check(because: source, page).not((it) => it.contains(policy));
        check(
          because: source,
          page,
        ).contains('sandbox="allow-scripts allow-forms allow-popups"');
      }
    });

    test('blocking it, inline HTML may fetch nothing', () {
      final page = webEmbedPage(
        '<p>Tide board</p>',
        network: WebEmbedNetwork.blocked,
      )!;
      check(page)
        ..contains(policy)
        ..contains("default-src 'none'")
        ..contains("connect-src 'none'")
        ..contains('&lt;p&gt;Tide board&lt;/p&gt;"');
    });

    test('blocking it, a web page frames only its own origin', () {
      final page = webEmbedPage(
        '//example.com:8443/cam?view=pier',
        network: WebEmbedNetwork.blocked,
      )!;
      check(page)
        ..contains('frame-src https://example.com:8443;')
        ..contains('src="https://example.com:8443/cam?view=pier"');
      final plain = webEmbedPage(
        'http://example.com:8443/cam?view=pier',
        network: WebEmbedNetwork.blocked,
      )!;
      check(because: 'an http page differs only in its address', plain).equals(
        page.replaceAll('https://example.com:8443', 'http://example.com:8443'),
      );
    });

    test('inline HTML is given its arguments, unable to close the script', () {
      final page = webEmbedPage(
        '<html><head></head><body></body></html>',
        argsText: '{"note":"</script><b>"}',
        network: WebEmbedNetwork.allowed,
      )!;
      check(page)
        ..contains('window.args = ')
        ..not((it) => it.contains('</script><b>'));
    });

    test('an address that names no page has none', () {
      for (final source in ['https://', '//', 'http:///page']) {
        check(
          because: source,
          webEmbedPage(source, network: WebEmbedNetwork.allowed),
        ).isNull();
      }
    });
  });

  group('an inline page stands on a ground its text shows on', () {
    String scriptOf(String page, String word) =>
        RegExp(r'<script nonce="conduit">(.*?)</script>', dotAll: true)
            .allMatches(page)
            .map((match) => match[1]!)
            .singleWhere((script) => script.contains(word));
    String page({bool? dark}) => webEmbedPage(
      '<p>Tide board</p>',
      network: WebEmbedNetwork.allowed,
      dark: dark,
    )!;

    test("the app's own, unless some of it is lost there and the other is "
        'better', () {
      // The darkest and the lightest of the text.
      const texts = {
        'dark': (34, 34),
        'light': (238, 238),
        'grey': (136, 136),
        'black and grey': (0, 153),
        'black and white': (0, 255),
        'on cards alone': (255, 0),
        'nothing told': (null, null),
      };
      final did = runNode('''
const run = (script, darkest, lightest, turns) => {
  const style = {background: ''}, frame = {style, contentWindow: {}}, hears = [];
  const window = {addEventListener: (_, hear) => hears.push(hear)};
  new Function('window', 'document', 'matchMedia', script)(
    window, {getElementById: () => frame}, () => ({matches: false}));
  for (const hear of hears) hear({source: frame.contentWindow,
    data: {type: 'conduit-embed-text', darkest, lightest}});
  if (turns !== undefined) window.$kWebEmbedDarkFunction(turns);
  return style.background;
};
const texts = ${jsonEncode({
        for (final MapEntry(:key, value: (dark, light)) in texts.entries) key: [dark, light],
      })};
const dark = ${jsonEncode(scriptOf(page(dark: true), 'const ground'))};
const light = ${jsonEncode(scriptOf(page(dark: false), 'const ground'))};
console.log(JSON.stringify(Object.fromEntries(Object.entries(texts).map(
  ([name, text]) => [name, [run(dark, ...text), run(light, ...text),
    run(light, ...text, true)]]))));
''');
      if (did == null) return;
      check(did as Map<String, dynamic>).deepEquals({
        // In a dark app, in a light one, and in one that turned dark.
        'dark': ['#fff', '', '#fff'],
        'light': ['', '#121212', ''],
        'grey': ['', '', ''],
        'black and grey': ['#fff', '', '#fff'],
        'black and white': ['', '', ''],
        'on cards alone': ['', '', ''],
        'nothing told': ['', '', ''],
      });
    });

    test('its text is what is seen on that ground; on cards alone it asks for '
        'none, and without any it is the colour of the body', () {
      final inner = _attributeText(
        RegExp('srcdoc="([^"]*)"').firstMatch(page())![1]!,
      );
      final did = runNode('''
const run = (texts, draws = []) => {
  const told = [], hears = {}, colours = {black: [0, 255], grey: [153, 255],
    white: [255, 255], none: [0, 0], faint: [0, 13], half: [0, 90]};
  const plain = {backgroundColor: 'none', backgroundImage: 'none', opacity: '1',
    visibility: 'visible', color: 'black', fill: 'black'};
  const body = {style: plain};
  const element = ({shown = true, svg, within, ...style}) => ({
    style: {...plain, ...style}, ownerSVGElement: svg,
    parentElement: within ? element(within) : body,
    getClientRects: () => shown ? [1] : []});
  const nodes = texts.map(({text = 'Tide', ...on}) =>
    ({data: text, parentElement: element(on)}));
  let paint, at = -1;
  const document = {currentScript: {remove() {}}, body,
    createElement: () => ({getContext: () => ({clearRect() {}, fillRect() {},
      set fillStyle(colour) { paint = colours[colour]; },
      getImageData: () => ({data: [paint[0], paint[0], paint[0], paint[1]]})})}),
    querySelectorAll: () => draws.map(element),
    createTreeWalker: () => ({nextNode: () => nodes[++at],
      get currentNode() { return nodes[at]; }})};
  new Function('document', 'parent', 'addEventListener', 'matchMedia',
    'getComputedStyle', ${jsonEncode(scriptOf(inner, 'conduit-embed-text'))})(
    document, {postMessage: ({darkest, lightest}) => told.push(
      [darkest, lightest].map(Math.round))},
    (type, hear) => { hears[type] = hear; }, () => ({addEventListener() {}}),
    (element) => element.style);
  hears.load();
  return told.at(-1);
};
console.log(JSON.stringify([
  run([]),
  run([{color: 'white'}]),
  run([{}, {color: 'grey'}]),
  run([{color: 'white', backgroundColor: 'black'}]),
  run([{color: 'white', backgroundColor: 'black'}], [{}]),
  run([{color: 'white', backgroundColor: 'black'}],
    [{backgroundColor: 'black'}]),
  run([{color: 'white', backgroundColor: 'faint'}]),
  run([{color: 'white', backgroundColor: 'half',
    within: {backgroundColor: 'half'}}]),
  run([{color: 'white', within: {backgroundImage: 'url(a)'}}]),
  run([{color: 'white', opacity: '0'}, {color: 'grey'}]),
  run([{color: 'white', within: {opacity: '0'}}, {color: 'grey'}]),
  run([{color: 'white', opacity: '0'}]),
  run([{color: 'white', shown: false}, {color: 'white', text: ' '},
    {color: 'white', visibility: 'hidden'}, {color: 'grey'}]),
  run([{svg: {}, color: 'black', fill: 'white'}]),
]));
''');
      if (did == null) return;
      check(did as List<Object?>).deepEquals([
        [0, 0],
        [255, 255],
        [0, 153],
        // On a card of the page's own; beside a drawing; with one on a card.
        [255, 0],
        [0, 0],
        [255, 0],
        // On a panel that lets the ground through, and on two that don't.
        [255, 255],
        [255, 0],
        [255, 0],
        // Beside faded text, and faded alone: still to come.
        [153, 153],
        [153, 153],
        [255, 255],
        [153, 153],
        [255, 255],
      ]);
    });
  });

  group('webEmbedBaseUrl', () {
    test('follows the scheme of the address the page frames', () {
      const plain = 'http://embed.conduit.local/';
      const secure = 'https://embed.conduit.local/';
      for (final (source, expected) in [
        ('http://tides.example/board', plain),
        ('  http://192.0.2.7:8080/board \n', plain),
        ('https://tides.example/board', secure),
        ('//tides.example/board', secure),
        ('<p>Tide board</p>', secure),
        // Not an address (isRemoteWebEmbedSource): shown as markup.
        ('HTTP://tides.example/board', secure),
        // No page to show: refused, as by webEmbedPage.
        ('http://', secure),
        ('http:///board', secure),
        ('javascript:alert(1)', secure),
        ('', secure),
      ]) {
        check(because: source, webEmbedBaseUrl(source)).equals(expected);
      }
    });
  });
}

String _attributeText(String value) => value
    .replaceAll('&#39;', "'")
    .replaceAll('&quot;', '"')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&amp;', '&');
