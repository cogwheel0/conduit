/// Which parts of a page in a chat have a use for a finger, so that a swipe
/// anywhere else scrolls the chat.
library;

/// The name [webEmbedTouchesScript] reports by, to the page around a frame and
/// from the outermost to the host.
const String kWebEmbedTouchesHandler = 'conduitEmbedTouches';

/// Most parts read of one report.
const int kWebEmbedMaxTouchParts = 64;

/// A part of a page, in the page's pixels from its top left corner.
///
/// It [holds] every drag, as a map or a drawing does, or scrolls by itself, by
/// more than a line or two, and has more to show further [up] or [down].
typedef WebEmbedTouchPart = ({
  double left,
  double top,
  double width,
  double height,
  bool holds,
  bool up,
  bool down,
});

/// The parts [report] names, one of [webEmbedTouchesScript]. The page can send
/// what it likes: what isn't one is left out.
List<WebEmbedTouchPart> webEmbedTouchParts(Object? report) => [
  if (report is List)
    for (final part in report.take(kWebEmbedMaxTouchParts))
      if (part
          case [
            final num x,
            final num y,
            final num w,
            final num h,
            final num use,
          ]
          when [x, y, w, h].every((value) => value.isFinite))
        (
          left: x.toDouble(),
          top: y.toDouble(),
          width: w.toDouble(),
          height: h.toDouble(),
          holds: use == 0,
          up: use == 1 || use == 3,
          down: use == 2 || use == 3,
        ),
];

/// A JavaScript function: whether an element's `touch-action` policy keeps
/// vertical drags from the browser, as a map's or a control's does. Ordinary
/// content leaves them to it.
const String webEmbedHoldsVerticalDrags = '''
((action) => action !== 'auto' && action !== 'manipulation' &&
    !action.split(' ').some((value) =>
      ['pan-y', 'pan-up', 'pan-down'].includes(value)))''';

/// For every frame of a page, before its own scripts: reports the parts that
/// have a use for a finger ([webEmbedTouchParts]), each time they change.
///
/// The host asks for them ahead, as neither platform's web view sees a touch
/// before the host has decided whose it is. A frame reports to the page around
/// it, which adds its own; the outermost tells the host.
const String webEmbedTouchesScript =
    '''
  (() => {
    const name = '$kWebEmbedTouchesHandler';
    const most = $kWebEmbedMaxTouchParts;
    const holdsVertical = $webEmbedHoldsVerticalDrags;
    // A drawing or a slider may only listen for the moves, with no policy.
    const listening = new WeakSet();
    const listen = EventTarget.prototype.addEventListener;
    EventTarget.prototype.addEventListener = function (type, run, options) {
      if (type === 'touchmove' && this instanceof Element &&
          !(options && options.passive)) {
        listening.add(this);
        findSoon();
      }
      return listen.apply(this, arguments);
    };
    // No change in the page tells of a shadow root, and a closed one is known
    // only from here.
    const closed = new WeakMap();
    const rootOf = (element) => element.shadowRoot ?? closed.get(element);
    const attach = Element.prototype.attachShadow;
    Element.prototype.attachShadow = function () {
      const root = attach.apply(this, arguments);
      if (root.mode === 'closed') closed.set(this, root);
      findSoon();
      return root;
    };

    let holding = [];
    let scrolling = [];
    let frames = [];
    // By the window that told them, which a frame hidden for now keeps.
    const inner = new WeakMap();
    const flowOf = (element) =>
      element ? getComputedStyle(element).overflowY : 'visible';
    const find = () => {
      holding = [];
      scrolling = [];
      frames = [];
      let left = 5000;
      // Heard anew, so that a root which left the page is let go of.
      changes.disconnect();
      const read = (root, which) => {
        changes.observe(root, {childList: true, subtree: true,
          attributes: true, attributeFilter: ['class', 'style']});
        // The window hears no scroll from within a shadow root. The same
        // listener again counts once.
        if (root !== document) on(root, 'scroll', tellSoon);
        frames.push(...root.querySelectorAll('iframe'));
        for (const element of root.querySelectorAll(which)) {
          if (left-- <= 0) return;
          const style = getComputedStyle(element);
          const action = style.touchAction || 'auto';
          if (holdsVertical(action) || !action.includes('pan-y') &&
              (listening.has(element) || element.ontouchmove)) {
            holding.push(element);
          } else if (/auto|scroll/.test(style.overflowY)) {
            scrolling.push(element);
          }
          const inside = rootOf(element);
          if (inside) read(inside, '*');
        }
      };
      // Only where <html> says how it flows is the body one that scrolls by
      // itself. Else what it says goes for the page.
      const { body } = document;
      if (body !== document.scrollingElement && /auto|scroll/.test(flowOf(body)) &&
          flowOf(document.documentElement) !== 'visible') scrolling.push(body);
      // What <html> or <body> says is about the whole page.
      read(document, 'body *');
      const inBody = body && rootOf(body);
      if (inBody) read(inBody, '*');
      watch();
    };
    // A transition or a transform moves a part with nothing to hear of it, so
    // they are measured again while there are any.
    let watching = null;
    const watch = () => {
      const any = holding.length || scrolling.length ||
        frames.some((frame) => inner.has(frame.contentWindow));
      if (any && watching === null) {
        watching = setInterval(() => { if (!document.hidden) tell(); }, 250);
      } else if (!any && watching !== null) {
        clearInterval(watching);
        watching = null;
      }
    };

    // One that moves by a line or two at most would only swallow a swipe.
    const use = (top, shown, whole) => whole - shown < 48 ? 0
      : (top > 1 ? 1 : 0) + (top + shown < whole - 1 ? 2 : 0);
    const parts = () => {
      const view = window.parent === window && window.visualViewport;
      // Zoomed in, the page moves in its frame.
      if (view && view.scale > 1.01) return [[0, 0, 1e6, 1e6, 3]];
      const found = [];
      const add = (element, use) => {
        const {x, y, width, height} = element.getBoundingClientRect();
        if (width > 0 && height > 0) found.push([x, y, width, height, use]);
      };
      for (const element of holding) add(element, 0);
      for (const element of scrolling) {
        const way = use(element.scrollTop, element.clientHeight,
          element.scrollHeight);
        if (way) add(element, way);
      }
      for (const frame of frames) {
        const its = inner.get(frame.contentWindow);
        if (!its) continue;
        // What reaches beyond the frame isn't seen, or touched, there.
        const {x, y, width, height} = frame.getBoundingClientRect();
        for (const part of its) {
          const left = Math.max(part[0], 0), top = Math.max(part[1], 0);
          const right = Math.min(part[0] + part[2], width);
          const bottom = Math.min(part[1] + part[3], height);
          if (right > left && bottom > top) {
            found.push([x + left, y + top, right - left, bottom - top, part[4]]);
          }
        }
      }
      const root = document.scrollingElement;
      const own = flowOf(document.documentElement);
      const flow = own === 'visible' ? flowOf(document.body) : own;
      const way = root && !/hidden|clip/.test(flow)
        ? use(root.scrollTop, innerHeight, root.scrollHeight) : 0;
      if (way) found.push([0, 0, innerWidth, innerHeight, way]);
      return found.slice(0, most);
    };

    // The first is always told: the page before may have had some.
    let told = null;
    const tell = () => {
      const now = parts();
      const text = JSON.stringify(now);
      if (text === told) return;
      if (window.parent !== window) {
        window.parent.postMessage({ type: name, parts: now }, '*');
      } else {
        const host = window.flutter_inappwebview;
        if (!host || !host.callHandler) return;
        host.callHandler(name, now);
      }
      told = text;
    };

    // By timers, as a page off screen may draw no frame.
    let finding = null;
    let telling = null;
    function findSoon() {
      finding ??= setTimeout(() => { finding = null; find(); tell(); }, 400);
    }
    const tellSoon = () => {
      telling ??= setTimeout(() => { telling = null; tell(); }, 80);
    };
    const changes = new MutationObserver(findSoon);
    const on = (target, type, run) =>
      listen.call(target, type, run, {capture: true, passive: true});
    on(window, 'load', findSoon);
    on(window, 'resize', findSoon);
    on(window, 'scroll', tellSoon);
    on(window, 'flutterInAppWebViewPlatformReady', tellSoon);
    if (window.visualViewport) on(window.visualViewport, 'resize', tellSoon);
    on(window, 'message', ({ data, source }) => {
      if (!source || !data || data.type !== name ||
          !Array.isArray(data.parts)) return;
      const its = data.parts.slice(0, most).filter((part) =>
        Array.isArray(part) && part.length === 5 &&
        part.every(Number.isFinite));
      if (its.length) inner.set(source, its); else inner.delete(source);
      if (frames.some((frame) => frame.contentWindow === source)) {
        watch();
        tellSoon();
      } else {
        findSoon();
      }
    });
    findSoon();
  })();
''';
