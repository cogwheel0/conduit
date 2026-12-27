import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/web_embed/web_embed_touches.dart';
import 'package:test/test.dart';

import '../../support/run_node.dart';

void main() {
  test('a page tells which parts of it have a use for a finger', () {
    // One frame in a page of the app's, 40 to the right and 10 down.
    final told = runNode('''
const frame = (parent, name) => {
  class EventTarget {
    constructor() { this.hears = {}; }
    addEventListener(type, run) { (this.hears[type] ??= []).push(run); }
    say(type, event = {}) { for (const run of this.hears[type] ?? []) run(event); }
  }
  class Element extends EventTarget {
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
  const document = {elements: [], scrollingElement: root,
    querySelectorAll: (which) => document.elements.filter((element) =>
      which !== 'iframe' || element.contentWindow)};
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
  let changed;
  const run = (script) => new Function('window', 'document', 'EventTarget',
    'Element', 'MutationObserver', 'getComputedStyle', 'setTimeout',
    'innerWidth', 'innerHeight', script)(window, document, EventTarget, Element,
    class { constructor(run) { changed = run; } observe() {} },
    (element) => element.style, (run) => waits.push(run), 300, 500);
  return {window, document, root, Element, run, go, changed: () => changed()};
};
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
page.document.elements = []; page.root.scrollHeight = 900;
page.changed(); pass();
console.log(JSON.stringify(sent));
''');
    if (told == null) return;
    const map = [40, 10, 50, 60, 0], drawn = [40, 210, 100, 50, 0];
    List<num> table(int use) => [40, 110, 300, 80, use];
    check(told as List<Object?>).deepEquals([
      // More below, then both ways, then only above.
      [map, drawn, table(2)],
      [map, drawn, table(3)],
      [map, drawn, table(1)],
      // Longer than its frame, the page scrolls by itself.
      [
        [40, 10, 300, 500, 2],
      ],
    ]);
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
