import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_embed_touches.dart';
import 'package:test/test.dart';

import '../../support/run_node.dart';

void main() {
  test('a page tells which parts of it have a use for a finger', () {
    // One frame in a page of the app's, 40 to the right and 10 down.
    final told = runNode('''
$_browser
const script = ${_asJavaScript(webEmbedTouchesScript)};
const outer = frame();
const sent = [];
outer.window.flutter_inappwebview = {callHandler: (name, parts) => sent.push(parts)};
const page = frame(outer.window);
const E = page.Element;
outer.run(script);
page.run(script);

const table = new E([0, 100, 300, 80], {overflowY: 'auto'},
  {clientHeight: 80, scrollHeight: 400});
const drawing = new E([0, 200, 100, 50]);
const slideshow = new E([0, 260, 100, 50], {touchAction: 'pan-y'});
page.document.elements = [
  new E([0, 0, 300, 90]),
  new E([0, 0, 50, 60], {touchAction: 'none'}),
  new E([60, 0, 50, 60], {touchAction: 'pan-y pinch-zoom'}),
  new E([0, 90, 300, 5], {overflowY: 'auto'}, {clientHeight: 5, scrollHeight: 5}),
  // By a line only.
  new E([0, 400, 300, 50], {overflowY: 'auto'}, {clientHeight: 50, scrollHeight: 72}),
  table, drawing, slideshow,
];
for (const element of [drawing, slideshow]) {
  element.addEventListener('touchmove', () => {});
}
new E([0, 0, 9, 9]).addEventListener('touchmove', () => {}, {passive: true});

const iframe = new outer.Element([40, 10, 300, 500], {}, {contentWindow: page.window});
outer.document.elements = [iframe];
const pass = () => {
  page.go();
  for (const data of outer.window.inbox.splice(0)) {
    outer.window.say('message', {data, source: page.window});
  }
  outer.go();
};
pass();
table.scrollTop = 100; page.window.say('scroll'); pass();
table.scrollTop = 320; page.window.say('scroll'); pass();
page.window.say('scroll'); pass();
// Moved by a transition alone: no event tells.
drawing.rect = [150, 200, 100, 50];
const watched = [page.watching()];
page.pass(); outer.pass(); pass();
page.document.hidden = true;
drawing.rect = [0, 0, 100, 50];
page.pass(); pass();
page.document.hidden = false;
drawing.rect = [150, 200, 100, 50];
page.document.elements = []; page.root.scrollHeight = 900;
page.changed(); pass();
watched.push(page.watching(), outer.watching());
console.log(JSON.stringify({sent, watched}));
''');
    if (told == null) return;
    const map = [40, 10, 50, 60, 0], drawn = [40, 210, 100, 50, 0];
    List<num> table(int use) => [40, 110, 300, 80, use];
    final {'sent': sent, 'watched': watched} = told as Map<String, dynamic>;
    // While it has such a part, and no longer; the page around it has one still.
    check(watched as List<Object?>).deepEquals([true, false, true]);
    check(sent as List<Object?>).deepEquals([
      // More below, then both ways, then only above.
      [map, drawn, table(2)],
      [map, drawn, table(3)],
      [map, drawn, table(1)],
      [
        map,
        [190, 210, 100, 50, 0],
        table(1),
      ],
      // Longer than its frame, the page scrolls by itself.
      [
        [40, 10, 300, 500, 2],
      ],
    ]);
  });

  test('a part in a shadow root is found, and its changes are heard', () {
    final told = runNode('''
$_browser
const script = ${_asJavaScript(webEmbedTouchesScript)};
const {window, document, Element: E, run, go, changed, observes} = frame();
const sent = [];
window.flutter_inappwebview = {callHandler: (_, parts) => sent.push(parts)};
run(script);
const host = new E([0, 0, 300, 400]), within = new E([0, 0, 300, 400]);
document.elements = [host];
go();
// Nothing else changes in the page.
const root = host.attachShadow({mode: 'open'});
const list = new E([0, 50, 300, 80], {overflowY: 'auto'},
  {clientHeight: 80, scrollHeight: 400});
root.elements = [within];
const deep = within.attachShadow({mode: 'closed'});
deep.elements = [list];
go();
list.scrollTop = 100; deep.say('scroll'); go();
deep.elements = []; changed(deep); go();
// Of all of them, no more than the first 5000.
const map = new E([0, 0, 50, 60], {touchAction: 'none'});
const plain = new E([0, 0, 1, 1]);
deep.elements = [...Array(4997).fill(plain), map];
changed(deep); go();
deep.elements.unshift(plain);
changed(deep); go();
// Gone from the page, it is let go of.
const before = observes(deep);
root.elements = []; changed(root); go();
console.log(JSON.stringify([...sent, before, observes(deep), observes(root)]));
''');
    if (told == null) return;
    check(told as List<Object?>).deepEquals([
      <Object?>[],
      [
        [0, 50, 300, 80, 2],
      ],
      [
        [0, 50, 300, 80, 3],
      ],
      <Object?>[],
      [
        [0, 0, 50, 60, 0],
      ],
      <Object?>[],
      true,
      false,
      true,
    ]);
  });

  test('a frame claims what is seen of it, and nothing of the page before', () {
    final told = runNode('''
$_browser
const script = ${_asJavaScript(webEmbedTouchesScript)};
const outer = frame();
const sent = [];
outer.window.flutter_inappwebview = {callHandler: (_, parts) => sent.push(parts)};
outer.run(script);
const box = new outer.Element([40, 10, 300, 500]);
let page = frame(outer.window);
const {window} = page;
const iframe = new outer.Element([40, 10, 300, 500], {}, {contentWindow: window});
outer.document.elements = [iframe];
const pass = () => {
  page.go();
  for (const data of outer.window.inbox.splice(0)) {
    outer.window.say('message', {data, source: window});
  }
  outer.go();
};
page.run(script);
page.document.elements = [
  // Beyond the frame on every side, below it, and beside it.
  new page.Element([-100, -100, 900, 900], {touchAction: 'none'}),
  new page.Element([0, 500, 300, 80], {touchAction: 'none'}),
  new page.Element([-60, 0, 50, 50], {touchAction: 'none'}),
];
pass();
// Hidden, then shown again with nothing new from the page in it.
iframe.rect = [0, 0, 0, 0]; outer.changed(); outer.go();
iframe.rect = [40, 10, 300, 200]; outer.changed(); outer.go();
// Another page in the same frame, with nothing for a finger.
page = frame(outer.window);
page.run(script);
pass();
// In a shadow root, a frame is one like any other.
iframe.contentWindow = null;
outer.document.elements = [box];
box.attachShadow({mode: 'open'}).elements = [
  new outer.Element([0, 0, 100, 100], {}, {contentWindow: window}),
];
page.document.elements = [new page.Element([0, 0, 50, 60], {touchAction: 'none'})];
page.changed(); pass();
console.log(JSON.stringify(sent));
''');
    if (told == null) return;
    check(told as List<Object?>).deepEquals([
      [
        [40, 10, 300, 500, 0],
      ],
      <Object?>[],
      [
        [40, 10, 300, 200, 0],
      ],
      <Object?>[],
      [
        [0, 0, 50, 60, 0],
      ],
    ]);
  });

  test('a page scrolls by itself where its own rules let it', () {
    final told = runNode('''
$_browser
const script = ${_asJavaScript(webEmbedTouchesScript)};
const says = (html, body, {page = 500, inBody = 500} = {}) => {
  const {window, document, root, run, go} = frame();
  let parts = [];
  window.flutter_inappwebview = {callHandler: (_, now) => { parts = now; }};
  root.style.overflowY = html;
  root.scrollHeight = page;
  Object.assign(document.body, {clientHeight: 500, scrollHeight: inBody});
  document.body.style.overflowY = body;
  run(script);
  go();
  return parts;
};
console.log(JSON.stringify([
  says('visible', 'visible', {page: 900}),
  says('hidden', 'auto', {page: 500, inBody: 900}),
  says('auto', 'scroll', {page: 500, inBody: 900}),
  says('hidden', 'visible', {page: 900}),
  says('clip', 'visible', {page: 900}),
  // The body's own goes for the page where <html> says nothing.
  says('visible', 'hidden', {page: 900}),
  says('visible', 'clip', {page: 900}),
  says('visible', 'auto', {page: 900, inBody: 900}),
]));
''');
    if (told == null) return;
    const down = [
      [0, 0, 300, 500, 2],
    ];
    const none = <Object?>[];
    check(told as List<Object?>)
        .deepEquals([down, down, down, none, none, none, none, down]);
  });

  test('a report is read as far as it is one', () {
    check(webEmbedTouchParts(null)).isEmpty();
    check(
      webEmbedTouchParts([
        [1, 2, 3, 4, 3],
        [1, 2, 3, 4],
        [1, 2, double.infinity, 4, 0],
        'map',
        [5, 6, 7, 8, 0],
      ]),
    ).deepEquals([
      (
        left: 1.0,
        top: 2.0,
        width: 3.0,
        height: 4.0,
        holds: false,
        up: true,
        down: true,
      ),
      (
        left: 5.0,
        top: 6.0,
        width: 7.0,
        height: 8.0,
        holds: true,
        up: false,
        down: false,
      ),
    ]);
    check(webEmbedTouchParts(List.filled(500, [0, 0, 1, 1, 0]))).length
        .equals(kWebEmbedMaxTouchParts);
  });
}

String _asJavaScript(String text) => jsonEncode(text);

/// Just enough of a browser for a page and one in a frame of it.
const _browser = r'''
const frame = (parent, name) => {
  class EventTarget {
    constructor() { this.hears = {}; }
    addEventListener(type, run) { (this.hears[type] ??= []).push(run); }
    say(type, event = {}) { for (const run of this.hears[type] ?? []) run(event); }
  }
  class Root extends EventTarget {
    elements = [];
    querySelectorAll(which) {
      return this.elements.filter((element) =>
        which !== 'iframe' || element.contentWindow);
    }
  }
  class Element extends EventTarget {
    shadowRoot = null;
    attachShadow({mode}) {
      const root = Object.assign(new Root(), {mode});
      if (mode === 'open') this.shadowRoot = root;
      return root;
    }
    constructor(rect, style = {}, more = {}) {
      super();
      this.rect = rect;
      this.style = {touchAction: 'auto', overflowY: 'visible', ...style};
      Object.assign(this, {isConnected: true, scrollTop: 0, ...more});
    }
    getBoundingClientRect() {
      const [x, y, width, height] = this.rect;
      return {x, y, width, height};
    }
  }
  const root = new Element([0, 0, 300, 500], {}, {scrollHeight: 500});
  const document = Object.assign(new Root(), {scrollingElement: root,
    documentElement: root, body: new Element([0, 0, 300, 500])});
  const window = new EventTarget();
  Object.assign(window, {name, parent: parent ?? window,
    postMessage: (data) => window.inbox.push(data), inbox: []});
  let waits = [];
  const go = () => {
    for (let n = 0; waits.length && n < 9; n++) {
      const now = waits; waits = [];
      for (const run of now) run();
    }
  };
  let changed, tick = null;
  const observed = new Set();
  const run = (script) => new Function('window', 'document', 'EventTarget',
    'Element', 'MutationObserver', 'getComputedStyle', 'setTimeout',
    'setInterval', 'clearInterval',
    'innerWidth', 'innerHeight', script)(window, document, EventTarget, Element,
    class { constructor(run) { changed = run; } observe(root) { observed.add(root); }
      disconnect() { observed.clear(); } },
    (element) => element.style, (run) => waits.push(run),
    (run) => (tick = run, 1), () => { tick = null; }, 300, 500);
  return {window, document, root, Element, run, go, 
    observes: (root) => observed.has(root),
    changed: (root = document) => observed.has(root) && changed(),
    watching: () => tick !== null, pass: () => tick?.()};
};
''';
