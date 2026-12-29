import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/mcp_apps/mcp_app_host_page.dart';
import 'package:conduit_core/features/mcp_apps/openwebui_mcp_app.dart';
import 'package:test/test.dart';

import '../../support/composed_page.dart';

const _serverPolicy =
    "default-src 'none'; script-src 'unsafe-inline' blob: "
    "https://cdn.tides.example; frame-src https://map.example";

String _page({
  String html =
      '<!doctype html><html><head><script>start()</script></head>'
      '<body><script src="https://cdn.tides.example/a.js"></script></body></html>',
  List<Object?> resourceDomains = const ['https://cdn.tides.example'],
  String csp = _serverPolicy,
  bool dark = false,
}) => mcpAppHostPage(
  OpenWebUiMcpAppResource(
    html: html,
    csp: csp,
    ui: {
      'csp': {'resourceDomains': resourceDomains},
    },
  ),
  title: 'Tide "board"',
  bridge: 'nativeBridge',
  deliverName: 'deliver',
  dark: dark,
);

/// The host page's own script.
String _relay() => RegExp(
  r'<script nonce="conduit">(.*?)</script>',
  dotAll: true,
).firstMatch(_page())![1]!.replaceAll(r'<\/', '</');

/// Runs [script] in node, and gives what it printed.
String? _node(String script) {
  try {
    final run = Process.runSync('node', ['-p', script]);
    expect(run.exitCode, 0, reason: '${run.stderr}');
    return '${run.stdout}'.trim();
  } on ProcessException {
    // CI has node: missing there, the test must not go quiet.
    if (Platform.environment['CI'] == 'true') rethrow;
    markTestSkipped('node, which runs the page, is not on the PATH');
    return null;
  }
}

void main() {
  test('an app runs in a frame of an origin of its own, and only its script '
      'elements and handlers run', () {
    final page = ComposedPage(_page());
    expect(page.sandbox, {'allow-scripts', 'allow-forms'});
    expect(page.policies.first, _serverPolicy);
    page.expectOnlyItsScripts(hosts: ['blob:', 'https://cdn.tides.example']);
    // Its page as written, after the host's tags.
    expect(
      page.frame,
      endsWith(
        '<!doctype html><html><head><script>start()</script></head>'
        '<body><script src="https://cdn.tides.example/a.js"></script></body></html>',
      ),
    );
    // The one of its own comes first, and is marked: nothing else marks it.
    expect(
      RegExp('<script[^>]*>').firstMatch(page.frame)![0],
      '<script nonce="conduit">',
    );
  });

  for (final (what, beginning) in [
    ('with its doctype', '<!doctype html>'),
    ('without one', ''),
    ('with an old one', '<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2//EN">'),
    ('with one that comes late', '<p>0</p><!doctype html>'),
    ('with a doctype and a script', '<!doctype html><script>0</script>'),
  ]) {
    test('the host\'s tags stand first in a page $what', () {
      final html = '$beginning<p>Tides</p>';
      final page = ComposedPage(_page(html: html));
      final own = page.frame.substring(0, page.frame.length - html.length);
      expect(page.frame, '$own$html');
      expect(own, startsWith('<meta http-equiv="X-DNS-Prefetch-Control"'));
      expect(own, endsWith('</script>'));
      expect(
        'http-equiv="Content-Security-Policy"'.allMatches(own),
        hasLength(page.policies.length),
      );
    });
  }

  test('what is no host adds nothing to the policy', () {
    final page = ComposedPage(
      _page(
        resourceDomains: ["'unsafe-inline'", 'x; script-src *', 'a b', 7],
        csp: "default-src 'none'; script-src 'unsafe-inline' blob:",
      ),
    );
    page.expectOnlyItsScripts(hosts: ['blob:']);
  });

  test('an app that starts only inside a host starts, with its own result', () {
    final page = File('test/fixtures/mcp_apps/parent_widget.js')
        .readAsStringSync();
    final painted = _node('''
const bridgeScript = ${jsonEncode(mcpAppFrameScript())};
const deliverName = 'deliver';
globalThis.MessageChannel = class {
  constructor() {
    this.port2 = {};
    this.port1 = {postMessage: (payload) => receive(payload)};
    globalThis.deliver = (payload) => this.port1.onmessage({data: {host: payload}});
  }
};
$page''');
    if (painted == null) return;
    expect(painted, 'crate 7 | ui/initialize, ui/notifications/initialized');
  });

  test('a link or a window leads where it does under a base of the app\'s, and '
      'nowhere without one', () {
    final asked = _node('''
const asked = [], runs = [];
let port;
const define = (name, value) =>
  Object.defineProperty(globalThis, name, {value, writable: true, configurable: true});
define('window', globalThis);
define('parent', {postMessage() {}});
define('location', {});
define('navigator', {});
define('setInterval', () => 0);
define('addEventListener', (type, run) => { if (type === 'click') runs.push(run); });
define('removeEventListener', () => {});
define('MutationObserver', class { observe() {} });
define('Element', class { attachShadow() {} });
define('MessageChannel', class {
  port1 = {postMessage: (text) => asked.push(JSON.parse(text).params.url)};
});
define('document', {baseURI: 'https://app.invalid/index.html'});
(0, eval)(${jsonEncode(mcpAppFrameScript())});
const tap = (href) => {
  const link = {localName: 'a', getAttribute: () => href, hasAttribute: () => false};
  const event = {type: 'click', bubbles: true, composedPath: () => [link], preventDefault() {}};
  const before = runs.length;
  runs[0](event);
  runs.splice(before).forEach((run) => run(event));
};
const all = () => { tap('/guide'); tap('https://a.example/x'); open('help'); open('https://a.example/y'); open('//a.example/z'); };
all();
asked.push('|');
document.baseURI = 'https://docs.example/en/';
all();
asked.join(' ')''');
    if (asked == null) return;
    expect(
      asked,
      'https://a.example/x https://a.example/y https://a.example/z | '
      'https://docs.example/guide https://a.example/x '
      'https://docs.example/en/help https://a.example/y https://a.example/z',
    );
  });

  test("the host page hears the app's own window alone, and answers over the "
      'port that came first', () {
    final heard = _node('''
const heard = [];
const app = {}, site = {};
const frame = {contentWindow: app, style: {}};
let listener;
globalThis.window = globalThis;
globalThis.document = {getElementById: () => frame};
globalThis.addEventListener = (_, run) => { listener = run; };
globalThis.nativeBridge = (payload) => heard.push('host: ' + payload);
const port = (name) => ({postMessage: (m) => heard.push(name + ': ' + JSON.stringify(m))});
(0, eval)(${jsonEncode(_relay())});
const say = (source, data, ports = []) => listener({source, data, ports});
const rpc = {jsonrpc: '2.0', method: 'x'};
deliver('too early');
const theirs = port('site'), own = port('app'), later = port('later');
say(site, 'conduit:app', [theirs]);
say(app, rpc);
say(app, 'conduit:app', [own]);
own.onmessage({data: 'hello'});
own.onmessage({data: {not: 'text'}});
// A page that took the app's place, and a site in one of its frames.
say(app, 'conduit:app', [later]);
say(site, rpc);
// Posted to window.top: back to the app's script, not to the host.
say(app, rpc);
deliver('answer');
heard.join('\\n')''');
    if (heard == null) return;
    expect(heard.split('\n'), [
      'host: hello',
      'app: {"top":{"jsonrpc":"2.0","method":"x"}}',
      'app: {"host":"answer"}',
    ]);
  });

  test("the app's frame has the host's colour scheme, and takes a new one", () {
    for (final (dark, scheme) in [(true, 'dark'), (false, 'light')]) {
      expect(
        RegExp(r'<iframe\b[^>]*>').firstMatch(_page(dark: dark))![0],
        contains('style="color-scheme:$scheme"'),
      );
    }
    final schemes = _node('''
const app = {}, seen = [];
const frame = {contentWindow: app, style: {colorScheme: 'light'}};
let listener;
globalThis.window = globalThis;
globalThis.document = {getElementById: () => frame};
globalThis.addEventListener = (_, run) => { listener = run; };
globalThis.nativeBridge = () => {};
(0, eval)(${jsonEncode(_relay())});
listener({source: app, data: 'conduit:app', ports: [{postMessage() {}}]});
for (const message of [
  {id: 1, result: {hostContext: {theme: 'dark'}}},
  {id: 2, result: {content: []}},
  {method: 'ui/notifications/host-context-changed', params: {locale: 'en'}},
  {method: 'ui/notifications/host-context-changed', params: {theme: 'light'}},
  {method: 'ui/notifications/tool-result', params: {theme: 'dark'}},
  {method: 'ui/notifications/host-context-changed', params: {theme: 'red'}},
]) {
  deliver(JSON.stringify({jsonrpc: '2.0', ...message}));
  seen.push(frame.style.colorScheme);
}
seen.join(' ')''');
    if (schemes == null) return;
    expect(schemes, 'dark dark dark light light light');
  });

  test(
    'an app that keeps to the other scheme stands on a ground of that, until '
    'the theme changes',
    () {
      final grounds = _node('''
const app = {}, seen = [];
const frame = {contentWindow: app, style: {colorScheme: 'dark'}};
let listener;
globalThis.window = globalThis;
globalThis.document = {getElementById: () => frame};
globalThis.addEventListener = (_, run) => { listener = run; };
globalThis.nativeBridge = (payload) => seen.push('host: ' + JSON.stringify(payload));
(0, eval)(${jsonEncode(_relay())});
const port = {postMessage() {}};
listener({source: app, data: 'conduit:app', ports: [port]});
const theme = (theme) => deliver(JSON.stringify({jsonrpc: '2.0',
  method: 'ui/notifications/host-context-changed', params: {theme}}));
const note = () => seen.push(frame.style.background || 'chat');
for (const reads of [null, 'dark', 'light', null, 'light']) {
  port.onmessage({data: {reads}});
  note();
}
// An app may start its session once more: the answer has the theme again.
deliver(JSON.stringify({jsonrpc: '2.0', id: 2, result: {hostContext: {theme: 'dark'}}}));
note();
theme('light'); note();
port.onmessage({data: {reads: 'light'}}); note();
port.onmessage({data: {reads: 'dark'}}); note();
theme('dark'); note();
// A page that took the app's place has no port to say anything over.
port.onmessage({data: {reads: 'light'}}); note();
listener({source: {}, data: 'conduit:app', ports: []}); note();
listener({source: app, data: 'conduit:app', ports: [port]}); note();
seen.join(' ')''');
      if (grounds == null) return;
      expect(
        grounds,
        'chat chat #fff chat #fff #fff chat chat #121212 chat #fff #fff chat',
      );
    },
  );

  test('the app says what it is to be read on once it could follow the theme, '
      'and again when its colours have changed and settled', () {
    final said = _node('''
const said = [];
let now = 0, timers = [];
const after = (time) => {
  const until = now + time;
  for (;;) {
    const [next] = timers.filter(({at}) => at <= until).sort((a, b) => a.at - b.at);
    if (!next) break;
    timers = timers.filter((timer) => timer !== next);
    now = next.at;
    next.run(...next.of);
  }
  now = until;
};
const style = {root: 'white', body: 'white'};
let removed = false, moving = [], changed, port;
const hears = {};
const define = (name, value) =>
  Object.defineProperty(globalThis, name, {value, writable: true, configurable: true});
const root = {style: {}, getAnimations: () => []};
const body = {style: {}, getAnimations: () => moving.map((key) =>
  ({playState: 'running', effect: {getKeyframes: () => [{[key]: ''}]}}))};
define('window', globalThis);
define('parent', {postMessage() {}});
define('location', {origin: 'null'});
define('navigator', {});
define('setInterval', () => 0);
define('setTimeout', (run, wait = 0, ...of) => {
  const timer = {run, of, at: now + wait};
  timers.push(timer);
  return timer;
});
define('performance', {now: () => now});
define('clearTimeout', (timer) => { timers = timers.filter((other) => other !== timer); });
const caught = {};
define('addEventListener', (type, run, options) => {
  hears[type] = run;
  caught[type] = options === true || options?.capture === true;
});
define('dispatchEvent', () => {});
define('MessageEvent', class {});
define('Element', class { attachShadow() {} });
define('MutationObserver', class {
  constructor(run) { changed = run; }
  observe() {}
});
define('MessageChannel', class {
  constructor() {
    this.port2 = {};
    this.port1 = port = {postMessage: (m) => { if ('reads' in m) said.push(String(m.reads)); }};
  }
});
define('getComputedStyle', (element) => element === root
  ? {columnRuleColor: style.root} : {color: style.body});
define('document', {
  documentElement: root, body, head: {},
  currentScript: {previousElementSibling: {remove: () => { removed = true; }}},
  createElement: () => {
    const context = {fillRect() {}, clearRect() {}, getImageData: () => ({
      data: context.fillStyle === 'white' ? [255, 255, 255, 255] : [0, 0, 0, 255]})};
    return {getContext: () => context};
  },
});
(0, eval)(${jsonEncode(mcpAppFrameScript())});
const change = (ground, text, record) => {
  Object.assign(style, {root: ground, body: text});
  changed([{type: 'attributes', attributeName: 'x', oldValue: '', addedNodes: [],
    removedNodes: [], ...record}]);
};
const show = (ground, text, record) => { change(ground, text, record); after(100); };
// Before the app heard from the host its page is held to the host's scheme.
show('white', 'black', {target: body});
after(1000);
port.onmessage({data: {host: '{"id": 1}'}});
after(299);
said.push(removed ? 'too early' : 'waits');
after(1);
show('black', 'white', {target: body});
// Light text on a light scheme, and dark on dark: made for another ground.
show('white', 'white', {target: body});
show('black', 'black', {target: root});
show('white', 'black', {target: {style: {}}});
said.push('| styles');
show('white', 'black', {type: 'childList', target: {localName: 'style'}});
show('white', 'white', {type: 'characterData',
  target: {parentNode: {localName: 'style'}}});
show('white', 'black', {type: 'characterData', target: {parentNode: {localName: 'p'}}});
said.push('| theme');
port.onmessage({data: {host: '{"method": "ui/notifications/host-context-changed"}'}});
after(299);
said.push('waits');
after(1);
said.push('| moving');
moving = ['color'];
show('white', 'white', {target: body});
after(5000);
hears.transitionend({target: {}});
after(100);
moving = ['opacity'];
hears.transitionend({target: body});
after(100);
said.push('| every frame');
for (let i = 0; i < 120; i++) {
  change('white', i % 2 ? 'white' : 'black', {target: body});
  after(16);
}
said.push('| then');
change('white', 'white', {target: body});
after(100);
said.push('| late stylesheet');
Object.assign(style, {root: 'white', body: 'black'});
if (caught.load) hears.load({target: {localName: 'link'}});
after(100);
said.join(' ')''');
    if (said == null) return;
    expect(
      said,
      'waits light dark null null | styles light null | theme waits light '
      '| moving null | every frame light | then null | late stylesheet light',
    );
  });
}
