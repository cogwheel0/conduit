import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/page_message.dart'
    show kPageMessageMaxChars;
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:html/parser.dart' as html;
import 'package:test/test.dart';

import '../../support/composed_page.dart';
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

    test("a page is under the server's rule before anything of its own, and "
        'after what Conduit puts into it', () {
      const rule = "script-src 'none'; img-src data:";
      for (final (start, network) in [
        ('<!doctype html>', WebEmbedNetwork.allowed),
        ('', WebEmbedNetwork.blocked),
        ('<!doctype html>', WebEmbedNetwork.blocked),
      ]) {
        final page = webEmbedPage(
          '$start<script>first()</script><head></head><p>Tides</p>',
          argsText: '{"pier": 4}',
          serverRule: rule,
          network: network,
        )!;
        final text = html
            .parse(page)
            .querySelector('#embed-frame')!
            .attributes['srcdoc']!;
        final rules = html.parse(text).querySelectorAll('meta[http-equiv]');
        check(rules.single.attributes['content']).equals(rule);
        // Nothing of the page comes before Conduit's part.
        final [conduits, own] = text.split(
          RegExp('<meta http-equiv[^>]*>'),
        );
        check(own).startsWith('$start<script>first()');
        check(own).contains('window.args');
        check(conduits).not((it) => it.contains('window.args'));
      }
      check(
        webEmbedPage(
          'https://example.com/cam',
          serverRule: rule,
          network: WebEmbedNetwork.allowed,
        ),
      ).isNotNull().not((it) => it.contains('script-src'));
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

  group('a page asks to send', () {
    const take = '(text) => told.push(text)';
    String? page(String source, {String? asksToSend = take}) => webEmbedPage(
      source,
      network: WebEmbedNetwork.allowed,
      asksToSend: asksToSend,
    );

    test('only an inline page, and only where the host takes it', () {
      check(page('<p>Tides</p>')!).contains('input:prompt:submit');
      check(page('<p>Tides</p>', asksToSend: null)!)
          .not((it) => it.contains('input:prompt'));
      check(page('https://tides.example/board')!)
          .not((it) => it.contains('input:prompt'));
    });

    test("the text of the page's own frame, and none of the web client's other "
        'messages', () {
      final script = RegExp(
        r'<script nonce="conduit">(.*?)</script>',
        dotAll: true,
      ).firstMatch(page('<p>Tides</p>')!)![1]!;
      final did = runNode('''
const told = [], hears = [], frame = {style: {}, contentWindow: {}};
new Function('window', 'document', 'matchMedia', 'told', ${jsonEncode(script)})(
  {addEventListener: (_, hear) => hears.push(hear)},
  {getElementById: () => frame}, () => ({matches: false, addEventListener() {}}), told);
const say = (data, source = frame.contentWindow) =>
  hears.forEach((hear) => hear({data, source}));
const type = 'input:prompt:submit';
say({type, text: 'And low water?'});
say({type, text: 'From a frame in the page'}, {});
say({type: 'input:prompt', text: 'Over the draft'});
say({type: 'action:submit', text: 'The draft'});
say({type, text: {toString: () => 'No text'}});
say({type});
say(null);
say('input:prompt:submit');
say({type, text: 'a'.repeat($kPageMessageMaxChars + 1)});
say({type, text: 'b'.repeat($kPageMessageMaxChars)});
console.log(JSON.stringify(told.map((text) => text.slice(0, 20) + text.length)));
''');
      if (did == null) return;
      check(did as List<dynamic>)
          .deepEquals(['And low water?14', '${'b' * 20}$kPageMessageMaxChars']);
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
  const document = {currentScript: {remove() {}}, body, readyState: 'complete',
    createElement: () => ({getContext: () => ({clearRect() {}, fillRect() {},
      set fillStyle(colour) { paint = colours[colour]; },
      getImageData: () => ({data: [paint[0], paint[0], paint[0], paint[1]]})})}),
    querySelectorAll: () => draws.map(element),
    createTreeWalker: () => ({nextNode: () => nodes[++at],
      get currentNode() { return nodes[at]; }})};
  new Function('document', 'parent', 'addEventListener', 'matchMedia',
    'getComputedStyle', 'MutationObserver', ${jsonEncode(scriptOf(inner, 'conduit-embed-text'))})(
    document, {postMessage: ({darkest, lightest}) => told.push(
      [darkest, lightest].map(Math.round))},
    (type, hear) => { hears[type] = hear; }, () => ({addEventListener() {}}),
    (element) => element.style, class { observe() {} disconnect() {} });
  hears.load({target: document});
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
  run([{color: 'none'}, {color: 'grey'}]),
  run([{color: 'faint'}, {color: 'grey'}]),
  run([...Array(41).fill({backgroundColor: 'black'}), {color: 'white'}]),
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
        // Beside text in no colour, and in a faint one; and after many on cards.
        [153, 153],
        [153, 153],
        [255, 255],
        [153, 153],
        [255, 255],
      ]);
    });

    test('it is told before the first text is painted, and again as more of the '
        'page comes, not for what only moves', () {
      final inner = _attributeText(
        RegExp('srcdoc="([^"]*)"').firstMatch(page())![1]!,
      );
      final did = runNode('''
const texts = [], told = [], hears = {}, colours = {none: [0, 0],
  black: [0, 255], white: [255, 255]};
let at = -1, paint, drawn = [], changed, next = [], watched = true;
let records = [];
const style = (color) => ({backgroundColor: 'none', backgroundImage: 'none',
  opacity: '1', visibility: 'visible', color, fill: color});
const element = (color) => ({style: style(color), getClientRects: () => [1]});
const document = {currentScript: {remove() {}}, body: element('black'),
  readyState: 'loading',
  createElement: () => ({getContext: () => ({clearRect() {}, fillRect() {},
    set fillStyle(colour) { paint = colours[colour]; },
    getImageData: () => ({data: [paint[0], paint[0], paint[0], paint[1]]})})}),
  querySelectorAll: (named) => drawn.filter((it) => named.includes(it.named)),
  createTreeWalker: () => (at = -1, {nextNode: () => texts[++at],
    get currentNode() { return texts[at]; }})};
new Function('document', 'parent', 'addEventListener', 'matchMedia',
  'getComputedStyle', 'MutationObserver', 'requestAnimationFrame',
  ${jsonEncode(scriptOf(inner, 'conduit-embed-text'))})(
  document, {postMessage: ({darkest, lightest}) => told.push(
    [darkest, lightest].map(Math.round))},
  (type, hear) => { hears[type] = hear; }, () => ({addEventListener() {}}),
  (element) => element.style,
  class { constructor(hear) { changed = hear; }
    // Only what is asked for is heard of.
    observe(_, {characterData, characterDataOldValue}) {
      const hear = changed;
      changed = (records) => hear(records.filter(({type}) =>
        type !== 'characterData' || characterData && characterDataOldValue));
    }
    disconnect() { watched = false; } },
  (run) => next.push(run));
const change = (addedNodes, removedNodes = []) =>
  records.push({addedNodes, removedNodes});
const text = (data = 'Tide') => ({nodeType: 3, data});
const one = (inside = 0) => ({nodeType: 1, inside,
  getElementsByTagName() { return {length: this.inside}; }});
const put = (color, removed) => {
  texts.push({data: 'Tide', parentElement: element(color)});
  change([text()], removed); };
const write = (color) => { change([one()]); put(color); };
const steps = {}, step = (name, act) => {
  told.length = 0;
  act();
  if (watched) changed(records);
  records = [];
  const soon = told.length;
  for (const run of next.splice(0)) run();
  steps[name] = [soon, ...told];
};
step('nothing yet', () => {});
step('a canvas', () => {
  drawn = [{...element('black'), named: 'canvas'}];
  change([one()]);
});
step('text', () => write('white'));
step('it moves', () => {
  const moving = one();
  change([moving]);
  changed(records);
  for (const run of next.splice(0)) run();
  told.length = 0;
  records = [];
  change([], [moving]);
  change([moving]);
});
step('it comes back with more in it', () => {
  const list = one(2);
  change([list]);
  changed(records);
  for (const run of next.splice(0)) run();
  told.length = 0;
  records = [];
  change([], [list]);
  list.inside = 5;
  change([list]);
});
step('a clock ticks', () => change([text('12:01')], [text('12:00')]));
step('blank text', () => change([text(' ')]));
// As frameworks write: into the text node that is there.
const fill = (oldValue, data) => records.push({type: 'characterData', oldValue,
  target: text(data), addedNodes: [], removedNodes: []});
step('a clock writes into its text', () => fill('12:00', '12:01'));
step('text is emptied', () => fill('12:01', ' '));
step('an empty text is filled', () => fill(' ', 'Tide'));
step('text in an element that is there', () => put('white'));
step('text in place of blanks', () => put('white', [text(' ')]));
step('an element in place of another', () =>
  change([one()], [one()]));
step('more text', () => { write('black'); changed(records); });
step('a sheet', () => {
  for (const text of texts) text.parentElement = element('black');
  hears.load({target: {localName: 'link'}});
});
step('a picture', () => hears.load({target: {localName: 'img'}}));
step('all of it', () => {
  document.readyState = 'interactive';
  hears.DOMContentLoaded();
});
step('loaded', () => {
  document.readyState = 'complete';
  hears.load({target: document});
});
step('more by a script', () => write('white'));
console.log(JSON.stringify(steps));
''');
      if (did == null) return;
      // What was told at once, then what was told before the next paint.
      check(did as Map<String, dynamic>).deepEquals({
        'nothing yet': [0],
        'a canvas': [0],
        'text': [0, [255, 255]],
        'it moves': [0],
        'it comes back with more in it': [0, [255, 255]],
        'a clock ticks': [0],
        'blank text': [0],
        'a clock writes into its text': [0],
        'text is emptied': [0],
        'an empty text is filled': [0, [255, 255]],
        'text in an element that is there': [0, [255, 255]],
        'text in place of blanks': [0, [255, 255]],
        'an element in place of another': [0, [255, 255]],
        'more text': [0, [0, 255]],
        'a sheet': [0, [0, 0]],
        'a picture': [0],
        'all of it': [0, [0, 0]],
        'loaded': [1, [0, 0]],
        'more by a script': [0],
      });
    });
  });

  test('a page is as high as its content, and one that goes by the window is '
      'not sent after its own height', () {
    // What the page is in a frame of height h: its root element's, and how far
    // down anything of it goes.
    const pages = {
      'one line': '() => [34, 34]',
      'long': '() => [700, 700]',
      'a line over the limit': '() => [922, 922]',
      'far over it': '() => [1500, 1500]',
      'window and margin': '(h) => [h + 16, h + 16]',
      'half the window': '(h) => [h / 2, h / 2]',
      'header and the rest': '(h) => [h, h]',
      'placed below the first line': '() => [50, 300]',
      'fills itself later': '(h, late) => late ? [358, 358] : [50, 50]',
      // What they load never answers.
      'one line, hanging': '() => [34, 34], true',
      'grows while it hangs': '(h, late) => late ? [700, 700] : [50, 50], true',
    };
    final did = runNode('''
// What the page around the frame gives it.
const shown = (told) => {
  const hears = [];
  const window = {addEventListener: (_, hear) => hears.push(hear)};
  const frame = {contentWindow: {}, style: {}};
  new Function('window', 'document', ${jsonEncode(_frameScript())})(
    window, {getElementById: () => frame});
  for (const hear of hears) {
    hear({source: frame.contentWindow,
      data: {type: 'conduit-embed-height', height: told}});
  }
  return parseFloat(frame.style.height);
};
const run = (page, hangs = false) => {
  let late = false, height = $kWebEmbedDefaultHeight, waits = [], asked = [];
  const heights = [height], hears = {}, looks = [];
  const at = () => page(height, late);
  const look = () => { for (const run of looks) run(); };
  const rect = () => ({top: 0, bottom: at()[0], height: at()[0]});
  const element = (whole) => ({
    get scrollHeight() { return Math.max(height, at()[1]); },
    get clientHeight() { return height; },
    get offsetHeight() { return at()[0]; }, getBoundingClientRect: rect});
  const parent = {postMessage: ({height}) => asked.push(height)};
  const window = {addEventListener: (type, hear) =>
    (hears[type] ??= []).push(hear), ResizeObserver: true};
  const settle = () => {
    for (let n = 0; asked.length && n < 9; n++) {
      const next = shown(asked.shift());
      if (next === height) continue;
      heights.push(height = next);
      for (const hear of hears.resize ?? []) hear();
      look();
    }
  };
  new Function('window', 'parent', 'document', 'ResizeObserver', 'setTimeout',
    'getComputedStyle', 'scrollY', 'globalInner',
    `with (globalInner) {\${${jsonEncode(webEmbedAllFrameBootstrapScript)}}}`)(
    window, parent, {body: element(), documentElement: element(),
      readyState: 'complete', addEventListener() {}},
    class { constructor(run) { looks.push(run); } observe() {} },
    (run) => waits.push(run), () => ({marginBottom: '0'}), 0,
    {get innerHeight() { return height; }});
  look(); settle();
  if (!hangs) for (const hear of hears.load ?? []) hear();
  settle();
  for (const run of waits) { run(); settle(); }
  late = true;
  look(); settle();
  return heights;
};
console.log(JSON.stringify({${[for (final MapEntry(:key, :value) in pages.entries) "'$key': run($value)"].join(', ')}}));
''');
    if (did == null) return;
    check(did as Map<String, dynamic>).deepEquals({
      'one line': [360, 48],
      'long': [360, 700],
      'a line over the limit': [360, 922],
      'far over it': [360, 900],
      'window and margin': [360, 376],
      'half the window': [360, 180],
      'header and the rest': [360],
      'placed below the first line': [360, 50, 300],
      'fills itself later': [360, 50, 358],
      'one line, hanging': [360, 48],
      'grows while it hangs': [360, 50, 700],
    });
  });

  test('the page around a frame hands on where a part of it stands, and in a '
      'sheet nothing', () {
    String heard({bool fills = false}) => '''
(() => {
  const hears = [], told = [];
  const window = {addEventListener: (_, hear) => hears.push(hear),
    flutter_inappwebview: {callHandler: (...what) => told.push(what)}};
  const frame = {contentWindow: {}, style: {}};
  new Function('window', 'document', ${jsonEncode(_frameScript(fills: fills))})(
    window, {getElementById: () => frame});
  for (const [source, top] of [
    [frame.contentWindow, 640], [{}, 1], [frame.contentWindow, 'x'],
  ]) {
    for (const hear of hears) {
      hear({source, data: {type: 'conduit-embed-part', top}});
    }
  }
  return told;
})()''';
    final told = runNode(
      'console.log(JSON.stringify([${heard()}, ${heard(fills: true)}]));',
    );
    if (told == null) return;
    check(told as List<Object?>).deepEquals([
      [
        [kWebEmbedPartHandler, 640],
        // No number, which the app takes for none.
        [kWebEmbedPartHandler, null],
      ],
      <Object?>[],
    ]);
  });

  test('a held page tells of a load that was stopped, once by itself and once '
      'after a touch', () {
    // As an engine gives them back: a rule over two lines in one, with a comma as
    // two, and the page's own.
    const lines = "img-src 'none';  script-src 'self'";
    const part = "img-src 'none'";
    const other = "script-src 'self'";
    const pages = "connect-src https://api.example";
    final page = wrapSandboxedHtmlDocument(
      '<p>Tides</p>',
      network: WebEmbedNetwork.blocked,
      serverRule: "img-src 'none';\n  script-src 'self', $part",
      tellsStoppedLoads: true,
    );
    // The app's policy, as the page around the frame has it.
    final own = RegExp(
      'http-equiv="Content-Security-Policy" content="([^"]*)"',
    ).firstMatch(page)![1]!;
    final frame = ComposedPage(page).frame;
    check(frame).startsWith('<script nonce="conduit">');
    final script = RegExp(
      '<script nonce="conduit">(.*?)</script>',
      dotAll: true,
    ).firstMatch(frame)![1]!;
    // What it says of [stops], in order: an address, the policy that stopped
    // it, and whether it was a touch or the time that came before.
    String says(
      List<(String, String, String)> stops, {
      List<String> kinds = const [],
    }) => '''
(() => {
  const hears = {}, waits = [], said = [];
  let touched = false;
  const hear = (type, run) => (hears[type] ??= []).push(run);
  const document = {addEventListener: hear};
  const window = {addEventListener: hear};
  new Function('window', 'document', 'addEventListener', 'parent', 'navigator',
    'setTimeout', ${jsonEncode(script)})(window, document, hear,
    {postMessage: (data) => said.push([data.type, data.early])},
    {userActivation: {get hasBeenActive() { return touched; }}},
    (run) => waits.push(run));
  for (const [blockedURI, originalPolicy, before, effectiveDirective] of ${jsonEncode([
      for (final (i, (address, policy, before)) in stops.indexed)
        [address, policy, before, kinds.elementAtOrNull(i) ?? 'connect-src'],
    ])}) {
    if (before === 'touch') touched = true;
    if (before === 'time') {
      for (const run of hears.load ?? []) run();
      for (const run of waits.splice(0)) run();
    }
    for (const run of hears.securitypolicyviolation ?? []) {
      run({blockedURI, originalPolicy, effectiveDirective});
    }
    if (before) for (const run of waits.splice(0)) run();
  }
  for (const run of waits.splice(0)) run();
  return said;
})()''';
    final said = runNode(
      'console.log(JSON.stringify([${[
        says([('https://cdn.example/a.js', own, ''), ('https://cdn.example/b', own, '')]),
        says([('https://api.example/x', own, 'touch')]),
        says([('wss://live.example', own, 'time')]),
        says([('http://cdn.example/a', own, ''), ('https://api.example/x', own, 'touch')]),
        // No address of the web, and what the server's admin or the page itself
        // forbids too: opening it with everything would not bring these.
        says([('inline', own, ''), ('data', own, '')]),
        for (final policy in [lines, part, other, pages]) ...[
          says([('https://cdn.example/a', own, ''), ('https://cdn.example/a', policy, '')]),
          says([('https://cdn.example/a', policy, ''), ('https://cdn.example/a', own, '')]),
        ],
        // One of the two is forbidden, the other only waits for the internet.
        says([
          ('https://cdn.example/a', own, ''), ('https://cdn.example/a', pages, ''),
          ('https://cdn.example/b', own, ''),
        ]),
        // The same address as a picture, which is forbidden, and as data.
        says([
          ('https://cdn.example/a', own, ''), ('https://cdn.example/a', part, ''),
          ('https://cdn.example/a', own, 'touch'),
        ], kinds: ['img-src', 'img-src', 'connect-src']),
      ].join(', ')}]));',
    );
    if (said == null) return;
    const stopped = 'conduit-embed-stopped';
    check(said as List<Object?>).deepEquals([
      [[stopped, true]],
      [[stopped, false]],
      [[stopped, false]],
      [[stopped, true], [stopped, false]],
      <Object?>[],
      for (var i = 0; i < 8; i++) <Object?>[],
      [[stopped, true]],
      [[stopped, false]],
    ]);
    check(
      ComposedPage(
        wrapSandboxedHtmlDocument('<p>Tides</p>', network: WebEmbedNetwork.blocked),
      ).frame,
    ).not((it) => it.contains(stopped));
  });

  test('the page around a held one hands on what it tells of stopped loads', () {
    final told = runNode('''
const hears = [], told = [];
const window = {addEventListener: (_, hear) => hears.push(hear),
  flutter_inappwebview: {callHandler: (...what) => told.push(what)}};
const frame = {contentWindow: {}, style: {}};
new Function('window', 'document', ${jsonEncode(_frameScript())})(
  window, {getElementById: () => frame});
for (const [source, early] of [
  [frame.contentWindow, true], [{}, true], [frame.contentWindow, 'x'],
]) {
  for (const hear of hears) {
    hear({source, data: {type: 'conduit-embed-stopped', early}});
  }
}
console.log(JSON.stringify(told));
''');
    if (told == null) return;
    check(told as List<Object?>).deepEquals([
      [kWebEmbedStoppedHandler, true],
      [kWebEmbedStoppedHandler, false],
    ]);
  });

  test('a page a little over the limit is shown whole', () {
    final file = File('test/fixtures/web_embed/shown_height.json');
    final cases = (jsonDecode(file.readAsStringSync()) as Map)['cases'] as List;
    for (final {'name': name, 'height': num height, 'shown': num shown}
        in cases.cast<Map<String, dynamic>>()) {
      check(because: '$name', webEmbedShownHeight(height.toDouble()))
          .equals(shown.toDouble());
    }
    // A chart's page, by its own limits.
    for (final (height, shown) in [
      (200.0, 320.0),
      (1247.0, 1247.0),
      (1500.0, 1500.0),
      (1501.0, 1200.0),
    ]) {
      check(
        because: 'a chart $height high',
        webEmbedShownHeight(height, min: 320, max: 1200),
      ).equals(shown);
    }
  });

  test('a page that fills its view tells the app each height, and a part it was '
      'led to, from its own frame', () {
    final page = webEmbedPage(
      '<p>Tides</p>',
      network: WebEmbedNetwork.blocked,
      fillAvailableHeight: true,
      toHost: '(m) => told.push(m)',
    )!;
    final script = RegExp(
      r'<script nonce="conduit">(.*?)</script>',
      dotAll: true,
    ).firstMatch(page)![1]!;
    final did = runNode('''
const told = [], own = {}, frame = {contentWindow: own, style: {}};
let hear;
const window = {addEventListener: (type, run) => { if (type === 'message') hear ??= run; }};
const document = {getElementById: () => frame};
const matchMedia = () => ({matches: false, addEventListener() {}});
new Function('window', 'document', 'matchMedia', 'told',
  ${jsonEncode(script)})(window, document, matchMedia, told);
const height = (source, height) => hear({source, data: {type: 'conduit-embed-height', height}});
height(own, 1200); height({}, 90); height(own, 'x'); height(own, -4); height(own, 48.5);
hear({source: own, data: {type: 'other', height: 5}});
const part = (source, top) => hear({source, data: {type: 'conduit-embed-part', top}});
part(own, 640); part({}, 90); part(own, 'x');
console.log(JSON.stringify({told: told.map((m) => JSON.parse(m)), style: frame.style}));
''');
    if (did == null) return;
    check(did as Map<String, dynamic>).deepEquals({
      'told': [
        {'type': 'height', 'height': 1200},
        {'type': 'height', 'height': 48.5},
        {'type': 'part', 'top': 640},
      ],
      'style': <String, Object?>{},
    });
  });

  test('the page the Mac tries in a real web view is the one it gets', () {
    Map<String, dynamic> fixture(String name) =>
        jsonDecode(File('test/fixtures/$name').readAsStringSync())
            as Map<String, dynamic>;
    final tried = fixture('web_embed/page.json');
    check(tried['html']).equals(
      webEmbedPage(
        '__PAGE__',
        network: WebEmbedNetwork.blocked,
        fillAvailableHeight: true,
        toHost: fixture('mcp_apps/desktop_page.json')['bridge'] as String,
      ),
    );
    check(tried['frameScripts']).equals(
      webEmbedFrameScripts(
        '__PAGE__',
        network: WebEmbedNetwork.blocked,
        reportsHeight: true,
      ),
    );
    check(tried['pageScript']).equals(
      webEmbedLinksScript(held: true, android: false, tellsParts: true),
    );
    check(jsonDecode(tried['contentRules'] as String))
        .isA<List<Object?>>()
        .deepEquals(webViewHostRules());
  });

  test("the Mac app's copies of the scripts are the core's", () {
    for (final (name, script) in [
      ('height', webEmbedAllFrameBootstrapScript),
      ('part', webEmbedTellPartScript),
    ]) {
      final file = File('../../desktop/crates/app/assets/embed/$name.js');
      check(
        because: 'copy the script to ${file.path}',
        file.readAsStringSync(),
      ).equals(script);
    }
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

/// The script of the page around an embed's frame.
String _frameScript({bool fills = false}) {
  final page = wrapSandboxedHtmlDocument(
    '<p>Tides</p>',
    network: WebEmbedNetwork.allowed,
    dark: false,
    fillAvailableHeight: fills,
  );
  final start = page.indexOf('<script nonce=');
  return page.substring(
    page.indexOf('>', start) + 1,
    page.indexOf('</script>', start),
  );
}
