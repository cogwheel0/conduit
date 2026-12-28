import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/html_file_page.dart';
import 'package:conduit_core/features/web_embed/html_tags.dart';
import 'package:conduit_core/features/web_embed/page_scripts.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:test/test.dart';

import '../../support/composed_page.dart';
import '../../support/run_node.dart';

/// What each tap of `blocked_links.js` does under [script], or null without
/// node to run it.
Map<String, dynamic>? _tapped(String script) {
  final fixture = File('test/fixtures/web_embed/blocked_links.js')
      .readAsStringSync();
  return runNode('const linksScript = ${jsonEncode(script)};\n$fixture')
      as Map<String, dynamic>?;
}

/// [script] in an inline page that then turns out to have `<base href=[href]>`.
String _withBase(String script, String href) =>
    '''
location.href = 'about:srcdoc';
location.protocol = 'about:';
document.baseURI = '$kWebEmbedBaseUrl';
$script
base = {href: '$href'};
document.baseURI = new URL('$href', document.baseURI).href;''';

/// A link to a part of an inline page, whatever window it names: the page is
/// nowhere but here.
const _anyTarget = {
  'part, for a new window': 'hash #end, scroll end',
  'part, for the frame around': 'hash #end, scroll end',
  'part, for this frame': 'hash #end, scroll end',
  'part, for this frame by its name': 'hash #end, scroll end',
  'part, for no frame': 'hash #end, scroll end',
};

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
      check(
        because: name,
        isHtmlFile(name: name, contentType: type),
      ).equals(html);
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
      ('<img srcset="data:image/png;base64,AA== 1x, pier.png 2x">', true),
      ('<img srcset="data:image/png;base64,AA== 1x, #pier 2.5x,">', false),
      ('<iframe src="https://map.example/"></iframe>', true),
      ('<video poster="pier.png"></video>', true),
      ('<body background=pier.png>', true),
      ('<table><tr><td background="https://a.example/b.png">', true),
      ('<td background="data:image/png;base64,AAAA">', false),
      ('<p background="pier.png">', false),
      ('<style>body{background:url( "https://a.example/b.png")}</style>', true),
      ('<style>@import "https://a.example/b.css";</style>', true),
      ('<p style="background:url(//a.example/b.png)">', true),
      ('<script>fetch("https://a.example/tides")</script>', true),
      (
        '<script type="module">import x from "https://a.example/x"</script>',
        true,
      ),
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
      ('<svg><use href="icons.svg#a"/></svg>', true),
      ('<svg><use xlink:href="https://cdn.example/i.svg#a"/></svg>', true),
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

  test("a page beside its server's files says when it loads others", () {
    final folder = Uri.parse('http://chat.example/ui/view/a1/');
    for (final (html, others) in [
      ('<script src="https://cdn.example/chart.js"></script>', true),
      ('<link rel="stylesheet" href="//cdn.example/a.css">', true),
      ('<script>fetch("https://tides.example/now")</script>', true),
      ('<script src="assets/app.js"></script><img src="./a b.png">', false),
      ('<script>fetch("data.json?x=/ui")</script>', false),
      ('<a href="https://tides.example">Tides</a>', false),
      ('<img src="http://chat.example:80/ui/view/a1/x.png">', false),
      ('<img src="//CHAT.example/ui/view/a1/x.png">', false),
      ('<img src="http://chat.example:808/ui/view/a1/x.png">', true),
      ('<img src="https&#58;//cdn.example/x.png">', true),
      ('<img src="&#x2f;&sol;cdn.example/x.png">', true),
      // On its own server, and not its own.
      ('<link rel="stylesheet" href="/style.css">', true),
      ('<style>b{background:url(/static/x.png)}</style>', true),
      ('<img src="../a2/x.png">', true),
      ('<img src="assets/../x.png">', false),
      ('<img src="/ui/view/a1/x.png">', false),
      ('<img src="http://chat.example/ui/view/a10/x.png">', true),
      // As a browser reads an address.
      ('<img src="assets/\n../../x.png">', true),
      ('<img src="http://chat.example/ui/\tview/\r\na1/x.png">', false),
      (r'<img src="\\cdn.example/x.png">', true),
      (r'<img src="assets\..\x.png">', false),
      ('<img src="%2e%2E/a2/x.png">', true),
      ('<img src="assets/%2e%2e/x.png">', false),
    ]) {
      check(
        because: html,
        htmlPageLoadsOtherSites(html, folder: folder),
      ).equals(others);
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
    check(
      htmlPageLoadsOtherSites(
        '<style>${'url(a' * (length ~/ 5)}',
        folder: Uri.parse('https://chat.example/view/a1/'),
      ),
    ).isFalse();
  });

  test('a page runs its own script elements and handlers, and no other '
      'script, its text as written', () {
    const html =
        '<!doctype html><head><SCRIPT nonce="own">a()</SCRIPT></head>'
        '<script>const text = "</scripture><script>";</script>'
        '<xmp><script>shown()</script></xmp><!-- x --!><script>b()</script>'
        '<iframe srcdoc="<script>c()</script>"></iframe>';
    final page = ComposedPage(htmlFilePage((html: html, serverRule: '')).document);
    expect(page.sandbox, {'allow-scripts', 'allow-forms', 'allow-popups'});
    page.expectOnlyItsScripts();
    expect(page.frame, html);
  });

  test("a page's tags are those a browser reads", () {
    for (final (html, tags) in [
      ('<script>"</scripture><script>"</script><b>', 'script b'),
      ('<script>"</scriptx><script>"</script ><b>', 'script b'),
      ('<style></styles><i></style/><b>', 'style b'),
      ('<!--><b>', 'b'),
      ('<!---><b>', 'b'),
      ('<!----><b>', 'b'),
      ('<!-- a --!><b>', 'b'),
      ('<!--!><b> --><i>', 'i'),
      ('<!-- a -- > <i> --><b>', 'b'),
      ('<!-- <b>', ''),
      ('<xmp><i></xmp><b>', 'xmp b'),
      ('<iframe><i></iframe><b>', 'iframe b'),
      ('<noembed><i></noembed><b>', 'noembed b'),
      ('<noframes><i></noframes><b>', 'noframes b'),
      ('<noscript><i></noscript><b>', 'noscript b'),
      ('<TEXTAREA><i></textarea><b>', 'textarea b'),
      ('<b><plaintext></plaintext><i>', 'b'),
      ('<b title="<i>">', 'b'),
    ]) {
      check(
        because: html,
        [for (final tag in htmlTags(html)) tag.name].join(' '),
      ).equals(tags);
    }
  });

  test('every script element of a page has the nonce before it runs, in the '
      'page and in the frames it writes', () {
    String marked(String protocol) =>
        '''
globalThis.location = {protocol: '$protocol'};
const text = [];
const node = (localName, more) => ({
  localName, ...more, setAttribute(name, value) { this[name] = value; },
});
const holding = (...scripts) => ({querySelectorAll: () => scripts});
globalThis.Document = class {
  createElement(localName) { return node(localName); }
  createElementNS(_, localName) { return node(localName); }
  write(...of) { text.push(...of); }
  writeln(...of) { text.push(...of); }
};
globalThis.document = new Document();
const inFragment = node('script'), inTemplate = node('script');
globalThis.Range = class {
  createContextualFragment() { return holding(inFragment); }
};
globalThis.HTMLTemplateElement = class {
  get content() { return holding(inTemplate); }
};
let read = () => {};
globalThis.MutationObserver = class {
  constructor(run) { read = run; }
  observe() {}
};
(0, eval)(${jsonEncode(pageScriptNoncesScript)});
const seen = [node('script', {nonce: 'own'}), node('p')];
const inTree = node('script');
read([{addedNodes: seen}, {addedNodes: [
  node('div', {shadowRoot: holding(inTree)})]}]);
new Range().createContextualFragment('');
new HTMLTemplateElement().content;
document.write('<scr', 'ipt>a()</script><SCRIPT/src="b.js"><scripture>');
console.log(JSON.stringify([
  ...seen, inTree, inFragment, inTemplate, document.createElement('script'),
  document.createElementNS('', 'script'), document.createElement('p'),
].map((node) => node.nonce ?? '-').concat(text)));''';
    final own = runNode(marked('about:'));
    if (own == null) return;
    check(own as List).deepEquals([
      'conduit', '-', 'conduit', 'conduit', 'conduit', 'conduit', 'conduit',
      '-', //
      '<script nonce=conduit >a()</script>'
          '<SCRIPT nonce=conduit /src="b.js"><scripture>',
    ]);
    // A site shown in a frame.
    check(runNode(marked('https:')) as List).deepEquals([
      'own', '-', '-', '-', '-', '-', '-', '-', //
      '<scr', 'ipt>a()</script><SCRIPT/src="b.js"><scripture>',
    ]);
  });

  test('a file whose words are an address is no page of that site', () {
    const address = 'https://harbour.example/tides';
    final page = htmlFilePage((html: address, serverRule: '')).document;
    check(page).contains('srcdoc="$address"');
    check(page).contains("default-src 'none'");
    check(page).contains("connect-src 'none'");
    check(page).not((it) => it.contains(' src='));
    check(isRemoteWebEmbedSource(page)).isFalse();
  });

  test('a tapped link scrolls in the page, asks for a window or does nothing, '
      'and never leaves the page', () {
    final did = _tapped(webEmbedBlockedLinksScript);
    if (did == null) return;
    check(did).deepEquals({
      'part': 'hash #end, scroll end',
      // A file's page fills its place: nothing around it scrolls.
      'part, by a finger': 'hash #end, scroll end',
      ..._anyTarget,
      'no such part, by a finger': 'hash #nowhere',
      'anchor by name': 'hash #old, scroll old',
      'encoded': 'hash #caf%C3%A9, scroll café',
      'badly encoded': 'hash #%E0%A4%A',
      'top': 'hash #, scroll top',
      'no such part': 'hash #nowhere',
      'outside': 'open https://harbour.example/tides _blank',
      'two slashes': 'open https://harbour.example/tides _blank',
      'a part, in full':
          'open https://tides.example/boards/today.html#end _blank',
      'a part, in full, in a drawing':
          'open https://tides.example/boards/today.html#end _blank',
      'mail':
          'open mailto:harbour@example.test?subject=Tides%20%26%20wind _blank',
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
      'in an open shadow tree': 'hash #end, scroll end',
      'in a closed one': 'open https://harbour.example/tides _blank',
      // No link at all.
      'no link': 'left',
      'cancelled': '',
      'kept from the window': 'hash #end, scroll end',
      'kept, then cancelled': '',
      'kept by cancelBubble': 'hash #end, scroll end',
      'never ended, then beside a link': 'left',
      'not bubbling': 'hash #end, scroll end',
      'not bubbling, inside the link': 'left',
      'another made while handled':
          'open https://harbour.example/tides _blank, hash #end, scroll end',
    });
    // Under a `<base>` that leads to a site, a part is one of that site's.
    final based = _tapped(
      _withBase(webEmbedBlockedLinksScript, 'https://example.test/log.html'),
    )!;
    check(based['part'])
        .equals('open https://example.test/log.html#end _blank');
    // One that leads nowhere else: the page has no address of its own.
    check(_tapped(_withBase(webEmbedBlockedLinksScript, ''))!['part'])
        .equals('hash #end, scroll end');
  });

  test('on Android a window for a mail link says where it leads', () {
    final did = _tapped(webEmbedBlockedLinksScriptForAndroid);
    if (did == null) return;
    String leadsTo(String name) =>
        webEmbedWindowLink((did[name] as String).split(' ')[1]);
    check(did['mail'] as String).startsWith('open https://');
    check(leadsTo('mail'))
        .equals('mailto:harbour@example.test?subject=Tides%20%26%20wind');
    check(did['outside']).equals('open https://harbour.example/tides _blank');
    check(leadsTo('outside')).equals('https://harbour.example/tides');
    check(did['part']).equals('hash #end, scroll end');
    check(webEmbedWindowLink('${kWebEmbedBaseUrl}mail#%E0'))
        .equals('${kWebEmbedBaseUrl}mail#%E0');
  });

  test('in a page with the network, a link to a part of it scrolls there, and '
      'any other is left to the web view', () {
    String script(String start) {
      final page = webEmbedPage(
        '$start<p id="end">End</p>',
        network: WebEmbedNetwork.allowed,
      )!;
      final frame = ComposedPage(page).frame;
      // First of all: a frame's page is laid out the same without a doctype.
      check(frame)
        ..startsWith('<script>')
        ..contains('</script>$start<p id="end">');
      return RegExp(
        '<script>(.*?)</script>',
        dotAll: true,
      ).firstMatch(frame)![1]!;
    }

    script('<!-- Tides --> <!-- of-a--day -->\n<!DOCTYPE html>');
    final did = _tapped(script('<!doctype html>'));
    if (did == null) return;
    check(did).deepEquals({
      for (final name in did.keys) name: 'left',
      'part': 'hash #end, scroll end',
      // Told once it stands still, and only for a finger's tap.
      'part, by a finger': 'hash #end, scroll end, conduit-embed-part 640',
      ..._anyTarget,
      'no such part, by a finger': 'hash #nowhere',
      'anchor by name': 'hash #old, scroll old',
      'encoded': 'hash #caf%C3%A9, scroll café',
      'badly encoded': 'hash #%E0%A4%A',
      'top': 'hash #, scroll top',
      'no such part': 'hash #nowhere',
      'cancelled': '',
      'kept from the window': 'hash #end, scroll end',
      'kept, then cancelled': '',
      'in an open shadow tree': 'hash #end, scroll end',
      'kept by cancelBubble': 'hash #end, scroll end',
      'not bubbling': 'hash #end, scroll end',
      'another made while handled': 'left, hash #end, scroll end',
    });
    final based = _withBase(
      script('<!doctype html>'),
      'https://example.test/log.html',
    );
    check(_tapped(based)!['part, by a finger']).equals('left');
  });

  group('on Android, in a page with the network,', () {
    /// The page's links under both its scripts, at [address], in a browser that
    /// counts a tap just now or not.
    Map<String, dynamic>? tapped({
      required bool active,
      String address = 'about:srcdoc',
    }) {
      final page = webEmbedPage('<p>x</p>', network: WebEmbedNetwork.allowed)!;
      final own = RegExp(
        '<script>(.*?)</script>',
        dotAll: true,
      ).firstMatch(ComposedPage(page).frame)![1]!;
      return _tapped('''
const at = new URL(${jsonEncode(address)});
location.href = at.href;
location.protocol = at.protocol;
document.baseURI = at.protocol === 'about:' ? '$kWebEmbedBaseUrl' : at.href;
Object.defineProperty(navigator, 'userActivation',
  {value: {isActive: $active}, configurable: true});
${webEmbedLinksScript(held: false, android: true)}
$own''');
    }

    test('a tapped link asks for a window, and the page stays', () {
      final did = tapped(active: true);
      if (did == null) return;
      check(did.values.where((what) => what == 'left')).length.equals(4);
      for (final (name, wanted) in [
        ('outside', 'open https://harbour.example/tides _blank'),
        ('two slashes', 'open https://harbour.example/tides _blank'),
        ('drawing', 'open https://harbour.example/svg _blank'),
        ('in a closed one', 'open https://harbour.example/tides _blank'),
        // Scrolled to once, though two scripts hear of it.
        ('part', 'hash #end, scroll end'),
        ('part, by a finger', 'hash #end, scroll end, conduit-embed-part 640'),
        // The app's page has nothing beside it.
        ('beside', ''),
        ('no link', 'left'),
        ('cancelled', ''),
      ]) {
        check(because: name, did[name]).equals(wanted);
      }
      check(webEmbedWindowLink((did['mail'] as String).split(' ')[1]))
          .equals('mailto:harbour@example.test?subject=Tides%20%26%20wind');
    });

    test('a link that a script follows by itself is left to the browser', () {
      final did = tapped(active: false);
      if (did == null) return;
      check(did.values.where((what) => '$what'.contains('open'))).isEmpty();
      check(did['outside']).equals('left');
      check(did['part']).equals('hash #end, scroll end');
    });

    test('a site leads on by its own addresses too', () {
      final did = tapped(
        active: true,
        address: 'https://tides.example/boards/today.html',
      );
      if (did == null) return;
      check(did['beside'])
          .equals('open https://tides.example/boards/other.html _blank');
      // Its own page, where the browser scrolls.
      check(did['a part, in full']).equals('left');
      check(did['a part, in full, in a drawing']).equals('left');
      check(did['part, for a new window']).equals('left');
    });
  });

  test('on an iPhone, a tapped link to a part of a site is told of, and any '
      'other asks for a window', () {
    Map<String, dynamic>? tapped([String then = '', bool active = true]) =>
        _tapped('''
const at = new URL('https://tides.example/boards/today.html');
location.href = at.href;
location.protocol = at.protocol;
document.baseURI = at.href;
Object.defineProperty(navigator, 'userActivation',
  {value: {isActive: $active}, configurable: true});
${webEmbedLinksScript(held: false, android: false)}
$then''');
    final did = tapped();
    if (did == null) return;
    for (final (name, wanted) in [
      ('part', 'hash #end, scroll end'),
      ('part, by a finger', 'hash #end, scroll end, conduit-embed-part 640'),
      ('outside', 'open https://harbour.example/tides _blank'),
      ('beside', 'open https://tides.example/boards/other.html _blank'),
      ('mail', 'open mailto:harbour@example.test?subject=Tides%20%26%20wind '
          '_blank'),
      ('in a closed one', 'open https://harbour.example/tides _blank'),
      ('a part, in full', 'left'),
      ('part, for a new window', 'left'),
      ('part, for the frame around', 'left'),
      ('part, for this frame', 'hash #end, scroll end'),
      ('part, for this frame by its name', 'hash #end, scroll end'),
      ('part, for no frame', 'hash #end, scroll end'),
    ]) {
      check(because: name, did[name]).equals(wanted);
    }
    // What a script clicks by itself asks for none.
    check(tapped('', false)!.values.where((what) => '$what'.contains('open')))
        .isEmpty();
    // Its base makes an address of another page of it.
    check(
      tapped(
        "base = {href: '/'}; document.baseURI = 'https://tides.example/';",
      )!['part'],
    ).equals('open https://tides.example/#end _blank');
    // Its base names the window for links that name none themselves.
    final elsewhere = tapped("base = {target: '_blank'};")!;
    check(elsewhere['part']).equals('left');
    check(elsewhere['part, for no frame']).equals('left');
    check(elsewhere['part, for this frame']).equals('hash #end, scroll end');
    check(tapped("base = {target: 'board'};")!['part'])
        .equals('hash #end, scroll end');
    // Around the page there is nothing.
    check(
      tapped(
        'globalThis.parent = Object.assign(window, {postMessage() {}});',
      )!['part, for the frame around'],
    ).equals('hash #end, scroll end');
  });

  for (final android in [true, false]) {
    test('a drawn page tells of the part a finger led to, and one that fills '
        'its view does not (${android ? 'android' : 'iOS'})', () {
      Object? part({required bool tells}) => _tapped(
        webEmbedLinksScript(held: true, android: android, tellsParts: tells),
      )?['part, by a finger'];
      final drawn = part(tells: true);
      if (drawn == null) return;
      check(drawn).equals('hash #end, scroll end, conduit-embed-part 640');
      check(part(tells: false)).equals('hash #end, scroll end');
    });
  }

  test('a page tells where a part stands only once nothing moves', () {
    final told = runNode('''
const script = ${jsonEncode(webEmbedLinksScript(held: false, android: false))};
// Where the part stands at each frame, what is heard then, and how far on a
// second tap comes.
const tap = (top, {ends = false, heard = {}, again} = {}) => {
  const told = [], hears = {};
  let frame = 0, next = [];
  const window = {addEventListener: (type, run) => (hears[type] ??= new Set()).add(run),
    removeEventListener: (type, run) => hears[type]?.delete(run),
    open() {}};
  if (ends) window.onscrollend = null;
  const say = (type, event) => { for (const run of hears[type] ?? []) run(event); };
  const part = (id) => ({localName: 'p', id, scrollIntoView() {},
    getBoundingClientRect: () => ({top: top(frame, id)})});
  const document = {getElementById: part, getElementsByName: () => [],
    querySelector: () => null};
  new Function('window', 'document', 'location', 'parent', 'Element', 'Event',
    'requestAnimationFrame', 'performance', script)(window, document, {},
    {postMessage: ({top}) => told.push([frame, top])},
    class { attachShadow() {} }, class {}, (run) => next.push(run),
    {now: () => frame * 16});
  const click = (href) => {
    const link = {localName: 'a', getAttribute: () => href};
    say('click', {type: 'click', bubbles: true, isTrusted: true, eventPhase: 1,
      composedPath: () => [link], preventDefault() {}});
  };
  click('#pier');
  for (; frame < 300; frame++) {
    if (frame === again) click('#quay');
    for (const type of heard[frame] ?? []) {
      say(type, {target: document, isTrusted: true});
    }
    for (const run of next.splice(0)) run();
  }
  return told;
};
console.log(JSON.stringify([
  tap(() => 40),
  // It pauses on its way, as a slow start does, for as long as no rest is.
  tap((n) => n < 6 ? 900 : n < 30 ? 900 - n * 20 : 300),
  tap((n) => n < 14 ? 900 : 300),
  // It comes to rest too late.
  tap((n) => n < 80 ? n : 300),
  // The browser says itself when it ends: a long pause is none.
  tap((n) => n < 3 ? 900 : n < 60 ? 600 : 300,
    {ends: true, heard: {3: ['scroll'], 60: ['scroll'], 61: ['scrollend']}}),
  // It never comes to rest, or never says so.
  tap((n) => n),
  tap(() => 600, {ends: true, heard: {1: ['scroll']}}),
  // The later tap counts.
  tap((n, id) => id === 'pier' ? 900 - n : 200, {again: 20}),
  tap((n, id) => id === 'pier' ? 500 : 200, {again: 3}),
  // So does one that leads to no part.
  tap(() => 40, {heard: {5: ['pointerdown']}}),
  tap(() => 40, {heard: {5: ['keydown']}}),
]));
''');
    if (told == null) return;
    // The frame each is told at, and where the part stands.
    check(told as List<Object?>).deepEquals([
      [
        [14, 40],
      ],
      [
        [45, 300],
      ],
      [
        [29, 300],
      ],
      <Object?>[],
      [
        [66, 300],
      ],
      <Object?>[],
      <Object?>[],
      [
        [34, 200],
      ],
      [
        [17, 200],
      ],
      <Object?>[],
      <Object?>[],
    ]);
  });
}
